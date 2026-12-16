import 'dart:typed_data';

import '../protocol/bms_scan.dart';
import '../protocol/config_groups.dart';
import '../protocol/control_frame.dart';
import '../protocol/log_protocol.dart';
import '../protocol/pin_change.dart';
import 'control_session.dart';
import 'pin_store.dart';

const int _opAuth = 0x01;
const int _opCfgGet = 0x10;
const int _opCfgSet = 0x11;
const int _opSessionReset = 0x20;
const int _opBmsScanStart = 0x21;
const int _opBmsScanStatus = 0x22;
const int _opRemotePair = 0x24;
const int _opRemoteForget = 0x25;
const int _opBuzzerPreview = 0x26;
const int _opPinChange = 0x28;
const int _opBmsScanResult = 0x2B;

/// How many times an idempotent request is resent after a timeout.
const int _attempts = 3;

/// What happened to a save.
sealed class SaveOutcome {
  const SaveOutcome();
}

/// Written. [power] or [thermal] carries what the controller reported when
/// asked again, or null when that confirmation did not come back.
class SaveOk extends SaveOutcome {
  const SaveOk({this.power, this.thermal, this.bms, this.system});
  final PowerConfig? power;
  final ThermalConfig? thermal;
  final BmsConfig? bms;
  final SystemConfig? system;
}

/// No authenticated session. Prompt, then call again with a PIN.
class SaveNeedsPin extends SaveOutcome {
  const SaveNeedsPin({this.sessionLost = false});

  /// True when the connection *had* authenticated and the controller has
  /// since forgotten it — `ErrAuth` on a request that should have passed.
  ///
  /// Worth telling apart, because the two feel completely different to a
  /// pilot. The first prompt of a connection is expected. A second one, after
  /// saving something a minute ago, looks like the app losing the PIN — so it
  /// says that the controller dropped the session instead of asking again in
  /// silence.
  final bool sessionLost;
}

/// The PIN was wrong. The firmware has already cleared the session, so there
/// is nothing left to preserve — asking again is the only move.
class SaveWrongPin extends SaveOutcome {
  const SaveWrongPin();
}

/// Refused because the aircraft is armed. **Never prompt for a PIN in
/// response to this**: `gateRequest()` reports armed before auth precisely so
/// a client does not ask for a password to do something refused either way.
class SaveRefusedArmed extends SaveOutcome {
  const SaveRefusedArmed();
}

/// The controller rejected a value this app's validation accepted.
///
/// Not a pilot error, and it must not be shown as one: it means
/// `settings_validation.dart` has drifted from the firmware's
/// `SettingsValidation.h`. That drift has no other detector.
class SaveRejectedByController extends SaveOutcome {
  const SaveRejectedByController();
}

/// Firmware too old to accept this write at all.
class SaveUnsupported extends SaveOutcome {
  const SaveUnsupported();
}

/// The controller is already doing this. Only `BMS_SCAN_START` produces it:
/// the scanner is a single resource, and a second start would be a second
/// answer to a question already being asked.
class SaveBusy extends SaveOutcome {
  const SaveBusy();
}

/// Why a write produced nothing. Reported separately because the two need
/// different things from the pilot: a timeout is worth retrying where they
/// stand, a dropped link is not.
enum SaveFailure {
  /// The controller never answered. A timeout is the only failure detector
  /// the protocol has — the firmware answers neither a malformed frame nor a
  /// request its four-deep queue dropped.
  noAnswer,

  /// The link went away mid-request.
  linkLost,
}

/// Nothing came back, or the link went away.
class SaveFailed extends SaveOutcome {
  const SaveFailed([this.cause = SaveFailure.noAnswer])
      : mayHaveApplied = false;

  /// Dart cannot mix an optional positional with a named parameter, and every
  /// existing `SaveFailed()` relies on the positional one -- so the rarer case
  /// gets its own constructor.
  const SaveFailed.mayHaveApplied(this.cause) : mayHaveApplied = true;

  final SaveFailure cause;

