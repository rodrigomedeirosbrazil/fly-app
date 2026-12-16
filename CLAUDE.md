# Fly App — Claude Code Guide

Flutter app (Android, iOS and the web) that reads live telemetry from the
[fly-controller](https://github.com/rodrigomedeirosbrazil/fly-controller)
electric paramotor controller over BLE.

Two sibling repos: **fly-controller** (the ESP32-C3 firmware) and
**fly-throttle** (the wireless remote throttle). This app talks only to
fly-controller, and only listens.

## Build System

**Framework:** Flutter 3.47.3 (stable) · **Dart SDK:** ^3.13.3

```bash
flutter test                  # 1000 tests, no hardware needed
flutter analyze               # must be clean
flutter build ios --release   # needs Xcode
flutter build apk --release   # signed APK, ~45 MB (all three ABIs)
flutter build apk --debug     # validates the Android config with no device
tool/build_web.sh             # web build for GitHub Pages, into build/web
```

The user manual lives in the **fly-controller** repo at `docs/manual/`, and its
app screenshots are drawn from this code:

```bash
tool/manual_screens.sh ../fly-controller   # renders 20 screens, copies them to docs/manual/img
```

It is a widget test run with `--update-goldens`, kept in `tool/` so plain
`flutter test` never runs it. It loads Roboto from the Flutter SDK by hand —
the test binding otherwise draws every glyph as a box — and the ⇄ fallback
from macOS. When a screen in the manual changes, rerun it and commit the
images in fly-controller.

`flutter build apk --debug` is worth knowing: it is the cheapest way to
exercise the manifest merger and the Kotlin compile, and it needs no phone.
`flutter analyze` and `flutter test` touch none of that. In the same way
`flutter build web --release` is the check for the web guard in
`web/index.html` (`overscroll-behavior: none`, which keeps the pull on the
status row from being read as pull-to-refresh and reloading the page).

Handing the APK to another pilot:

```bash
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Unlike the iOS build, **an Android APK does not expire.** Whoever receives it
keeps a working copy indefinitely.

**Cutting a release.** `pubspec.yaml` carries the version, so the bump is a
commit and the tag follows it:

```bash
# tag 2026-10-04.1  →  version: 2026.10.4+2026100401
git commit -am "build: release 2026-10-04.1"
git tag 2026-10-04.1 && git push origin main 2026-10-04.1
```

The tag publishes **both** the APK and the web app — see Web below.

Push the tag by name. `--follow-tags` pushes only annotated tags, and
`git tag <name>` makes a lightweight one, so it would leave the tag behind and
the workflow would never run.

The workflow refuses a tag that disagrees with the pubspec. The build number
is the tag flattened to `YYYYMMDDNN`; the name is `YYYY.M.D` because iOS
accepts only period-separated integers there. Build iOS from the same commit
so the iPhone reports the version it actually is.

It also refuses a tag that is not `AAAA-MM-DD.N` with `N` written without
leading zeros — the rule `releaseBuildNumber` applies. A release the app
cannot parse is a release the update notice never shows, so the failure would
be invisible to everyone but the pilots who never get told.

Installing on a connected iPhone:

```bash
flutter build ios --release && flutter install --release -d <device-id>
```

**`flutter install` does not build.** It packages whatever is already in
`build/`, so on its own it will happily reinstall a stale binary and report
success. Always `flutter build` first, or use `flutter run`. Check
`stat -f "%Sm" build/ios/iphoneos/Runner.app/Runner` against your last edit if
the device shows no change.

**`flutter install` can hang indefinitely on a wireless device**, and so can
`flutter devices` — both were observed sitting past a 10-minute timeout with
the phone unlocked and reachable. `devicectl` talks to it directly and does
not:

```bash
xcrun devicectl list devices
xcrun devicectl device install app --device <udid> build/ios/iphoneos/Runner.app
xcrun devicectl device process launch --device <udid> br.com.medeirostec.aerovolt
```

Still build with `flutter build ios --release` first — `devicectl` installs
whatever is in `build/`, with the same staleness trap as `flutter install`.

`flutter devices` lists connected hardware. An emulator or simulator is useless
here — neither has a Bluetooth radio.

## Dependencies

| Package | Version | Why |
|---|---|---|
| `flutter_blue_plus` | 2.3.12 | BLE central. **See Licensing below.** |
| `permission_handler` | 13.0.2 | Android 12+ runtime BLUETOOTH_SCAN / CONNECT |
| `wakelock_plus` | 1.8.0 | Screen stays on in flight |
| `shared_preferences` | 2.5.5 | Remembers the panel choices, the buzzer mute and the controller PIN |
| `flutter_svg` | 2.3.0 | Renders the tintable Aerovolt logo |
| `audioplayers` | 6.8.1 | Mirrors the controller's buzzer. **See below.** |
| `file_picker` | 12.3.0 | The pilot supplies the firmware `.bin` |
| `share_plus` | 13.3.1 | Exports a downloaded flight log to the share sheet |
| `web` | 1.1.1 | **Web only.** Blob download, share and new tab for a downloaded log |
| `flutter_launcher_icons` | 0.14.4 | **Dev only.** Generates the icon sets |

Plugins resolve through **Swift Package Manager**, not CocoaPods — Flutter 3.47
migrated. There is no Podfile.

`pubspec.lock` is committed on purpose. Flutter's default gitignore drops it,
but that rule is for packages; for an application it means two builds of the
same tag can resolve different dependencies.

## The wire contract

The controller advertises as **`FlyController`** with a Nordic UART Service and
notifies one ASCII line per second:

| | |
|---|---|
| Service | `6E400001-B5A3-F393-E0A9-E50E24DCCA9E` |
| TX characteristic (notify only) | `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` |
| Sentence | `$XCTOD,<at least 16 comma-separated fields>\r\n` (trailing fields ignored) |

**There is no write characteristic.** This app can listen and nothing else.
Every command, setting and firmware update is phase 2 or later — see
[docs/ROADMAP.md](docs/ROADMAP.md).

The canonical field table lives in the firmware repo at
`docs/XCTOD-PROTOCOL.md`. `lib/protocol/xctod_parser.dart` is a **second
implementation of that contract in another repository**, with no shared package
between them — the same situation as `RemoteLinkProtocol.h` between
fly-controller and fly-throttle.

> Fields are read **by position**. Inserting a field anywhere but the end
> shifts every later one and breaks this parser silently — it will decode, just
> into the wrong columns. A firmware change to the sentence is a change to this
> repo too.

## The binary wire contract

The controller also serves a **Fly Control** GATT service carrying a 56-byte
binary telemetry struct at 1 Hz. It is not advertised — the 31-byte
advertising payload cannot hold a second 128-bit UUID — so the scan filter
stays on the NUS UUID and the service is found only after connecting.

| | |
|---|---|
| Service | `D4CF0001-9B9D-4BFD-8F7F-40C6989D3EA9` |
| `INFO` (read) | `D4CF0002-…` — 28 bytes, static for the session |
| `TELEMETRY` (notify) | `D4CF0003-…` — 56 bytes |
| `CMD` (write) | `D4CF0004-…` — `[op][seq][len][payload]` |
| `RSP` (notify) | `D4CF0005-…` — `[op][seq][status][len][payload]` |

`lib/protocol/control_telemetry_codec.dart` is the **second** hand-duplicated
fly-controller header in this repo, after `xctod_parser.dart`. The definition
of record is `src/BleControl/ControlProtocol.h`, described by
`docs/BLE-CONTROL-PROTOCOL.md`. Fields are read **by offset**, so the hazard is
identical to the CSV one: a field that moves in the firmware decodes silently
into the wrong column here. `test/ControlProtocolTest.cpp` there and
`test/protocol/control_telemetry_codec_test.dart` here pin the same numbers,
and they are the only thing that catches it.

### Service presence is the capability handshake

Firmware without the service simply does not have it, so a client that fails
to find it falls back to `$XCTOD`. **Do not delete that fallback.**

The source is chosen at discovery and **fixed once the first frame renders**.
Three things fall back, and all three can only happen before anything reaches
the screen: the service is absent, `INFO` will not read, or the first frame
carries an unknown struct `ver`. After that the source is locked — a flip
mid-flight would silently change which readings exist, and the flight clock
would vanish under a pilot reading it. `lib/state/telemetry_source_policy.dart`
is pure and table-tested for the same reason `ble_permission_policy.dart` is.

### The telemetry gate is the frame's `ver`; Power encoding follows `INFO.protocolVersion`

`kSupportedProtocolVersions` is `{1, 2}`. The struct carries its own version at
offset 0, and the telemetry codec accepts the versions in that set; any other
is rejected whole and falls back to `$XCTOD`. Version 1 means pack voltage in
mV and 14 cells. Version 2 means voltage in 10 mV and a cell count that the
controller reports (10-26), with the Power group growing from 9 to 12 bytes
(reference current and cell count appended).

**The conversion lives only in the codecs** (`control_telemetry_codec.dart`
and `config_groups.dart`). Everything above them sees mV and a cell count.
`PowerConfig` carries the `protocolVersion` it was decoded with, so a save
always encodes the way that controller expects, and sends `referenceCurrentA`
back unchanged. `INFO.protocolVersion` reaches `ConfigEditor` and the
repository for that; when INFO was not read, v1 is assumed.

An INFO version outside the set sets `TelemetryRepository.protocolUnsupported`.
The link clears INFO when it falls back, so the repository latches the verdict
(per connection) when the first frame is rejected: the flight screen shows "Atualize o app" and the flight data still arrives
through `$XCTOD`.

### A short packet is corruption, not an old struct

`ControlTelemetryCodec.kMinTelemetryLength` is **56**. Longer packets decode their first 56 bytes,
so future firmware works. Shorter ones are rejected whole and counted.

At every supported version no older struct exists, so a short packet can only be
corruption or an ATT-truncated notification — which is what the rejected-frame
counter on the connection screen exists to diagnose. Decoding as far as the
bytes go would turn a 20-byte fragment into a panel of plausible readings with
the counter at zero. Same rule as the CSV parser: a malformed frame is
rejected whole, because conflating it with a missing reading produces a
screenful of convincing nulls.

**`rejectedFrames` now counts binary frames too.** Its meaning on the
connection screen is unchanged.

### Absence has three sources and one answer

`validity` bits cover availability (does this build produce the reading at
all): current, RPM, power, BMS, per-cell. `signalStates` packs sensor *health*
two bits at a time for motor temp, ESC temp and battery voltage — `Absent`,
`Stale`, `Invalid`, `Valid` — and **only `Valid` means the number can be
trusted, because zero is a legitimate reading**. `socCc` has neither and is
always present; `socVolt` has neither but follows the battery-voltage state,
because a percentage derived from a distrusted voltage is not a reading.

All three collapse to `null` in `TelemetryFrame`, so every widget keeps the
hide-don't-print-zero rule for free. The states themselves are carried
alongside, so the decode stays lossless.

### The BMS tail is the BMS's own numbers

Telemetry bytes 58–68 carry the pack voltage, current, SoC and cell count
**as the BMS reports them** — not the controller's divider reading — plus
`bmsLinkState`. The four readings follow the existing BMS validity bit; the
link state is always known. All five are read only when the packet is at
least 69 bytes, so older firmware decodes exactly as before.

### The BMS alerts are the firmware's verdict

Telemetry byte 78 is `bmsAlerts`: `0x01` low cell, `0x02` high delta, `0x04`
high temperature. It is read only when the packet is at least 79 bytes, so
older firmware gives `null` (absent, not "all clear"); there is no validity
bit, and a bit this build does not know is ignored. The alerts are warn-only —
they never limit power or disarm — and the bit values are part of the second
hand-duplicated header, `control_telemetry_codec.dart`.

**Do not recompute them from `cellMinMv`/`cellDeltaMv`.** The firmware applies
hysteresis, a 3 s debounce and a cutoff from the BMS-reported cell count that
the app does not see, so a local copy would disagree with the aircraft.

### The request channel answers nothing when it fails

`CMD` and `RSP` carry requests and replies, matched by a one-byte sequence.
`lib/state/control_session.dart` owns that matching and is pure — it takes a
transport, so timeouts and sequence races test in milliseconds.

**A timeout is the only failure detector that exists.** The firmware answers
neither a malformed frame, because it cannot know which sequence to reply to,
nor a request its queue dropped — `ControlRequestQueue` is four deep, discards
the *newest* on overflow, and returns before any dispatch. The session waits
2 s, which is generous against a firmware loop that already ticks at 1 Hz and
well clear of its 10 s task watchdog.

**Sequences start at 1 and never reach 0.** That is what makes demultiplexing
free: `seq` 0 is reserved for unsolicited events, no pending request can carry
it, so an event falls through to `ControlSession.events` with no special case.
They also count upward without coming round again early — a request that timed
out may still have a reply in flight, and a reused number would let it complete
something else.

**The session never retries**, because it cannot tell a lost request from a
slow one. `PIN_CHANGE`, `SESSION_RESET` and `BUZZER_PREVIEW` are not safe to
repeat. Callers that know their request is a read retry themselves; the
thermal fetch does, three times.

A request may not exceed **32 bytes** of payload (`kMaxCommandPayload`). The
firmware copies it into a fixed queue slot and drops the whole request when it
does not fit, with no reply — so `encodeCommand` throws instead of sending.

Two rules with no UI behind them yet, recorded because subsystem 3 inherits
them: **`errState` must never prompt for a PIN** (`gateRequest()` reports armed
before auth precisely so a client does not ask for a password to do something
refused either way), and **`errBadOp` means "this firmware cannot do that"**,
not an error to show.

### The thermal thresholds are the pilot's numbers, or nothing

`CFG_GET` of the `Thermal` group (17 bytes, id 1) is fetched **once per
connection**, triggered by the first decoded binary frame rather than by
connecting — at that point the source is settled and the service has produced
something.

**Nothing is cached.** The app cannot distinguish one controller from another
and the pilot can change these from the web portal, so a remembered threshold
would draw a stripe at a temperature that is not this aircraft's. A threshold
that is wrong is worse than none, because it looks like information.

**Stripes are drawn only when `0 < start < end`.** An unconfigured NVS returns
zeros, and stripes at zero would mark the whole scale as over the limit, so the
rule still holds. Motor and ESC are judged separately.

**Thresholds are stripes, and the whole arc takes the zone's colour.** Amber
stripe at the reduction start, red at the maximum; the value arc is green below
the first, amber between, red from the second (`gauge_levels.dart`). Leaving a
level needs 2 °C below its threshold, so a motor on a stripe does not flicker.
The alert card shares those thresholds and that hysteresis (its list is cached
and rebuilt only when the frame or the thermal configuration changes identity),
but it also reflects the firmware's own `limitCauses`, so it may be amber while
a dial is still green. That is deliberate: the firmware is the truth about a
reduction, so do not "fix" the mismatch by ignoring `limitCauses`. The first
band drawing — a translucent ramp and a solid cut — read as two states at once.

The dial's scale stays **fixed at 140 °C**; only the stripes are configured. The
needle angle has to mean the same temperature on every aircraft and across a
configuration change, or the pilot's sense of where it sits when things are
fine stops transferring.

### Writing needs a PIN, and the app remembers it

`AUTH` (`0x01`) carries the PIN as raw characters. `BleControl::handleAuth`
requires an **exact length match** before comparing, and **fails closed**: a
wrong PIN clears whatever authentication the connection had already earned.

The app asks for it on the **first save of a connection**, never on opening the
settings screen — reads are open, so the screen shows current values without
prompting, and the flight panel prompts for nothing ever. The firmware clears
`authenticated_` in `onCentralDisconnected()`, so authentication stays
per connection.

**The last PIN the controller accepted is remembered** (`PinStore`,
`lib/state/pin_store.dart`, plain `SharedPreferences` key `controllerPin`).
That is a deliberate choice: the PIN only keeps a pilot from writing to the
wrong aircraft by mistake, it is not a secret worth a keychain. `ConfigEditor`
tries the remembered PIN when a write arrives without one; if the controller
refuses it, it is forgotten and the outcome is `SaveNeedsPin`, not
`SaveWrongPin`, because the pilot typed nothing. A typed PIN always wins, and
`PIN_CHANGE` stores the new one. The DFU session tries it through
`DfuTransport.authenticateRemembered()` before `DFU_BEGIN`. One PIN for every
controller: a second aircraft with a different PIN costs one refused `AUTH` and
a prompt.

**`ErrState` must never produce a PIN prompt.** `gateRequest()` reports armed
*before* auth precisely so a client does not ask for a password to do something
that would be refused either way.

`AUTH` and `CFG_SET` are **idempotent** — the same correct PIN, or the same
payload, lands on the same state — so `ConfigEditor` retries them on a timeout.
`PIN_CHANGE` is not, which is why the session itself never retries and each
caller decides.

### The clock is set without asking

`SET_TIME` (`0x27`) goes out once per connection on the first **disarmed**
binary frame, the way the portal posts `/api/settime` on every page load. The
controller's only clock consumer is the `Logger`, which dates file names and
stamps rows in UTC, and it has no battery-backed clock — so every connection
syncs again.

It needs no PIN because fly-controller made it PIN-free, for parity with the
portal route, which never checked one: the worst abuse is a wrong timestamp on
a log. Firmware from before that answers `ErrAuth`, and `ClockSync` ends
**silently** — the flight panel prompts for nothing, and a PIN prompt on
connect to date a log file would be the wrong trade.

It is still refused while armed, because a clock jump mid-flight splits one
flight's log across two time bases. `ErrState` therefore waits for the next
disarmed frame rather than giving up. A timeout is tried up to three times in
all, with the time **recomputed** on each attempt; resending the first payload
would set the controller two seconds slow.

`FakeLink` routes `SET_TIME` writes to `clockCommands` and answers them
itself, so the config tests that answer by index into `commands` are
untouched.

### The app validates more than the firmware, on purpose

`lib/protocol/settings_validation.dart` is the **fourth** hand-copied
fly-controller contract here. Its mirrored half comes from
`src/Settings/SettingsValidation.h`; its second half does not exist there.

The firmware says why it has no ordering check: *"the portal has never had one,
and adding it here would silently change what it accepts."* Sound for the
firmware, bad for a pilot — `Power::calcMotorTempLimit` returns 0 outright when
`reductionStart == maxTemp`, and `constrain(..., 0, 100)` pins it to 0 when
start is above max. Either way power is cut from the reduction start upward, so
`start 20 °C, max 10 °C` makes the motor unusable above 20 °C and that is found
on takeoff.

So the form refuses to produce it. **Do not "align" the two files by deleting
the ordering rules.** The divergence is the point, and it covers only values
nobody wants.

**`ErrBadArg` is the only detector of real drift.** Nothing checks that the two
copies agree, so a write the app accepted and the firmware refused means the
mirrored ranges have moved apart. It is reported as that, not as a pilot error.

### Settings is the only way out of the flight screen

(Besides the status chip, which disconnects — see "The connection screen is a
door, not a fallback".)

The entry sits in the drawer behind the CONFIGURAÇÕES bar — already outside the card stack,
already opened deliberately — and is **disabled with its reason** while armed
or on a connection with no request channel, rather than hidden. Fixed presence,
varying state, the same rule the status chips follow.

A gate the pilot sees before acting beats an `ErrState` arriving after the tap.
The screen itself also disables saving if the aircraft arms while it is open.

After a successful write the app **re-reads the group** instead of trusting the
values it just sent, because the stripes on the dials are drawn from them and
assumed data is what this codebase refuses everywhere else. A failed re-read is
still a success — the controller accepted the write; only the confirmation is
missing.

The flight-clock reset lives in Sistema, not in the drawer, although the
firmware allows it armed: it needs the PIN, and **the flight screen never
prompts for one**.

### A pushed route freezes unless its content listens

`MaterialPageRoute`'s builder runs **once**. Anything read from the repository
inside it is a snapshot, so the settings screens' content sits in a
`ListenableBuilder` on `TelemetryRepository`.

This shipped wrong once: `armed` was captured at push time, so arming the
aircraft while the settings screen was open did not disable saving. The
firmware still refused with `ErrState`, so nothing unsafe was written — but
the gate the pilot could see did not move. **Every widget test passed**,
because each pumped a fresh widget with the flag already set; they tested the
widget, not the wiring. `test/ui/settings/settings_navigation_test.dart` pins
the shape instead — both that saving is available when disarmed and that it
disables when arming happens mid-screen.

The same trap caught the PIN dialog: a pushed route runs its builder once, so
the `TextEditingController` it created became stale as the user typed. When
the dialog dismissed, `Navigator.pop` started the teardown and the controller
disposed while the `TextField` was still mounted. The controller is now owned
by the settings screen and outlives every dialog, because the route that
borrowed it cannot outlive the screen that created it.

### The settings screens mirror the portal

Four configuration areas — **all four live** — and, on the same index,
**Registros de voo** and **Firmware**. The power screen has per-cell voltage
entry with the pack total beside it, a dropdown of the pack sizes the portal
offers, and a voltage divider that is **derived, not typed** — the formula
comes from `src/WebServer/Pages/ConfigPowerPage.h`.
A pilot who knows one surface should recognise the other.

The cell count is `PowerConfig.seriesCells`: fixed at `kV1SeriesCells` (14) on
v1, configurable on v2 through the "Número de células" field (10-26). The
flight panel and the settings screens convert pack voltage to per-cell with it
(`perCellVolts`, `cellCountWarning` in `gauge_levels.dart`); with no count
known and no BMS the per-cell reading is blank, never pack / 14.

Validation (`settings_validation.dart`): on v2 min and max must be within
2.5-4.5 V times the cell count; on v1, 2500-63000 mV. The calibration
reference is 10-115 V. Changing the count keeps the typed per-cell values and
moves the pack totals, and warns to check the charger.

Calibration goes inert when `frame.voltage` is null — the codec already nulls
it unless the battery-voltage signal state is `Valid`, so "no trustworthy
reading" is the frame's rule rather than a second one.

"Restaurar padrão" writes the factory ratio that `INFO` carries at offset 49
(firmware from the portal-replacement release on). On older firmware it is
absent and so is the button — the ratio is a per-board compile-time
constant the app cannot otherwise know.

A save that needs the PIN resends **exactly what was asked**, held in
`_pending`. It used to rebuild from `widget.config`, which threw away a
calibration and still said "Gravado".

The BMS screen's ALERTAS card exists only when `CFG_GET` returned the 13-byte
`Bms` group, and a save sends back exactly the shape it read: 7 bytes for older
firmware, 13 with the typed thresholds otherwise. Sending 13 with defaults to a
firmware that answered 7 would overwrite thresholds nobody chose. The three
fields are whole numbers; anything `parseSetting` cannot read, or `55,5`,
disables Salvar instead of becoming a zero.

### A number field that cannot be read is not a zero

`TextInputType.number` is iOS's `numberPad`, which carries **no decimal
separator**. Four settings fields are decimal, so that alone made `3,15`
untypeable on an iPhone; they use `numberWithOptions(decimal: true)`.

`parseSetting` reads both separators — the labels are written `3,15 V`, which
is what a pilot types and what `double.parse` rejects — and returns **null**
rather than zero when it cannot read the field. The old `?? 0` was the real
hazard: `abc` in the motor reduction start became `0 °C`, which passes the
0..150 range *and* the `start < max` ordering rule, and would have been
written as a band cutting power from zero upward. That is the configuration
the ordering rules exist to refuse, reached around them.

The input filter is an allow-list of digits and separators, not a fixed-width
mask — these fields have different lengths, and a mask would fix each one's
shape in advance. It restricts the alphabet; the parse judges the format, and
the parse is the half that covers paste, hardware keyboards and `1.2.3`.

### `BMS_DETECT` is the one opcode this app refuses to send

`BluetoothBms::detectBmsTypeByMac()` disables all three BMS drivers, pauses
advertising, and performs a **blocking** `BLEClient::connect()`. On an
unresponsive address that outlasts the 10 s task watchdog
(`WDT_TIMEOUT_S`, panic=true) and **reboots the controller** — in flight, that
cuts the motor. It is the only opcode in the protocol that can do that, and
the only one the firmware pointedly excludes from `opAllowedWhileArmed`
*despite reading like a query*.

It is also unnecessary. `BMS_SCAN_STATUS` already carries a `detectedType` per
result, read from the advertisement without connecting. A result that
identified itself selects both the address and the type; one that did not
selects **only the address**, and the pilot names it from the dropdown. The
portal offers detection; this app does not, deliberately — the same family of
divergence as the validation gap, and for the same reason.

The test that pins it is `bms_settings_screen_test.dart`'s "a result with no
detected type leaves the dropdown alone". Overwriting the type with 0 would
look like a selection and silently turn the BMS off.

### The scan is offered only with no BMS configured

`startWebScan()` disconnects the BMS client and calls `scan->start()` in the
same loop iteration. A BLE disconnect is asynchronous, so with a BMS
configured the scan reliably loses that race and finds nothing — confirmed on
the aircraft, where the workaround was to set the type to Nenhum, save, and
only then scan.

So the button appears only when the **saved** type is 0. The dropdown reading
"Nenhum" is not enough: the controller still holds the BMS link until the
write lands, which is what `bms_settings_screen_test.dart`'s "the gate is the
saved type, not the dropdown" pins. Offering a button that cannot work is
worse than not offering it.

Manual entry stays available in both states — a BMS that is asleep never
advertises, and without it that pilot is back at the portal.

### A scan's count is not the length of its list

`BMS_SCAN_STATUS` returns `[status u8][count u8]` then eight bytes per result,
**truncated to fit one frame while `count` still reports the true total**. So
`total > results.length` is normal, not corruption, and the screen says
"Mostrando N de M" from `total`. Believing the list would under-report what the
controller saw.

The scan runs 5 s (`WEB_SCAN_DURATION_SECONDS`) and stores at most 16 results.
**Advertising is suppressed for its whole duration**: an existing connection
survives, but a client that drops cannot find the controller until it ends.
The screen says so rather than looking frozen.

Each result's name and services come from `BMS_SCAN_RESULT` (0x2B), one request
per result after the scan completes, keyed by MAC because the list is sorted by
signal. `ErrBadOp`, silence, or a reply that does not decode stops the fetch.

### Pairing has no readback, no timeout and no cancel

`REMOTE_PAIR` answers `Ok` the instant it raises a flag.
`RemoteLink::onReceive` clears that flag when the **first remote packet
arrives**, which may be never. There is no "is pairing" query, no cancel
opcode, and no firmware timeout.

So the only signal is **`remoteMac` in the System group turning non-zero**, and
the only limit is this app's own 60 s deadline. When it expires — or when the
pilot cancels — the controller is **still listening**, and the next remote
powered on nearby will be paired. The screen says exactly that. Claiming a
cancel the protocol cannot perform would be a lie the pilot acts on.

`RemotePairingController._poll` therefore counts every tick and evaluates the
deadline **even when the read does not answer**. Returning early on a null read
looked like the right instinct — a missed poll is not a failure — but it meant
a pairing on a link that went quiet waited forever, which is the one condition
under which the pilot most needs to be told.

**`REMOTE_FORGET` clears NVS, not the running peer.** `settings
.clearRemoteMac()` saves, and nothing tells `RemoteLink` to drop `peerMac_`, so
a remote already talking may keep working until the controller restarts. The
screen says that instead of promising more.

### The buzzer's two layers compose, they do not queue

`EVT_BEEP` (`0x80`) arrives on `RSP` with `seq = 0`, which is the *request*
sequence reserved for unsolicited events — the 13-byte payload carries the
sound ring's own `seq`, in a different space. `lib/protocol/beep_event.dart`
is the **fifth** hand-copied fly-controller contract here.

`BuzzerMirror` implements the policy, and the reference implementation is the
firmware's own telemetry page (`bzPlayQueue` in `TelemetryPage.h`):

- **Layer 1 is a state** — a looping tone on until stopped. Its events are
  *transitions*, so **a repeated `active: true` for a state already running is
  ignored.** Restarting the loop mid-cycle is the difference between a steady
  arm-charge tone and a stutter, and it is invisible to any test that only
  counts calls.
- **Layer 0 is an event** — a finite pattern. If a state is looping, it is
  **paused, the event plays, and the state resumes with its original
  pattern**. Playing both is two tones at once, which is not what the pilot
  hears standing beside the aircraft. The resume is timed rather than
  sample-accurate; the portal accepts the same imprecision.
- **`reps: 0` means continuous, and is capped at `kContinuousCap`.** Layer 0
  carries no stop event, so a literal reading leaves the phone sounding after
  the link drops — worse than a missed beep.
- **An unknown layer is ignored**, the same degrade-don't-throw rule
  `DisarmReason` follows.

**There is no backfill.** The firmware sends no backlog and this app invents
none: a low-battery warning from ten minutes ago, played now, is
disinformation. Unmuting replays nothing for the same reason — though a
*state* resumes, because it describes a condition the aircraft is still in.

### The gesture tones sweep, and the app has to derive that itself

The arm-charge and disarm-ramp tones climb in pitch. The firmware pushes a
beep event when a state **starts** — carrying the base 1800 Hz — and pushes
nothing when `main.cpp` retunes it on every on→off edge. So a client that
plays exactly what it is sent holds a flat tone while the aircraft sweeps,
which is what the first build did.

`gestureFrequencyFor` in `buzzer_mirror.dart` recomputes it from `armCharge`
and `powerScale`, which are in every telemetry frame, using the firmware's own
line: `1800 + scalar * (2500 - 1800) / 100`, from `main.cpp` and `config.h`.
**The sixth hand-copied fly-controller contract here**, and the only one that
is arithmetic rather than layout.

Retuning restarts the loop, and that is *not* the stutter the repeated
transition guard prevents: the pitch genuinely changed, and the firmware does
the same thing — `ToneTransition::Retune` is `toneOff(); toneOn(newFreq)`. An
unchanged frequency is ignored, which is what stops a 1 Hz caller restarting
the loop every second.

It steps at 1 Hz where the aircraft steps roughly ten times faster, so the
sweep is coarser than the real one. **The smooth fix belongs in the
firmware**: append the state frequency to the telemetry struct, which the
append rule allows without a version bump. Recorded in `ROADMAP.md`.

### A pattern is one buffer, not a timed sequence

`buildPatternWav` bakes every repetition and every gap into a single WAV, and
a state loop is one cycle played with `ReleaseMode.loop`. Playing one tone per
repetition with a Dart delay between carried the plugin's per-play latency
into every gap — on iOS that includes a temp-file write — so patterns ran
slower and looser than the piezo they mirror. The gaps are now
sample-accurate.

### The app must mix, never interrupt

The audio session is **`playback` + `mixWithOthers`** on iOS and requests
**no audio focus** on Android. Two separate requirements, and only that pair
satisfies both:

- **It must be audible on a silenced phone.** `ambient` was the first choice
  and it shipped mute: the plugin's own documentation says ambient is
  "Silenced by the Ring/Silent switch = Yes", and a pilot's phone is on
  silent, in a pocket, under a motor. `playback` ignores the switch.
- **It must not interrupt.** A pilot may be flying by XCTrack's vario, and an
  app that seized the session to beep would silence the instrument they are
  actually using. `mixWithOthers` is the override that stops `playback` doing
  that.

**No test protects this.** Nothing instantiates `AudioPlayersTonePlayer` —
that is the device seam, deliberately untested — so the category is guarded by
this paragraph and the comment in the file, and a change to it can only be
caught on a phone with the ring switch off.

Turning sound on plays a short confirmation tone, because otherwise the only
way to find out whether the phone can make one is to arm the aircraft. It
goes through the event path, so it pauses and resumes a running state tone
exactly as a real beep would.

The tone is a square wave built in memory at half amplitude — square because
that is what the controller's piezo makes and the point is that the two sound
like one instrument; half amplitude because a phone speaker clips a
full-scale square into a rasp. `buildSquareWaveWav` returns **empty** for
anything unplayable rather than a header describing samples that are not
there.

Mute lives in the drawer behind the CONFIGURAÇÕES bar, defaults to sound on, and is **not
persisted** — per-connection UI state, like everything else in that drawer.
The repository owns the flag; the screen must not keep a copy.

### Firmware bulk cannot travel on `CMD`

`CONTROL_QUEUED_PAYLOAD_MAX` is 32 bytes and `ControlRequestQueue` is four
deep and drops the **newest** on overflow. A 1.8 MB image through it is around
57,000 round trips into a queue designed to shed load. So control uses
`CMD`/`RSP` and bulk uses the characteristic the protocol reserved for it,
`D4CF0006-…`, **written without response**.

Write-without-response is what makes the transfer a minute rather than ten —
the phone pushes several packets per connection interval instead of waiting
for an ATT acknowledgement on each. It guarantees nothing in exchange, so
**every packet carries its absolute offset** and the image carries a CRC32.

**The characteristic is optional, and that is load-bearing today.** No
controller in existence has it: the firmware counterpart is specified in
`docs/BLE-DFU-FIRMWARE.md` and not yet written. A build that made its absence
fatal would take the app off every aircraft at once. No test covers that line
— discovery only runs against a real radio, and every test above substitutes
`FakeLink` wholesale — so it is guarded by a comment where it lives.

### Progress is what arrived, never what was sent

`DfuSession.progress` comes from `DFU_STATUS.received`, the highest
**contiguous** offset the controller has written. Bytes handed to the OS run
ahead of bytes that arrived on a write-without-response stream, so progress
taken from them reads 100% on a transfer that lost a third of itself — and the
pilot then commits a firmware the controller never fully received.

When everything has been sent and the count is short, the app **restarts from
the reported offset**. Nothing about a lossy stream tells either side which
packet went missing, and selective repeat over a link that already
retransmits underneath would be complexity serving nobody. Slower in the rare
case, correct in every case.

**`DFU_BEGIN` is never retried.** It erases a flash slot; a second erase on a
controller that merely answered slowly is worse than a reported failure. Same
reasoning as `PIN_CHANGE`, and the opposite of `AUTH` and `CFG_SET`.

### The packet has two limits, and only the smaller one is safe

`DFU_STATUS.chunkSize` is what the **controller** can receive in one write —
its negotiated ATT MTU minus 3. `FlyControllerLink.maxDfuWriteBytes` is what
**this phone** will send: `flutter_blue_plus` caps a write at
`MIN(the OS maximum, 512)` on both platforms and **rejects anything longer
outright**, before a byte leaves the phone. The packet is the minimum of the
two.

They are independent, which is the part that shipped wrong. The app used the
controller's number alone, and the two agreed for as long as the MTU stayed
low. Then one connection negotiated 517, the controller reported 514, the app
built a 514-byte packet, and the plugin refused every one of them for being
two bytes over its own cap. The transfer failed at 0% having sent nothing —
and the app reported it as a lost connection, because the refusal arrives as
a thrown exception from the write.

`mtuNow - 3` is the plugin's own accounting of that cap, not a guess at it:
on iOS `getMtu` is literally `MIN(maximumWriteValueLength, 512) + 3`. So the
app is checked against the same number the write is.

**The MTU is not stable across connections.** The same phone and the same
controller reported 247 on one connection and 517 on the next, so anything
derived from it has to be read per transfer rather than assumed.

### `received` is half the status, and the half that cannot say why

`DFU_STATUS` carries a **state** beside the byte count, and the app read only
the count for three rounds of failed diagnosis. Every fault on the controller
looks identical through `received` alone: a flash write that failed, a session
someone else aborted, a restart, and a controller that is merely slow all stop
advancing it — and a restart resets it to zero, which is indistinguishable
from a transfer that never began.

So `_checkControllerState` runs on **every** poll. `Error` means the
controller's own `Update.write()` failed and it will accept nothing further;
`Idle` after a successful `DFU_BEGIN` means the session is gone. Both are
reported as themselves.

**A stall is not silence.** When three windows in a row move nothing the
outcome is `DfuFailureReason.stalled`, never `noAnswer`: every poll in that
loop was answered, which is how the app knows it is stuck at all. It shipped
as "o controlador não respondeu" and pointed three rounds of diagnosis at a
link that was working.

The screen shows a **diagnostic trail** on failure — each request and what it
answered. A transfer crosses two repositories and a radio, and the one
sentence naming the outcome never contained the part in doubt, which was
always *which step*.

### The controller never says `Ready` on its own

`markVerifying()` and `markReady()` exist **only inside the firmware's
`DFU_COMMIT` handler**. A controller holding a complete, verified image sits
in `Receiving` until it is told to commit.

So the transfer ends when `received == size`, and the app goes straight to
ready. Polling for `DfuState.ready` first — which it did — waits for a
transition that requires the button the wait is blocking, and the pilot sees
"Verificando…" until they give up.

The CRC verdict is not skipped by this, it moves: `commitAllowed()` compares
the running CRC against what `DFU_BEGIN` promised, and a mismatch comes back
as the commit's own `ErrState`. **Which is why the commit's answer is read.**
It used to be discarded, so a refused commit was reported as a successful one
— the worst lie available here, because the pilot is told the firmware is
written and the aircraft is still running the old one.

### Three checks on the image, and the one nobody can make

`inspectImage` refuses an empty file, a file whose first byte is not `0xE9`
(every ESP32 application image starts with it), and anything larger than one
OTA slot — `0x1E0000`, from the firmware's `min_spiffs.csv`. The CRC32 is
CRC-32/ISO-HDLC, the value `esp_rom_crc32_le` and every zip tool produce; the
standard vectors are pinned in the test because a disagreement with the
firmware refuses every update after a full minute of transfer.

**None of them prove the image is for this controller.** A download from
GitHub is chosen by the controller's reported type (next section), which
narrows this but does not close it. XAG and Tmotor run
different builds and both pass all three. The firmware cannot tell either.
This is stated on the screen in as many words, above the send button rather
than in a dialog after it, because the failure it describes is a controller
that will not boot and the recovery is a USB cable.

Transfer and commit are separate buttons for the same reason: the transfer is
reversible until the moment it is not, and the irreversible half gets its own
press.

### Firmware comes from GitHub, chosen by the controller's own type

Opening the Firmware screen checks fly-controller's latest release
(`/releases/latest`, public, unauthenticated) and compares its tag with
`INFO.appVersion`. When the release is newer — or the installed version is not
a release tag at all, as on every `dev` build — the screen offers the image
for **this controller's type**, read from `INFO.controllerType`.

The type is a compile-time constant of the firmware build (`CONTROLLER_TYPE`
in `platformio.ini`), so it is trustworthy where `appVersion` is not. It
**reduces** the wrong-controller risk the previous section describes; it does
not remove it — a mislabelled release would still pass. The warning says
"escolhida pelo tipo que o controlador informou", never "verificada".

**The asset names are the eighth hand-copied fly-controller contract**, from
its `build-and-release.yml`: `firmware-xag-<tag>.bin`,
`firmware-tmotor-<tag>.bin`, `firmware-hobbywing-<tag>.bin`.
`firmware_update_policy.dart` builds the expected name and accepts it only on
an exact match in the release, so a rename there stops the offer rather than
fetching the wrong file.

**The app downloads only from URLs it built**, from a validated tag and a
built name. The API's `browser_download_url` is never read — the same rule as
the app update notice's `releasePageUrl`.

**Only the size is checked.** TLS keeps the bytes intact, the size the release
announced catches a truncated or overrunning body (reported as "Download
incompleto", worth retrying), and `inspectImage` still runs. A SHA-256 against
the API's `digest` would need `package:crypto` and would protect only against
a compromised GitHub, which would serve the matching digest too.

The download's limit is on **silence** (15 s between bytes), not on the total:
1.6 MB on a launch site's signal can legitimately take minutes. A refusal
whose body stalls is bounded the same way.

Nothing is cached and nothing appears outside the Firmware screen. Leaving the
screen cancels a download. Downloading is allowed while armed — it is network
only — and lands in the same slot a picked file does, so **Enviar** and
**Aplicar e reiniciar** are unchanged and still gated.

**Baixar is disabled during a transfer, not hidden**; it disappears only
where there is no DFU channel to send to. The last choice wins in both
directions: picking a file supersedes a download, and **Usar a imagem
baixada** re-adopts it without fetching again. `openSettings` takes an
optional `firmwareFeed` so no navigation test builds a real HTTP client.

### Flight logs are read by offset, over the request channel

`LOG_LIST` (`0x40`), `LOG_READ` (`0x41`), `LOG_DELETE` (`0x42`) and
`LOG_DELETE_ALL` (`0x43`) — `lib/protocol/log_protocol.dart` is the
**seventh** hand-copied fly-controller contract here. The design is
`docs/superpowers/specs/2026-10-02-portal-replacement-design.md`, Part 1.

Bulk travels on `CMD`/`RSP` rather than a streaming characteristic because the
whole partition is 128 KB: one round trip per ≤ 232-byte chunk is tens of
seconds at worst, and every read is **idempotent**, so a timeout simply asks
for the same offset again. There is no CRC, deliberately: replies are
acknowledged by the link layer, the echoed offset catches a misplaced chunk,
and the file cannot change while disarmed because the Logger only writes
armed. A `fileSize` that changes between chunks aborts the download rather
than stitching two files together.

The chunk is `logChunkLimit(MTU − 3)`, read per download — the MTU is not
stable across connections. `LOG_LIST` pages by **cursor** (the last name
received), so a delete between pages cannot skip or repeat a file.

Deletes go through `ConfigEditor`, so the PIN prompt and the refusal mapping
are the ones every save uses, and `ErrNotFound` on a delete is success — it
is what a retried delete looks like when the first reply was lost.

Every log opcode is refused while armed. Firmware without them answers
`ErrBadOp`, and the screen says to update the firmware. Delete and delete-all
also refuse **locally** when armed, before any request leaves the phone, so an
armed aircraft never produces a PIN prompt for something the firmware would
refuse anyway — the same `ErrState` rule every other write follows.

`LogBrowser` stamps every refresh with a generation counter, and only the
latest one may write the list. Listings are cursor-paged round trips that can
overlap — the screen refreshes on disarm and again after a delete — and without
it the older, slower one lands last and shows a file that is already gone.

### The Dart enum order does not match the firmware's

`MotorTempSource` is declared `{can, ntc, none}` here; the firmware's
`MotorTempOrigin` is `{None = 0, Can = 1, Ntc = 2}`. The codec maps it with an
explicit `switch` and must never index one by the other's integer.
`DisarmReason` *is* positional, with a trailing `unknown` this repo adds so a
reason from newer firmware degrades instead of throwing.

### Two hand-copied facts about the boards

`panel_layout_policy.dart` copies fly-controller's `TelemetryAvailability.cpp`:
current needs a current sensor and ESC data (the Tmotor and Hobbywing boards),
**or** a BMS; power exists exactly when current does; RPM exists with the sensor
and ESC data, so on Tmotor and Hobbywing (`BoardConfig.cpp`, `hasCurrentSensor`).
It also copies where the ESC temperature comes from — CAN on Tmotor and
Hobbywing, the NTC on `ADS1115_ESC_TEMP_CHANNEL` on XAG — because the
telemetry does not say. A firmware change to either is a change here.

## The app checks GitHub for a newer build

Once per launch, `UpdateChecker` compares the installed build number with the
latest release of this repository. It shows a line at the bottom of the
connection screen and a fixed **VERSÃO DO APP** card on the settings index —
never anything on the flight screen.

**The comparison key is the build number.** `2026-10-03.1` cannot be an iOS
version name, but `2026100301` is a valid `CFBundleVersion` and is already
Android's `versionCode`. `lib/state/app_update_policy.dart` is pure and
table-tested; it flattens the tag with the workflow's own rule, so a tag CI
would refuse is a tag this never reads. `N` must be canonical and is parsed
with `int.tryParse`, because the tag comes from the network and an absurdly
long one must be an unreadable tag rather than a crash. Only a **strictly**
newer release is a notice — a developer build ahead of the latest tag stays
silent.

**The app opens only URLs it built**, from a validated tag. The API's
`html_url` is never read, so nothing the network says chooses where the
browser goes. Android opens the release page and the system installer does
the rest. **iOS gets text, not a link**: a release carries only an APK.

**The cache cannot invent a notice.** The last tag seen is kept in
`shared_preferences` so a launch with no signal still shows it, but the
comparison is always against the *installed* build — updating clears the
notice offline too. Its one failure mode is a deleted release.

**Every failure is silence.** No network, a 403 from the 60-an-hour
unauthenticated limit, a 404, a body that is not JSON, a tag out of pattern,
a host that answers nothing — all of them are `UpdateUnknown`. No dialog,
no retry, nothing that can delay Conectar. `check()` clears `checking` in a
`finally`, so even an `Error` cannot leave the settings card on "Verificando…".

`lib/net/release_feed.dart` is the **only code that talks to the internet**,
the way `ble/` is the only code that talks to the radio. Its test runs a
loopback `HttpServer` and must not initialise the test binding, which would
replace `HttpClient` with one that answers 400 to everything.

The build number and the browser come from the host channel `MainActivity.kt`
already served — `buildNumber` on both platforms (iOS answers it from
`AppDelegate.swift`), `openUrl` on Android only. `package_info_plus` and
`url_launcher` would be two dependencies for one integer and one Intent.
`lib/ble/app_host.dart` swallows *channel* failures — a host that refuses the
call or lacks the method — because no number means no notice. A reply of the
wrong type is a bug in the native half and is left to surface.

A notice on the version card is **never dimmed** and may take two lines: on
iOS the tail, "reinstale pelo Mac", is the part the pilot can act on, and
cutting it off leaves a notice with nothing to do.

## Project Structure

```
lib/
├── protocol/   xctod_frame.dart · xctod_parser.dart · line_assembler.dart
│               pin_change.dart · log_protocol.dart
├── state/      link_health.dart · telemetry_repository.dart
│               ble_permission_policy.dart
│               gauge_levels.dart · panel_layout_policy.dart · flight_alerts.dart
│               log_browser.dart · log_download.dart
│               app_update_policy.dart · update_checker.dart
│               github_release.dart · firmware_update_policy.dart
│               firmware_update_checker.dart
├── audio/      tone_player.dart
├── net/        release_feed.dart
├── ble/        fly_controller_link.dart · android_host.dart · app_host.dart
└── ui/         app.dart · connection_screen.dart · flight_screen.dart
                reading_text.dart · widgets/dial.dart · widgets/bar_gauge.dart
                flight/alert_card.dart · alert_text.dart · details_view.dart
                flight/flight_drawer.dart · number_format.dart
                flight/orientation_lock.dart · panel_cards.dart
                flight/panel_prefs.dart
                settings/logs_screen.dart · settings/share_csv.dart
                settings/firmware_screen.dart
```

The layering is the point, and it is worth preserving:

- **`protocol/`**, **`state/link_health.dart`**,
  **`state/ble_permission_policy.dart`**, **`state/app_update_policy.dart`**,
  **`state/firmware_update_policy.dart`**, **`state/github_release.dart`**,
  **`state/gauge_levels.dart`**, **`state/panel_layout_policy.dart`** and
  **`state/flight_alerts.dart`**
  import nothing from
  `package:flutter`. They are the Dart analogue of the firmware's host-testable
  headers (`ThrottleSignalLogic.h`, `PowerAlertLogic.h`): pure decision logic,
  fully tested in milliseconds with no device attached. Do not break this.
- **`ble/`** is the only file that touches a radio, **`audio/`** the only
  one that makes a sound, and **`net/`** the only one that reaches the
  internet. Everything above them is testable precisely because
  that is true — `BuzzerMirror` takes an abstract `TonePlayer`, so every rule
  about layers and transitions is table-tested with no sound card.
- **`state/telemetry_repository.dart`** is glue with no rules of its own.
- **`ui/`** reads state and never touches BLE.

## Key Patterns

### An empty field is not zero

The firmware emits an empty CSV field when **its own** validity check failed —
no sensor, stale CAN frame, unplugged NTC. It parses to `null`, and the UI
**hides** that element rather than printing `N/A` or `0`. A `0 °C` on the motor
dial reads as a cold motor, not a missing sensor. This is the single most
important rule in the codebase.

A *non-empty* field that fails to parse is a different thing: it rejects the
whole frame. Conflating the two would turn a corrupt line into a screenful of
plausible nulls.

### Stale data is worse than no data

`LinkHealth` withholds the frame entirely once it is older than 3 seconds
(three missed notifications at 1 Hz) — it is not returned with a flag the UI
might forget to honour. A frozen number the pilot reads as current is the
failure being designed against, the same reasoning as the firmware's
`ThrottleSignalLogic`.

Rejected lines are counted and do **not** refresh the clock: a stream of
garbage must age out exactly like silence.

### The connection screen is a door, not a fallback

The pilot taps **Conectar**; the radio does not start itself. Once the first
frame has arrived the app never shows that screen again — a dropped link is
the flight screen's stale state, because swapping the instrument panel for a
logo mid-flight is the worst possible moment to change what is on screen.

That rule is enforced by an *absence*: `TelemetryRepository._onStatus` resets
`LinkHealth` only on `idle`, never on `disconnected`. With the last frame
surviving a drop, `isStale` stays true and `FlyApp`'s `frame == null &&
!isStale` stops being satisfied on its own. There is no "has flown" flag, and
there must not be one.

Putting `_health.reset()` back on the `disconnected` branch looks like fixing
a leak and is the bug. `test/state/telemetry_repository_test.dart` exists to
catch that.

The button becomes **Cancelar** while trying, because `connect()` retries
forever with a backoff and there is no failure state to fall into. Giving up
automatically was rejected: the pilot may be walking to a controller that is
still powered off, which is exactly what the 8 s backoff cap was written for.
(The web build is the exception: see Web.)

The way back is the **status chip**, and only through a confirmation. Tapping
it opens a dialog: **Desconectar** calls `stop()`, which resets `LinkHealth`
and so returns here; **Reconectar**, offered only while stale, calls
`reconnectNow()` without leaving the panel. If the last frame said armed, the
dialog says so. The chip reads **RECONECTANDO** while the link is between
attempts and **SEM SINAL** otherwise. Leaving the panel is still never
automatic — it is the pilot's decision, and a stray tap cannot make it.

### A silent link is a lost link

`FlyControllerLink` treats **6 s without any notification** (telemetry or
`RSP`) as a drop: it emits `disconnected`, tears down and enters the retry
loop, exactly as for a drop the OS reported. The controller notifies at 1 Hz,
so that is six missed frames, and it sits above `LinkHealth`'s 3 s staleness
so the panel goes SEM SINAL first.

This is what makes the web build reconnect at all — its plugin never reports
a drop it did not cause (see Web) — but it is on for every platform, because
a link that is up and mute is useless everywhere. One known cost: the
firmware's `BMS_DETECT` blocks its loop for up to 10 s, which would trip the
watchdog; the app does not send that opcode (see above).

### MTU

The MTU is requested **as an argument to `connect()`**, not separately.
`flutter_blue_plus` negotiates it during connection and skips the exchange on
iOS, where CoreBluetooth owns the value and settles on 185 by itself, so there
is no platform branch to write. Calling `requestMtu` afterwards is not just
redundant — the plugin's own default is 512, so a later call at 247 *lowers*
what was already granted. Measured, in that order, on a Galaxy A12.

Android's default ATT MTU is 23, which caps a notification at 20 bytes and
would truncate every ~90-byte sentence. **Verified on Android 12: 247 granted,
`status=0`, panel live, zero rejected frames.**

Frames with fewer than 16 fields are counted and the total is shown on the
connection screen. Non-zero there with no telemetry is the signature of an MTU
that never grew — which is why it is surfaced rather than silenced.

### A scan that finds nothing has to end itself

`FlutterBluePlus.scanResults` is process-wide and **never closes**: `stopScan`
cancels the plugin's internal subscriptions and emits nothing, and the scan
timeout is only `Timer(timeout, stopScan)`. So a loop that awaits results
alone hangs forever the moment a window expires — no retry, no error, the
pilot left on "Procurando o controlador…" until the app is force-stopped.
That shipped, and it is what made the app look broken on Android while the
iPhone connected: not a platform difference, a state the iPhone happened not
to step in.

`_scanForController` therefore watches `isScanning` going false as the end of
an unsuccessful attempt, subscribed *after* `startScan` because it re-emits
its current value. It also uses `onScanResults` rather than `scanResults`,
because the latter replays the previous scan's last value to a new listener —
enough to "find" a controller that has since been switched off.

Names are matched against `platformName` **or** `advName`. The first is the
name the OS has cached (`BluetoothDevice.getName()` on Android, empty for a
device never bonded with); the second is the one in the advertisement.

### Nothing enters or leaves the card stack

Status, battery, flight times, alerts and temperatures, throttle, the bottom
row, drawer bar — fixed order, fixed presence. Every alert is the **alert
card**, in a slot it always occupies: the component on one line, the problem on
the next, coloured like the gauges. No banner, ever. The bottom row's cards are
chosen by the board and the BMS (`panel_layout_policy.dart`), which cannot
change in flight; a reading lost in use keeps its card and shows its reason.

### The drawer is in the tree, not a route

`showModalBottomSheet` pushes a route that builds once from the frame captured
at push time and never sees another, so its readings silently freeze at 1 Hz.
The drawer is a `Stack` child of `FlightScreen`, rebuilt by the same
`setState`. There is a regression test for this.

The details screen follows the same rule. It is pulled down from the status
row — never the screen edge, where iOS and Android keep their own shades — and
opens only past 40 % of the height. Its strip on top keeps the live dot and
honours `reconnecting`, like the status row it continues; the handle bar on the
row takes no taps (`IgnorePointer`), so it cannot steal the chip's, and a
cancelled drag settles exactly like a release.

### Sizes are proportional, never point constants

Dials and readouts size against their box, the way the web panel uses `clamp()`.
A fixed 38 pt number looks right on the phone it was written on and wraps into
two lines on a narrower one — that is how the panel first overflowed. Every
string that must not wrap carries `maxLines: 1`. The dial's number sits in a
`FittedBox(scaleDown)`, so a long reading shrinks instead of wrapping.

`test/ui/flight_screen_test.dart` pumps the screen at four device sizes; a
widget test fails on `RenderFlex overflowed`, so the pump *is* the assertion.

### Colours are spelled out

`ColorScheme.fromSeed` tints every surface toward the seed hue, which turned
the background green. The palette in `ui/app.dart` is explicit and neutral, so
the only colour on screen is the data: green for a gauge in its normal zone,
blue for throttle, amber for caution (thermal reduction, battery ≤ 10 %), red
for danger (thermal cut, battery ≤ 5 %, armed, faults).

Amber was added for caution rather than a second opacity of red: the thermal
ramp, a battery at 10 % or less, and power being reduced. Caution and
danger are different states and the instrument convention for them predates
this app by a long way; two alphas of one hue made the reader work out which
was which. It is `#D29922`, from the same Primer palette as the green and the
red, so it is not a colour picked in isolation.

### The logo is derived, not drawn

`assets/logo/aerovolt.svg` and `aerovolt_mark.svg` are **generated** by
`tool/generate_logo_assets.py` from `aerovolt_traced.svg`. Edit the script,
never the output.

The trace is a full-canvas black plate with the logo knocked out of it, so it
paints a black rectangle wherever it is placed. The script wraps its paths in
a `<mask>` and paints a `<rect>` through it, which inverts the polarity while
keeping the nonzero winding and the antialiasing intact. Deleting the plate
and switching to `fill-rule="evenodd"` looks equivalent and silently drops
shapes — it was tried.

The mark is painted in the brand gradient (`#019CE0` → `#8BD448`, the same
as the aerovolt site in the medeirostec repo, which derives its SVGs from
this trace too). The wordmark is `currentColor`, which `AerovoltLogo` sets
from `colorScheme.onSurface` through an `SvgTheme` — **not** a `ColorFilter`,
which would flatten the gradient to one colour. The `viewBox` is normalised
to the ink, so a width means the width you see.

The icons follow from the mark: `tool/generate_icon_masters.py`, then
`dart run flutter_launcher_icons`. The web icons in `web/` are the iOS master
resized (32, 192, 512); nothing scripts that step.

The icon masters in `tool/icons/` come from `tool/generate_icon_masters.py`,
which rasterises the mark with headless Chrome — there is no `cairosvg` or
`rsvg-convert` on this machine.

## Testing

```bash
flutter test                                  # everything
flutter test test/protocol/                   # the parser — where correctness lives
```

The parser suite is the real safety net: a corpus of real sentences plus
truncated lines, wrong field counts, an empty field in every position, every
disarm code, both motor-temp sources. It needs no hardware and runs instantly.

`test/state/ble_permission_policy_test.dart` is the Android counterpart: the
API ≤ 30 permission branch cannot be reached on a modern test phone, so the
table is the only thing that exercises it. `test/ble/android_host_test.dart`
mocks the platform channel, so even the seam is covered without a device.

What tests cannot cover, and must be checked on a device: MTU negotiation on
Android, coexistence with XCTrack connected at the same time, and the
permission dialogs actually appearing. All are open — see
[docs/ROADMAP.md](docs/ROADMAP.md).

## Conventions

- **Language:** code, comments, documentation and commit messages in
  **English**. User-facing strings in the UI are in **Brazilian Portuguese** —
  the same split as fly-controller.
- Commit messages carry the *why*, not a restatement of the diff.
- `docs/superpowers/` (specs and plans) is gitignored working material. Durable
  reasoning belongs in this file, in `docs/ROADMAP.md`, or in a commit message.

## Android

`minSdk` is **24**, and it is a floor rather than a preference. Flutter 3.47
(`gradle_utils.dart`), `permission_handler_android` and
`shared_preferences_android` each declare 24, so 23 fails the manifest merger
and `flutter install` refuses the device outright. The cost is Android 6
hardware — a Galaxy S5 tops out at API 23, one level short, and there is no
cheap way around it.

`INTERNET` is in the **main** manifest for the update notice, and for nothing
else. It is the only traffic the release APK sends anywhere but the
controller; debug and profile had it before, for the tooling.

`compileSdk` is **37 with `compileSdkMinor = 0`**, pinned for every module in
`android/build.gradle.kts`. `permission_handler_android` needs API 37
(`VERSION_CODES.CINNAMON_BUN`, `ACCESS_LOCAL_NETWORK`), but Google publishes
that platform only as `platforms;android-37.0`, and a bare `compileSdk = 37`
makes AGP look for the hash `android-37` and fail on a healthy SDK. The block
must sit **above** `evaluationDependsOn(":app")`, which forces subproject
evaluation — an `afterEvaluate` registered after it throws.

### A BLE scan below API 31 is a location capability

`ACCESS_FINE_LOCATION` is declared with `maxSdkVersion="30"` and requested at
runtime only there, because `neverForLocation` on `BLUETOOTH_SCAN` replaces it
from 31. **Both halves fail silently if you get them wrong**, in opposite
directions:

- Ask for too little on API ≤ 30 and `permission_handler` reports
  `bluetoothScan` as *granted* — below 31 it maps to no runtime permission at
  all and only checks the manifest — so no dialog appears and `startScan`
  returns an empty list forever.
- Ask for location on API 31+, where the capped permission has been stripped
  by the OS, and an empty name list comes back as `DENIED`, so the app claims
  a refusal that never happened.

That is why `lib/state/ble_permission_policy.dart` is pure and table-tested at
24/26/28/29/30/31/33/36: the API ≤ 30 branch is the one the available test
device does not run, so the table is the only thing keeping it correct. The
runtime API level comes from a two-method channel in `MainActivity.kt` —
`device_info_plus` would be a fifth dependency, on every platform, to read one
integer.

`bluetoothOff` and `locationOff` are link statuses for the same reason: each
needs something different from the pilot, and all three otherwise look
identical from outside — a scan that finds nothing.

### Back does not leave the flight screen

It closes the details screen, then the drawer; both are `Stack` children
rather than routes and therefore have no route for back to pop; unguarded, back
popped the app. `canPop` stays false with the details screen and the drawer
closed too — leaving mid-flight is home or the app switcher, deliberately.

### Signing

Release builds are signed from a gitignored `android/key.properties` pointing
at a keystore outside the repo, falling back to debug keys when it is absent
so a fresh clone still builds. **The key is what lets an APK install over the
copy a pilot already has**; a different key means uninstall first, and the
stored pack/per-cell preference goes with it. Losing it means every user
reinstalls. Generated in Play upload-key form in case that is ever needed.

## iOS

Signed with a **free personal Apple ID** (team `KP44BA9VNZ`, bundle
`br.com.medeirostec.aerovolt`), so:

- **Builds expire after 7 days** and must be reinstalled.
- The device needs **Developer Mode** (Settings → Privacy & Security). The menu
  only appears after Xcode has tried to use the device once; before that,
  `devicectl list devices` reports `connected (no DDI)`.
- First launch needs the certificate trusted in Settings → General → VPN &
  Device Management.
- `NSBluetoothAlwaysUsageDescription` in `ios/Runner/Info.plist` is mandatory —
  without it iOS refuses to scan, silently.

Wireless installs work, but pairing requires one USB connection first
(Xcode → Window → Devices and Simulators → Connect via network).

## Web

The same app, built for Web Bluetooth and served from GitHub Pages:

**https://rodrigomedeirosbrazil.github.io/fly-app/** (keep the final slash —
without it the offline cache does not apply).

