import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fly_app/protocol/bms_scan.dart';
import 'package:fly_app/protocol/config_groups.dart';
import 'package:fly_app/protocol/control_frame.dart';
import 'package:fly_app/protocol/mac_address.dart';
import 'package:fly_app/state/config_editor.dart';
import 'package:fly_app/state/control_session.dart';
import 'package:fly_app/state/pin_store.dart';

import 'fake_session.dart';

/// A valid 17-byte Thermal group: motor 80–100 °C, ESC 70–95 °C.
Uint8List thermalBytes({int motorStartMc = 80000}) {
  final d = ByteData(17);
  d.setInt32(0, motorStartMc, Endian.little);
  d.setInt32(4, 100000, Endian.little);
  d.setInt32(8, 70000, Endian.little);
  d.setInt32(12, 95000, Endian.little);
  return d.buffer.asUint8List();
}

const thermalPayload = ThermalConfig(
  motorReductionStartC: 80,
  motorMaxC: 100,
  escReductionStartC: 70,
  escMaxC: 95,
  motorTempSource: 0,
);

class MemoryPinStore implements PinStore {
  MemoryPinStore([this.pin]);
  String? pin;

  @override
  Future<String?> read() async => pin;

  @override
  Future<void> write(String pin) async => this.pin = pin;

  @override
  Future<void> clear() async => pin = null;
}