  /// The request that was lost may still have landed. True only for a request
  /// that is not idempotent and was actually sent -- today `PIN_CHANGE`'s own
  /// timeout or drop. A failure before it left the phone, such as its
  /// authenticate step, is false: nothing could have changed.
  final bool mayHaveApplied;
}

/// Owns the authenticate → write → re-read sequence for one connection.
///
/// Takes a [ControlSession] and nothing else, so every branch tests without a
/// radio. Authentication is per connection because the firmware makes it so:
/// `BleControl::onCentralDisconnected()` clears `authenticated_`, and this
/// object is built and discarded alongside the session.
///
/// A PIN the controller accepted is remembered in [PinStore] when one is
/// given, and tried before asking the pilot on the next connection. A
/// remembered PIN the controller refuses is forgotten and the pilot is asked,
/// exactly as if none had been stored. The flight panel never prompts for
/// anything, because telemetry and `CFG_GET` are unauthenticated.
class ConfigEditor {
  ConfigEditor(
    this._session, {
    this.onGroupRead,
    PinStore? pinStore,
    this.protocolVersion = 1,
  })
      // A named parameter cannot carry a private name, so `this._pinStore`
      // does not compile.
      // ignore: prefer_initializing_formals
      : _pinStore = pinStore;

  final ControlSession _session;

  /// The version the Power group is decoded with.
  final int protocolVersion;

  /// Null means nothing is remembered: every connection asks.
  final PinStore? _pinStore;

  /// Called with what the controller reported after a successful write.
  ///
  /// Without it the write lands and nothing above this class hears about it:
  /// the repository keeps the values it fetched when the connection opened,
  /// so reopening a settings screen shows the old numbers and the dials keep
  /// drawing the old thermal band for the rest of the connection. A band
  /// drawn from stale thresholds is the failure `CLAUDE.md` calls worse than
  /// no band at all, because it looks like information.
  final void Function(SaveOk)? onGroupRead;

  bool _authenticated = false;
  bool get authenticated => _authenticated;

  Future<SaveOutcome> savePower(PowerConfig config, {String? pin}) =>
      _save(ConfigGroup.power, config.encode(), pin);

  Future<SaveOutcome> saveThermal(ThermalConfig config, {String? pin}) =>
      _save(ConfigGroup.thermal, config.encode(), pin);

  Future<SaveOutcome> saveBms(BmsConfig config, {String? pin}) =>
      _save(ConfigGroup.bms, config.encode(), pin);

  Future<SaveOutcome> saveSystem(SystemConfig config, {String? pin}) =>
      _save(ConfigGroup.system, config.encode(), pin);

  /// Starts the controller's 5 s BLE scan for BMS devices.
  ///
  /// `ErrBusy` is a real answer, not a failure: the scanner is one resource
  /// and a scan is already running.
  Future<SaveOutcome> startBmsScan({String? pin}) =>
      _authenticatedAction(op: _opBmsScanStart, payload: const [], pin: pin);

  /// A plain `CFG_GET` of the System group, open like every read. The
  /// pairing wait needs it: `remoteMac` turning non-zero is the only signal
  /// that a remote was heard.
  Future<SystemConfig?> readSystemConfig() async {
    final result =
        await _session.request(op: _opCfgGet, payload: [ConfigGroup.system.id]);
    if (result is! ControlOk) return null;
    return SystemConfig.decode(result.payload);
  }

  /// Reads the scan's progress and results.
  ///
  /// **Open**: `opRequiresAuth` exempts it and `opAllowedWhileArmed` allows
  /// it, so it needs no PIN and answers while armed. Returns null when
  /// nothing came back — an empty scan and an unanswered poll are different
  /// things, and returning an empty state for the second would show the pilot
  /// "nenhum dispositivo" for a link that is simply not replying.
  Future<BmsScanState?> readBmsScan() async {
    final result = await _session.request(op: _opBmsScanStatus, payload: const []);
    if (result is! ControlOk) return null;
    return BmsScanState.decode(result.payload);
  }