It exists for **iPhone pilots without a signed build**. Safari has no Web
Bluetooth; [Bluefy](https://bluefy.app/) (free, App Store) is a browser that
adds it, and the page is opened there. Chrome on Android and on the desktop
supports it natively. Safari and Firefox do not, anywhere.

**A release tag deploys it**, in the same workflow as the APK. The `pages`
job in `release.yml` waits for the APK job, runs `tool/build_web.sh` and hands
`build/web` to `actions/deploy-pages` — Pages is set to "GitHub Actions", so
there is no build-output branch and nothing to push by hand. A tag that fails
the version check or the tests publishes neither, and the site and the APK
never come from different commits. A merge to `main` changes nothing a pilot
sees until the next tag.

The deploy runs in the `github-pages` environment, whose deployment policy
must admit **tags** matching the release pattern, not just branches; without
that rule the job is refused before it starts.

The build:

- serves CanvasKit from the page's own origin (`--no-web-resources-cdn`);
- generates **`sw.js`**, a cache-first service worker that precaches the app
  (~17 MB) under a name derived from the content, registered from
  `web/index.html`. Flutter's own worker is deprecated, unregisters itself, and
  its loader only ever *updates* a registered worker — so `web/flutter_bootstrap.js`
  passes it no `serviceWorkerSettings`, or it would take the same scope.
  Offline works in Chrome after one visit; Bluefy (WKWebView) may not run
  service workers at all.

What is different on the web, and why:

- **The scan is the browser's chooser.** `startScan` blocks on
  `requestDevice` until the pilot picks; it only opens from a tap. The control
  service is not advertised, so it is passed as `webOptionalServices` or it is
  unreachable. Whatever the pilot picks is the controller — Web Bluetooth
  carries no advertised name to match. A chooser closed empty stops the
  attempt (back to idle) instead of retrying: a retry cannot reopen it.
- **The chosen device is kept** across drops, so the retry loop reconnects to
  it without the chooser. `disconnect()` and `reconnectNow()` forget it, which
  is how the pilot picks another controller.
- **The plugin never reports a drop it did not cause** — it ignores
  `gattserverdisconnected`. The silence watchdog above is what notices.
- **There is no MTU.** `mtuNow` stays at 23, which would cap the DFU at
  20-byte packets. `maxDfuWriteBytes` is 509 (the 512-byte attribute limit)
  instead; the DFU then sends the controller's `chunkSize`, its MTU minus 3,
  and `LOG_READ` replies are trimmed to the MTU by the firmware.
- **No GitHub downloads.** `GitHubReleaseFeed` is `dart:io`; the web build gets
  a stub that finds no release. Release assets are served without CORS
  anyway. The Firmware screen tells the pilot to fetch the `.bin` themselves
  and use the file picker, and the app-update notice has nothing to say — the
  page is always the newest app.
- **A downloaded log waits for a tap.** The share sheet and a scripted
  download both need a recent user gesture, and the BLE transfer outlasts it,
  so share_plus's path did nothing. The web build shows a dialog —
  Compartilhar (where the browser can share files), Salvar arquivo (a blob
  URL) and Abrir (the CSV as text in a new tab, the way out of a browser that
  does neither) — each acting inside its own button's tap
  (`lib/ui/settings/csv_delivery_web.dart`).

## Licensing

`flutter_blue_plus` 2.3.12 requires a `license` argument on `connect()`. It is
set to `License.nonprofit`, which covers personal, nonprofit and educational
use. **Commercial use requires `License.commercial`, a paid licence.**
If this app is ever sold, bundled with a controller sold for profit, or shipped
by a company, that has to be dealt with first.

The licence (FlutterBluePlus License v1.5, in the package's `LICENSE`) turns on
**for-profit use and nothing else** — it says nothing about distribution or how
many people receive the app, so handing free APKs to other pilots stays inside
the free tier. Section 3 covers "commercial use by individuals" too, at
US$ 999 one-time for the Inventor tier on the payment portal; note that tier is
absent from the licence text, which lists only Starter (US$ 2,999) upward.
Section 1.4 also permits a **build-time** telemetry ping carrying the package
name, app name and version — nothing from end users, and it does not reach the
shipped app.

## What is deliberately absent

Not oversights — this data does not exist on the `$XCTOD` stream, and is
available only when the binary service is present:

- **Flight clock** (`sessionSec`) — **done**, the TEMPO DE VOO card
- **Which limiter is acting** (`limitCauses`) — **done**, named by the alert card
- **The thermal stripes** on the dials — **done**, from `CFG_GET`
- **Buzzer mirroring** — **done**, subsystem 5
- **Flight-log download** — **done** (2026-10-02): list, export to the share sheet, delete one or all.

Nothing on that list is absent any more, and **firmware update over BLE is
done and verified on the aircraft** (2026-09-12).

`SESSION_RESET` (`0x20`) and `PIN_CHANGE` (`0x28`) are sent from the System
screen. `PIN_CHANGE` is the one write that is **not idempotent**, so it is
sent once and a timeout is reported as "the PIN may have changed" rather than
as a failure. The two Tmotor direction opcodes (`0x29`/`0x2A`) are not sent,
deliberately — the owner dropped them from the portal replacement.

One duplication is now removable and has not been removed. The firmware
appends `stateFreqHz` to the telemetry struct at offset 56 (58 bytes total),
which is the number `gestureFrequencyFor` recomputes from `armCharge` and
`powerScale` using a copy of the firmware's own line. It is the sixth
hand-copied contract here and **the only one that is arithmetic rather than
layout** — so it is the one that drifts without a byte moving. Reading the
field deletes it.