void main() {
  late FakeSession session;
  late ConfigEditor editor;

  setUp(() {
    session = FakeSession();
    editor = ConfigEditor(session);
  });

  group('the PIN is asked for lazily', () {
    test('a first save with no PIN asks for one and sends nothing', () async {
      final outcome = await editor.saveThermal(thermalPayload);

      expect(outcome, isA<SaveNeedsPin>());
      expect(session.sent, isEmpty,
          reason: 'nothing should reach the controller before authenticating');
    });

    test('a PIN authenticates, then the write goes out', () async {
      session.queueOk(); // AUTH
      session.queueOk(); // CFG_SET
      session.queueOk(thermalBytes()); // CFG_GET re-read

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveOk>());
      expect(session.sent, hasLength(3));
      expect(session.sent[0].op, 0x01, reason: 'AUTH');
      expect(session.sent[0].payload, '1234'.codeUnits);
      expect(session.sent[1].op, 0x11, reason: 'CFG_SET');
      expect(session.sent[1].payload.first, ConfigGroup.thermal.id);
      expect(session.sent[2].op, 0x10, reason: 'CFG_GET re-read');
    });

    test('a second save on the same session does not ask again', () async {
      session.queueOk();
      session.queueOk();
      session.queueOk(thermalBytes());
      await editor.saveThermal(thermalPayload, pin: '1234');

      session.sent.clear();
      session.queueOk();
      session.queueOk(thermalBytes());

      expect(await editor.saveThermal(thermalPayload), isA<SaveOk>());
      expect(session.sent.first.op, 0x11, reason: 'straight to CFG_SET');
    });
  });

  group('a remembered PIN', () {
    late MemoryPinStore store;

    ConfigEditor remembering(String? pin) {
      store = MemoryPinStore(pin);
      return ConfigEditor(session, pinStore: store);
    }

    test('an accepted PIN is remembered', () async {
      final editor = remembering(null);
      session.queueOk(); // AUTH
      session.queueOk(); // CFG_SET
      session.queueOk(thermalBytes());

      await editor.saveThermal(thermalPayload, pin: '1234');

      expect(store.pin, '1234');
    });

    test('a refused PIN is not remembered', () async {
      final editor = remembering(null);
      session.queue(const ControlRefused(ControlStatus.errAuth));

      expect(await editor.saveThermal(thermalPayload, pin: '9999'),
          isA<SaveWrongPin>());
      expect(store.pin, isNull);
    });

    test('a new connection saves without asking', () async {
      final editor = remembering('1234');
      session.queueOk(); // AUTH with the remembered PIN
      session.queueOk(); // CFG_SET
      session.queueOk(thermalBytes());

      expect(await editor.saveThermal(thermalPayload), isA<SaveOk>());
      expect(session.sent.first.op, 0x01, reason: 'AUTH');
      expect(session.sent.first.payload, '1234'.codeUnits);
    });

    test('a stale remembered PIN is forgotten and the pilot is asked',
        () async {
      final editor = remembering('0000');
      session.queue(const ControlRefused(ControlStatus.errAuth));

      final outcome = await editor.saveThermal(thermalPayload);

      expect(outcome, isA<SaveNeedsPin>(),
          reason: 'the pilot typed nothing, so "PIN incorreto" would be a lie');
      expect((outcome as SaveNeedsPin).sessionLost, isFalse);
      expect(store.pin, isNull);
      expect(session.sent, hasLength(1), reason: 'AUTH only, nothing written');
    });

    test('a typed PIN wins over the remembered one', () async {
      final editor = remembering('0000');
      session.queueOk();
      session.queueOk();
      session.queueOk(thermalBytes());

      await editor.saveThermal(thermalPayload, pin: '1234');

      expect(session.sent.first.payload, '1234'.codeUnits);
      expect(store.pin, '1234');
    });

    test('armed with a remembered PIN reports armed, never asks', () async {
      final editor = remembering('1234');
      session.queue(const ControlRefused(ControlStatus.errState));

      expect(await editor.saveThermal(thermalPayload), isA<SaveRefusedArmed>());
      expect(store.pin, '1234', reason: 'armed says nothing about the PIN');
    });

    test('a PIN change remembers the new PIN', () async {
      final editor = remembering(null);
      session.queueOk(); // AUTH with the current PIN
      session.queueOk(); // PIN_CHANGE

      expect(await editor.changePin(current: '1234', next: '5678'),
          isA<SaveOk>());
      expect(store.pin, '5678');
    });

    test('authenticateRemembered uses the store and reports the result',
        () async {
      final editor = remembering('1234');
      session.queueOk();

      expect(await editor.authenticateRemembered(), isTrue);
      expect(editor.authenticated, isTrue);
    });

    test('authenticateRemembered with nothing stored sends nothing', () async {
      final editor = remembering(null);

      expect(await editor.authenticateRemembered(), isFalse);
      expect(session.sent, isEmpty);
    });
  });

  group('refusals', () {
    test('a wrong PIN reports itself and writes nothing', () async {
      session.queue(const ControlRefused(ControlStatus.errAuth));

      final outcome = await editor.saveThermal(thermalPayload, pin: '9999');

      expect(outcome, isA<SaveWrongPin>());
      expect(session.sent, hasLength(1), reason: 'AUTH only');
      expect(editor.authenticated, isFalse,
          reason: 'the firmware clears the session on a bad PIN');
    });

    test('armed reports armed and never asks for a PIN', () async {
      // gateRequest reports ErrState before ErrAuth precisely so a client does
      // not prompt for a password to do something refused either way.
      session.queue(const ControlRefused(ControlStatus.errState));

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveRefusedArmed>());
      expect(outcome, isNot(isA<SaveNeedsPin>()));
    });

    test('ErrBadArg is reported as divergence, not as pilot error', () async {
      session.queueOk(); // AUTH
      session.queue(const ControlRefused(ControlStatus.errBadArg));

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveRejectedByController>(),
          reason: 'the app accepted a value the firmware did not — the two '
              'validation copies have drifted');
    });

    test('ErrBadOp means the firmware cannot write at all', () async {
      session.queueOk();
      session.queue(const ControlRefused(ControlStatus.errBadOp));
      expect(await editor.saveThermal(thermalPayload, pin: '1234'),
          isA<SaveUnsupported>());
    });

    test('a lost session mid-save asks for the PIN again', () async {
      session.queueOk(); // AUTH
      session.queue(const ControlRefused(ControlStatus.errAuth)); // CFG_SET

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveNeedsPin>());
      expect(editor.authenticated, isFalse);
    });
  });

  group('retrying', () {
    test('a timed-out AUTH is resent, because AUTH is idempotent', () async {
      session.queue(const ControlTimeout());
      session.queueOk(); // AUTH, second attempt
      session.queueOk(); // CFG_SET
      session.queueOk(thermalBytes());

      expect(await editor.saveThermal(thermalPayload, pin: '1234'),
          isA<SaveOk>());
      expect(session.sent.where((r) => r.op == 0x01), hasLength(2));
    });

    test('a timed-out CFG_SET is resent, because writing twice is the same '
        'state', () async {
      session.queueOk(); // AUTH
      session.queue(const ControlTimeout());
      session.queueOk(); // CFG_SET, second attempt
      session.queueOk(thermalBytes());

      expect(await editor.saveThermal(thermalPayload, pin: '1234'),
          isA<SaveOk>());
      expect(session.sent.where((r) => r.op == 0x11), hasLength(2));
    });

    test('a dropped link is not retried', () async {
      session.queue(const ControlDropped());
      expect(await editor.saveThermal(thermalPayload, pin: '1234'),
          isA<SaveFailed>());
      expect(session.sent, hasLength(1));
    });

    test('giving up after three timeouts reports failure', () async {
      session.queue(const ControlTimeout());
      session.queue(const ControlTimeout());
      session.queue(const ControlTimeout());
      expect(await editor.saveThermal(thermalPayload, pin: '1234'),
          isA<SaveFailed>());
    });
  });

  group('the re-read', () {
    test('a successful write returns what the controller now holds', () async {
      session.queueOk();
      session.queueOk();
      // The controller reports something other than what was sent, which is
      // exactly why the app asks instead of assuming.
      session.queueOk(thermalBytes(motorStartMc: 85000));

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveOk>());
      expect((outcome as SaveOk).thermal!.motorReductionStartC,
          closeTo(85.0, 1e-9));
    });

    test('a write that lands but whose re-read fails is still a success',
        () async {
      session.queueOk(); // AUTH
      session.queueOk(); // CFG_SET
      session.queue(const ControlTimeout()); // re-read
      session.queue(const ControlTimeout());
      session.queue(const ControlTimeout());

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveOk>(),
          reason: 'the controller accepted it; only the confirmation is missing');
      expect((outcome as SaveOk).thermal, isNull);
    });
  });

  test('the power group saves through the same path', () async {
    session.queueOk();
    session.queueOk();
    session.queueOk(Uint8List(9));

    const power = PowerConfig(
      capacityMah: 20000,
      minVoltageMv: 42000,
      maxVoltageMv: 58800,
      powerControlEnabled: true,
      voltageDividerRatio: 11.05,
    );

    expect(await editor.savePower(power, pin: '1234'), isA<SaveOk>());
    expect(session.sent[1].payload.first, ConfigGroup.power.id);
  });

  test('a v2 editor re-reads the power group as 24 cells', () async {
    final v2Editor = ConfigEditor(session, protocolVersion: 2);
    final reply = ByteData(12)
      ..setUint16(0, 20000, Endian.little)
      ..setUint16(2, 7560, Endian.little)
      ..setUint16(4, 9960, Endian.little)
      ..setUint8(11, 24);
    session.queueOk();
    session.queueOk();
    session.queueOk(reply.buffer.asUint8List());

    const power = PowerConfig(
      capacityMah: 20000,
      minVoltageMv: 75600,
      maxVoltageMv: 99600,
      powerControlEnabled: true,
      voltageDividerRatio: 37,
      protocolVersion: 2,
      seriesCells: 24,
    );

    final outcome = await v2Editor.savePower(power, pin: '1234');

    expect((outcome as SaveOk).power!.seriesCells, 24);
    expect(outcome.power!.maxVoltageMv, 99600);
    expect(session.sent[1].payload.length, 13, reason: 'group byte + 12');
  });

  group('the action opcodes', () {
    test('a scan start needs the PIN, like any other write', () async {
      expect(await editor.startBmsScan(), isA<SaveNeedsPin>());
      expect(session.sent, isEmpty);
    });

    test('a scan start while armed never asks for a PIN', () async {
      session.queue(const ControlRefused(ControlStatus.errState));

      expect(await editor.startBmsScan(pin: '1234'), isA<SaveRefusedArmed>());
      // AUTH went out and was refused as armed; the scan itself never did.
      expect(session.sent, hasLength(1));
    });

    test('ErrBusy means a scan is already running', () async {
      session.queueOk();                                       // AUTH
      session.queue(const ControlRefused(ControlStatus.errBusy));

      expect(await editor.startBmsScan(pin: '1234'), isA<SaveBusy>());
      expect(session.sent.last.op, 0x21);
    });

    test('reading the scan status needs no PIN and no session', () async {
      session.queueOk([2, 0]);

      final state = await editor.readBmsScan();

      expect(state, isNotNull);
      expect(state!.status, BmsScanStatus.complete);
      expect(session.sent.single.op, 0x22);
      expect(editor.authenticated, isFalse);
    });

    test('a scan status that does not answer is null, not an empty scan',
        () async {
      // Nothing queued, so FakeSession answers ControlTimeout.
      expect(await editor.readBmsScan(), isNull);
    });

    test('the status read is not retried', () async {
      await editor.readBmsScan();
      expect(session.sent, hasLength(1));
    });

    test('pairing maps refusals like every other write', () async {
      session.queueOk();                                        // AUTH
      session.queue(const ControlRefused(ControlStatus.errBadOp));

      expect(await editor.pairRemote(pin: '1234'), isA<SaveUnsupported>());
      expect(session.sent.last.op, 0x24);
    });

    test('forgetting sends REMOTE_FORGET', () async {
      session.queueOk();                                        // AUTH
      session.queueOk();

      expect(await editor.forgetRemote(pin: '1234'), isA<SaveOk>());
      expect(session.sent.last.op, 0x25);
    });

    test('a buzzer preview past 100 is refused before it is sent', () async {
      expect(await editor.previewBuzzer(101, pin: '1234'),
          isA<SaveRejectedByController>());
      expect(session.sent, isEmpty);
    });

    test('a buzzer preview is never retried, because it makes a sound',
        () async {
      session.queueOk();                        // AUTH
      // Nothing queued for the preview, so it times out.
      expect(await editor.previewBuzzer(70, pin: '1234'), isA<SaveFailed>());
      expect(session.sent.where((s) => s.op == 0x26), hasLength(1));
    });

    test('the BMS group saves and re-reads through the same path', () async {
      session.queueOk();                                        // AUTH
      session.queueOk();                                        // CFG_SET
      session.queueOk([1, 1, 2, 3, 4, 5, 6]);                   // CFG_GET

      final outcome = await editor.saveBms(
          const BmsConfig(bmsType: 1, bmsMac: [1, 2, 3, 4, 5, 6]),
          pin: '1234') as SaveOk;

      expect(outcome.bms!.bmsType, 1);
      expect(session.sent[1].payload.first, ConfigGroup.bms.id);
    });

    test('the System group saves through the same path', () async {
      session.queueOk();                                        // AUTH
      session.queueOk();                                        // CFG_SET
      session.queueOk([70, 1, 0, 0, 0, 0, 0, 0]);               // CFG_GET

      final outcome = await editor.saveSystem(
          const SystemConfig(
              buzzerVolume: 70, throttleSource: 1, remoteMac: kUnsetMac),
          pin: '1234') as SaveOk;

      expect(outcome.system!.buzzerVolume, 70);
    });

    test('readSystemConfig is a plain open read', () async {
      session.queueOk([70, 1, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]);

      final config = await editor.readSystemConfig();

      expect(config!.remoteMac, [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]);
      expect(session.sent.single.op, 0x10);
    });
  });

  group('the re-read reaches whoever cached the group', () {
    test('a successful write hands the new values up', () async {
      // THE REGRESSION THIS COVERS.
      //
      // The repository fetched all four groups once per connection and
      // nothing ever updated them, so a saved threshold was invisible the
      // moment you left the screen and came back -- and the dials kept
      // drawing the thermal band from the values the connection opened with,
      // for the rest of that connection. A band from stale thresholds is the
      // one CLAUDE.md calls worse than no band, because it looks like
      // information.
      final reads = <SaveOk>[];
      final editor = ConfigEditor(session, onGroupRead: reads.add);

      session.queueOk();                            // AUTH
      session.queueOk();                            // CFG_SET
      session.queueOk(thermalBytes(motorStartMc: 70000));  // CFG_GET

      await editor.saveThermal(thermalPayload, pin: '1234');

      expect(reads, hasLength(1));
      expect(reads.single.thermal!.motorReductionStartC, closeTo(70, 1e-9));
    });

    test('a write whose re-read fails hands nothing up', () async {
      // The write landed; only the confirmation is missing. Publishing the
      // values the app *sent* would be assumed data, which is what the
      // re-read exists to avoid in the first place.
      final reads = <SaveOk>[];
      final editor = ConfigEditor(session, onGroupRead: reads.add);

      session.queueOk();   // AUTH
      session.queueOk();   // CFG_SET
      // Nothing for CFG_GET: it times out.

      final outcome = await editor.saveThermal(thermalPayload, pin: '1234');

      expect(outcome, isA<SaveOk>());
      expect(reads, isEmpty);
    });
  });

  group('a lost session is told apart from never having had one', () {
    test('the first save of a connection just asks', () async {
      final outcome = await editor.saveThermal(thermalPayload);

      expect(outcome, isA<SaveNeedsPin>());
      expect((outcome as SaveNeedsPin).sessionLost, isFalse);
    });

    test('ErrAuth after authenticating reports the session as lost', () async {
      // The controller clears authenticated_ in onCentralDisconnected(), and
      // that callback fires on the BLE server's disconnect -- which the
      // firmware also reaches when its own BMS client link changes. So a
      // pilot who authenticated a minute ago can be asked again, and a silent
      // second prompt reads as the app having lost the PIN it was given.
      session.queueOk();                                        // AUTH
      session.queueOk();                                        // CFG_SET
      session.queueOk(thermalBytes());                          // CFG_GET
      await editor.saveThermal(thermalPayload, pin: '1234');
      expect(editor.authenticated, isTrue);

      session.queue(const ControlRefused(ControlStatus.errAuth));

      final outcome = await editor.saveThermal(thermalPayload);

      expect(outcome, isA<SaveNeedsPin>());
      expect((outcome as SaveNeedsPin).sessionLost, isTrue);
      expect(editor.authenticated, isFalse);
    });
  });

  group('resetSession', () {
    test('authenticates, then sends SESSION_RESET once', () async {
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queueOk(); // SESSION_RESET
      final editor = ConfigEditor(s);

      final outcome = await editor.resetSession(pin: '1234');

      expect(outcome, isA<SaveOk>());
      expect(s.sent.map((r) => r.op), [0x01, 0x20]);
    });

    test('is not retried on a timeout', () async {
      final s = FakeSession()..queueOk(); // AUTH, then nothing
      final editor = ConfigEditor(s);

      final outcome = await editor.resetSession(pin: '1234');

      expect(outcome, isA<SaveFailed>());
      expect(s.sent.where((r) => r.op == 0x20), hasLength(1));
    });

    test('asks for the PIN on a fresh connection', () async {
      final editor = ConfigEditor(FakeSession());
      expect(await editor.resetSession(), isA<SaveNeedsPin>());
    });
  });

  group('changePin', () {
    test('authenticates with the current PIN and sends both', () async {
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queueOk(); // PIN_CHANGE
      final editor = ConfigEditor(s);

      final outcome = await editor.changePin(current: '0000', next: '4321');

      expect(outcome, isA<SaveOk>());
      expect(s.sent[0].op, 0x01);
      expect(s.sent[0].payload, '0000'.codeUnits);
      expect(s.sent[1].op, 0x28);
      expect(s.sent[1].payload, [4, ...'0000'.codeUnits, 4, ...'4321'.codeUnits]);
    });

    test('a wrong current PIN is reported as wrong, not as a lost session',
        () async {
      final s = FakeSession()
        ..queue(const ControlRefused(ControlStatus.errAuth)); // AUTH refused
      final editor = ConfigEditor(s);

      expect(
        await editor.changePin(current: '9999', next: '4321'),
        isA<SaveWrongPin>(),
      );
    });

    test('on an authenticated connection a wrong current PIN is still wrong',
        () async {
      final s = FakeSession()
        ..queueOk() // AUTH from an earlier save
        ..queue(const ControlRefused(ControlStatus.errAuth)); // PIN_CHANGE
      final editor = ConfigEditor(s);
      await editor.authenticate('0000');

      expect(
        await editor.changePin(current: '1111', next: '4321'),
        isA<SaveWrongPin>(),
      );
    });

    test('is sent once and never retried', () async {
      final s = FakeSession()..queueOk(); // AUTH, then PIN_CHANGE times out
      final editor = ConfigEditor(s);

      final outcome = await editor.changePin(current: '0000', next: '4321');

      expect(outcome, isA<SaveFailed>());
      expect(s.sent.where((r) => r.op == 0x28), hasLength(1));
    });

    test('only a PIN_CHANGE that went unanswered may have applied',
        () async {
      // AUTH times out: PIN_CHANGE was never sent, so the PIN cannot have
      // changed and the screen must not say it may have.
      final authLost = ConfigEditor(FakeSession());
      final early = await authLost.changePin(current: '0000', next: '4321');
      expect((early as SaveFailed).mayHaveApplied, isFalse);

      final authDropped = ConfigEditor(FakeSession()..queue(const ControlDropped()));
      final dropped = await authDropped.changePin(current: '0000', next: '4321');
      expect((dropped as SaveFailed).mayHaveApplied, isFalse);

      // AUTH answers, PIN_CHANGE does not.
      final late = await ConfigEditor(FakeSession()..queueOk())
          .changePin(current: '0000', next: '4321');
      expect((late as SaveFailed).mayHaveApplied, isTrue);

      final lateDrop = await ConfigEditor(FakeSession()
            ..queueOk()
            ..queue(const ControlDropped()))
          .changePin(current: '0000', next: '4321');
      expect((lateDrop as SaveFailed).mayHaveApplied, isTrue);
      expect(lateDrop.cause, SaveFailure.linkLost);
    });

    test('an invalid new PIN never leaves the phone', () async {
      final s = FakeSession();
      final editor = ConfigEditor(s);

      expect(
        await editor.changePin(current: '0000', next: '12'),
        isA<SaveRejectedByController>(),
      );
      expect(s.sent, isEmpty);
    });

    test('armed is reported as armed', () async {
      final s = FakeSession()
        ..queue(const ControlRefused(ControlStatus.errState)); // AUTH refused
      final editor = ConfigEditor(s);

      expect(
        await editor.changePin(current: '0000', next: '4321'),
        isA<SaveRefusedArmed>(),
      );
    });
  });

  group('log deletes', () {
    test('deleteLog authenticates and sends the name', () async {
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queueOk(); // LOG_DELETE
      final editor = ConfigEditor(s);

      expect(await editor.deleteLog('a.csv', pin: '1234'), isA<SaveOk>());
      expect(s.sent[1].op, 0x42);
      expect(s.sent[1].payload, [5, ...'a.csv'.codeUnits]);
    });

    test('a name the encoder refuses fails without sending', () async {
      final s = FakeSession();
      final editor = ConfigEditor(s);

      expect(await editor.deleteLog('a b.csv', pin: '1234'), isA<SaveFailed>());
      expect(s.sent, isEmpty);
    });

    test('a file already gone counts as deleted', () async {
      // A retried delete whose first reply was lost finds nothing: that is
      // the outcome the pilot asked for.
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queue(const ControlRefused(ControlStatus.errNotFound));
      final editor = ConfigEditor(s);

      expect(await editor.deleteLog('a.csv', pin: '1234'), isA<SaveOk>());
    });

    test('deleteAllLogs sends 0x43 and is retried on a timeout', () async {
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queue(const ControlTimeout())
        ..queueOk();
      final editor = ConfigEditor(s);

      expect(await editor.deleteAllLogs(pin: '1234'), isA<SaveOk>());
      expect(s.sent.where((r) => r.op == 0x43), hasLength(2));
    });

    test('ErrNotFound elsewhere is still a failure', () async {
      final s = FakeSession()
        ..queueOk() // AUTH
        ..queue(const ControlRefused(ControlStatus.errNotFound));
      final editor = ConfigEditor(s);

      expect(await editor.forgetRemote(pin: '1234'), isA<SaveFailed>());
    });
  });

  group('readBmsScanDetail', () {
    test('sends the index, open and unauthenticated', () async {
      final s = FakeSession()
        ..queueOk([1, 2, 3, 4, 5, 6, 0xC3, 1, 0, 0]);
      final editor = ConfigEditor(s);

      final r = await editor.readBmsScanDetail(4);

      expect(s.sent.single.op, 0x2B);
      expect(s.sent.single.payload, [4]);
      expect(r.detail!.mac, [1, 2, 3, 4, 5, 6]);
      expect(r.unsupported, isFalse);
    });

    test('old firmware is unsupported', () async {
      final s = FakeSession()
        ..queue(const ControlRefused(ControlStatus.errBadOp));
      final r = await ConfigEditor(s).readBmsScanDetail(0);
      expect(r.detail, isNull);
      expect(r.unsupported, isTrue);
    });

    test('silence is nothing, not unsupported', () async {
      final r = await ConfigEditor(FakeSession()).readBmsScanDetail(0);
      expect(r.detail, isNull);
      expect(r.unsupported, isFalse);
    });
  });
}