  /// One scan result's name and services.
  ///
  /// **Open**, like `BMS_SCAN_STATUS`: no PIN, answers while armed.
  /// [unsupported] is true only for `ErrBadOp` — firmware without the
  /// opcode — so a caller stops asking; silence is just no detail.
  Future<({BmsScanDetail? detail, bool unsupported})> readBmsScanDetail(
      int index) async {
    final result =
        await _session.request(op: _opBmsScanResult, payload: [index]);
    return switch (result) {
      ControlOk(:final payload) =>
        (detail: BmsScanDetail.decode(payload), unsupported: false),
      ControlRefused(status: ControlStatus.errBadOp) =>
        (detail: null, unsupported: true),
      _ => (detail: null, unsupported: false),
    };
  }

  /// Puts the controller into pairing mode.
  ///
  /// It answers `Ok` the moment the flag is set, which is **not** the moment a
  /// remote is paired — `RemoteLink::onReceive` does that whenever the first
  /// remote packet arrives, with no timeout and no way to cancel. The only
  /// readback is `remoteMac` in the System group.
  Future<SaveOutcome> pairRemote({String? pin}) =>
      _authenticatedAction(op: _opRemotePair, payload: const [], pin: pin);

  /// Clears the paired MAC in NVS.
  ///
  /// Nothing tells the running `RemoteLink` to drop its peer, so a remote
  /// already talking may keep working until the controller restarts.
  Future<SaveOutcome> forgetRemote({String? pin}) =>
      _authenticatedAction(op: _opRemoteForget, payload: const [], pin: pin);

  /// Sets the volume and plays the preview tone.
  ///
  /// Not retried: the firmware plays a sound each time, so a resend after a
  /// timeout would beep twice. It is also the one control here whose failure
  /// the pilot hears rather than reads.
  Future<SaveOutcome> previewBuzzer(int volume, {String? pin}) {
    if (volume < 0 || volume > 100) {
      return Future.value(const SaveRejectedByController());
    }
    return _authenticatedAction(
      op: _opBuzzerPreview,
      payload: [volume],
      pin: pin,
      retry: false,
    );
  }

  /// Zeroes the flight clock (`sessionSec`). The hour meter is untouched.
  ///
  /// Not retried: `ControlSession` lists `SESSION_RESET` among the requests
  /// that are not safe to repeat, and a reset that lands twice could zero a
  /// clock the aircraft started counting in between.
  Future<SaveOutcome> resetSession({String? pin}) => _authenticatedAction(
        op: _opSessionReset,
        payload: const [],
        pin: pin,
        retry: false,
      );

  /// Replaces the controller's PIN.
  ///
  /// `PIN_CHANGE` needs an authenticated connection *and* carries the current
  /// PIN, so the current PIN doubles as the one to authenticate with — the
  /// pilot types it once.
  ///
  /// **Sent once, never retried.** It is the one write here that is not
  /// idempotent: after a lost reply the controller may already hold the new
  /// PIN, and resending with the old one as "current" would be refused. A
  /// timeout is reported as exactly that, and the screen says the PIN may
  /// have changed.
  Future<SaveOutcome> changePin({
    required String current,
    required String next,
  }) async {
    if (!isValidNewPin(next)) return const SaveRejectedByController();

    if (!_authenticated) {
      final auth = await _authenticate(current);
      if (auth != null) return auth;
    }

    final result = await _session.request(
      op: _opPinChange,
      payload: encodePinChange(current: current, next: next),
    );

    if (result is ControlOk) await _pinStore?.write(next);

    return switch (result) {
      ControlOk() => const SaveOk(),
      ControlRefused(:final status) => switch (status) {
          ControlStatus.errState => const SaveRefusedArmed(),
          // The handler's own answer to a current PIN that does not match.
          ControlStatus.errAuth => _lostSession(SaveWrongPin.new),
          ControlStatus.errBadArg => const SaveRejectedByController(),
          ControlStatus.errBadOp => const SaveUnsupported(),
          ControlStatus.errBusy => const SaveBusy(),
          _ => const SaveFailed(),
        },
      ControlTimeout() => const SaveFailed.mayHaveApplied(SaveFailure.noAnswer),
      ControlDropped() => const SaveFailed.mayHaveApplied(SaveFailure.linkLost),
    };
  }

  /// Deletes one log file. Idempotent, so retried on a timeout — and a file
  /// already gone is success, because that is how a retry looks when the
  /// first reply was the thing lost.
  ///
  /// A name the encoder refuses is a failure without a request, not a throw:
  /// the name came from the controller's own listing, and an exception here
  /// would leave the screen's busy flag set.
  Future<SaveOutcome> deleteLog(String name, {String? pin}) async {
    if (!isValidLogName(name)) return const SaveFailed();
    return _authenticatedAction(
      op: kOpLogDelete,
      payload: encodeLogDelete(name),
      pin: pin,
      notFoundIsOk: true,
    );
  }

  /// Deletes every log file. Idempotent, so retried on a timeout.
  Future<SaveOutcome> deleteAllLogs({String? pin}) => _authenticatedAction(
        op: kOpLogDeleteAll,
        payload: const [],
        pin: pin,
      );

  /// The shared body of every authenticated action.
  ///
  /// Identical refusal mapping to `_save`, deliberately: armed reported
  /// before auth, `ErrBadOp` meaning this firmware cannot, `ErrAuth` meaning
  /// the session is gone. A parallel mapping would be free to drift from the
  /// one subsystem 3 got right.
  Future<SaveOutcome> _authenticatedAction({
    required int op,
    required List<int> payload,
    required String? pin,
    bool retry = true,
    bool notFoundIsOk = false,
  }) async {
    final auth = await _ensureAuthenticated(pin);
    if (auth != null) return auth;

    final result = retry
        ? await _retrying(op: op, payload: payload)
        : await _session.request(op: op, payload: payload);

    return switch (result) {
      ControlOk() => const SaveOk(),
      ControlRefused(:final status) => switch (status) {
          ControlStatus.errState => const SaveRefusedArmed(),
          ControlStatus.errAuth => _lostSession(),
          ControlStatus.errBadArg => const SaveRejectedByController(),
          ControlStatus.errBadOp => const SaveUnsupported(),
          ControlStatus.errBusy => const SaveBusy(),
          ControlStatus.errNotFound when notFoundIsOk => const SaveOk(),
          _ => const SaveFailed(),
        },
      ControlTimeout() => const SaveFailed(SaveFailure.noAnswer),
      ControlDropped() => const SaveFailed(SaveFailure.linkLost),
    };
  }

  Future<SaveOutcome> _save(
    ConfigGroup group,
    Uint8List encoded,
    String? pin,
  ) async {
    final auth = await _ensureAuthenticated(pin);
    if (auth != null) return auth;

    final write = await _retrying(
      op: _opCfgSet,
      payload: [group.id, ...encoded],
    );

    switch (write) {
      case ControlOk():
        break;
      case ControlRefused(:final status):
        return switch (status) {
          // Reported before auth by the firmware's gate, so this is the
          // answer even when a PIN would also have been missing.
          ControlStatus.errState => const SaveRefusedArmed(),
          ControlStatus.errAuth => _lostSession(),
          ControlStatus.errBadArg => const SaveRejectedByController(),
          ControlStatus.errBadOp => const SaveUnsupported(),
          ControlStatus.errBusy => const SaveBusy(),
          _ => const SaveFailed(),
        };
      case ControlTimeout():
        return const SaveFailed(SaveFailure.noAnswer);
      case ControlDropped():
        return const SaveFailed(SaveFailure.linkLost);
    }

    return _reread(group);
  }

  /// Authenticates this connection. Returns null on success, or the outcome
  /// to report.
  ///
  /// Public because the DFU session needs the same session: the firmware's
  /// `authenticated_` is per connection, so a second flag here would have the
  /// pilot typing the PIN again to update firmware on a connection already
  /// authenticated to save settings.
  Future<SaveOutcome?> authenticate(String pin) => _authenticate(pin);

  /// Authenticates with the remembered PIN when this connection has not
  /// authenticated yet. Returns true when the connection is authenticated
  /// afterwards. For the DFU session, which asks the pilot only when this
  /// fails.
  Future<bool> authenticateRemembered() async =>
      await _ensureAuthenticated(null) == null;

  /// Returns null when the connection is authenticated, or the outcome to
  /// report.
  ///
  /// A typed [pin] wins. Without one the remembered PIN is tried, and a
  /// refusal of it is not "PIN incorreto" — the pilot typed nothing — so it is
  /// forgotten and reported as [SaveNeedsPin], which prompts.
  Future<SaveOutcome?> _ensureAuthenticated(String? pin) async {
    if (_authenticated) return null;
    if (pin != null) return _authenticate(pin);

    final remembered = await _pinStore?.read();
    if (remembered == null) return const SaveNeedsPin();

    final auth = await _authenticate(remembered);
    if (auth is SaveWrongPin) {
      await _pinStore?.clear();
      return const SaveNeedsPin();
    }
    return auth;
  }

  /// Returns null when authentication succeeded, or the outcome to report.
  Future<SaveOutcome?> _authenticate(String pin) async {
    // The firmware compares raw characters against Settings' PIN and requires
    // an exact length match. No local length rule: inventing a 4-8 character
    // check that AUTH does not enforce would refuse something the controller
    // accepts.
    final result = await _retrying(op: _opAuth, payload: pin.codeUnits);

    switch (result) {
      case ControlOk():
        _authenticated = true;
        await _pinStore?.write(pin);
        return null;
      case ControlRefused(:final status):
        return switch (status) {
          ControlStatus.errState => const SaveRefusedArmed(),
          ControlStatus.errAuth => _lostSession(SaveWrongPin.new),
          ControlStatus.errBusy => const SaveBusy(),
          _ => const SaveFailed(),
        };
      case ControlTimeout():
        return const SaveFailed(SaveFailure.noAnswer);
      case ControlDropped():
        return const SaveFailed(SaveFailure.linkLost);
    }
  }

  /// Asks the controller what it now holds, rather than assuming the values
  /// that were just sent.
  ///
  /// A band drawn from what the app *believes* it wrote is assumed data, and
  /// this codebase refuses assumed data everywhere else. A failure here does
  /// not undo the write — the controller already accepted it — so the outcome
  /// is still success, with the confirmation simply absent.
  Future<SaveOutcome> _reread(ConfigGroup group) async {
    final result = await _retrying(op: _opCfgGet, payload: [group.id]);
    if (result is! ControlOk) return const SaveOk();

    final outcome = switch (group) {
      ConfigGroup.power => SaveOk(
          power: PowerConfig.decode(result.payload, version: protocolVersion),
        ),
      ConfigGroup.thermal =>
        SaveOk(thermal: ThermalConfig.decode(result.payload)),
      ConfigGroup.bms => SaveOk(bms: BmsConfig.decode(result.payload)),
      ConfigGroup.system =>
        SaveOk(system: SystemConfig.decode(result.payload)),
    };

    onGroupRead?.call(outcome);
    return outcome;
  }

  SaveOutcome _lostSession(
      [SaveOutcome Function() make = _needsPinAfterLoss]) {
    // The firmware fails closed: a bad PIN clears whatever this connection had
    // already earned, so the app must not believe it is still authenticated.
    final hadSession = _authenticated;
    _authenticated = false;
    // Only report a *lost* session when there was one to lose.
    if (!hadSession && identical(make, _needsPinAfterLoss)) {
      return const SaveNeedsPin();
    }
    return make();
  }

  static SaveOutcome _needsPinAfterLoss() =>
      const SaveNeedsPin(sessionLost: true);

  /// Sends a request, resending only on a timeout.
  ///
  /// Safe for exactly the two opcodes used here: `AUTH` with the same correct
  /// PIN and `CFG_SET` with the same payload both land on the same state. It
  /// would not be safe for `PIN_CHANGE` or `SESSION_RESET`, which is why the
  /// session itself never retries and each caller decides.
  Future<ControlResult> _retrying({
    required int op,
    required List<int> payload,
  }) async {
    ControlResult result = const ControlTimeout();
    for (var attempt = 0; attempt < _attempts; attempt++) {
      result = await _session.request(op: op, payload: payload);
      if (result is! ControlTimeout) return result;
    }
    return result;
  }
}
