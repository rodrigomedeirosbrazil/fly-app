import 'dart:typed_data';

/// The cell count of a protocol v1 controller, which has no setting for it.
/// From v2 the count is `PowerConfig.seriesCells`.
const int kV1SeriesCells = 14;

/// The four configuration groups. `CFG_GET` and `CFG_SET` work on whole
/// groups because values like a reduction start and its maximum are only
/// meaningful validated as a pair.
enum ConfigGroup {
  power(0),
  thermal(1),
  bms(2),
  system(3);

  const ConfigGroup(this.id);

  /// The byte sent as the `CFG_GET` payload.
  final int id;
}

/// The `Thermal` group: four thresholds and the motor temperature source.
///
/// Little-endian, `#pragma pack(1)`, matching `ConfigThermal` in the
/// firmware's `src/BleControl/ControlProtocol.h`. Read **by offset**, with the
/// same hazard as every other hand-duplicated header here.
class ThermalConfig {
  const ThermalConfig({
    required this.motorReductionStartC,
    required this.motorMaxC,
    required this.escReductionStartC,
    required this.escMaxC,
    required this.motorTempSource,
  });

  /// Size of the group this app knows.
  static const int kLength = 17;

  /// Where power reduction begins, °C. The firmware stores millicelsius.
  final double motorReductionStartC;

  /// Where power is fully cut, °C.
  final double motorMaxC;

  final double escReductionStartC;
  final double escMaxC;

  /// 0 = CAN, 1 = NTC. Only meaningful when the capability bit is set;
  /// decoded here and not yet used.
  final int motorTempSource;

  /// Returns null when the payload is not at least the known size.
  ///
  /// Longer decodes its first [kLength] bytes, so future firmware appending a
  /// field still works. Shorter is discarded: at protocol version 1 no older
  /// group exists, so a short one is corruption, and thresholds decoded from
  /// a truncated group would paint a red band at an invented temperature.
  static ThermalConfig? decode(List<int> bytes) {
    if (bytes.length < kLength) return null;

    final d = ByteData.sublistView(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    );

    return ThermalConfig(
      motorReductionStartC: d.getInt32(0, Endian.little) / 1000.0,
      motorMaxC: d.getInt32(4, Endian.little) / 1000.0,
      escReductionStartC: d.getInt32(8, Endian.little) / 1000.0,
      escMaxC: d.getInt32(12, Endian.little) / 1000.0,
      motorTempSource: d.getUint8(16),
    );
  }

  /// The band's lower edge, or null when these two numbers do not form one.
  ///
  /// An unconfigured NVS returns zeros, and a band from 0 to 0 — or worse
  /// from 0 to the end of the scale — would paint the whole dial red.
  /// Numbers that do not describe a range do not become one.
  double? get motorBandStartC => _bandStart(motorReductionStartC, motorMaxC);
  double? get motorBandEndC => _bandEnd(motorReductionStartC, motorMaxC);
  double? get escBandStartC => _bandStart(escReductionStartC, escMaxC);
  double? get escBandEndC => _bandEnd(escReductionStartC, escMaxC);

  static bool _isBand(double start, double end) => start > 0 && start < end;

  static double? _bandStart(double start, double end) =>
      _isBand(start, end) ? start : null;

  static double? _bandEnd(double start, double end) =>
      _isBand(start, end) ? end : null;

  Uint8List encode() {
    final d = ByteData(kLength);
    d.setInt32(0, (motorReductionStartC * 1000).round(), Endian.little);
    d.setInt32(4, (motorMaxC * 1000).round(), Endian.little);
    d.setInt32(8, (escReductionStartC * 1000).round(), Endian.little);
    d.setInt32(12, (escMaxC * 1000).round(), Endian.little);
    d.setUint8(16, motorTempSource);
    return d.buffer.asUint8List();
  }
}

/// The `Power` group: pack size, its voltage window, whether power control is
/// on, and the voltage divider ratio.
///
/// Little-endian, `#pragma pack(1)`, matching `ConfigPower` in the firmware's
/// `src/BleControl/ControlProtocol.h`. Version 1 is 9 bytes with voltages in
/// mV; version 2 is 12 bytes with voltages in 10 mV, the reference current and
/// the cell count. Everything above the codec sees mV and [seriesCells].
class PowerConfig {
  const PowerConfig({
    required this.capacityMah,
    required this.minVoltageMv,
    required this.maxVoltageMv,
    required this.powerControlEnabled,
    required this.voltageDividerRatio,
    this.protocolVersion = 1,
    this.seriesCells = kV1SeriesCells,
    this.referenceCurrentA = 0,
  });

  static const int kLengthV1 = 9;
  static const int kLengthV2 = 12;

  /// The v1 size, kept for callers that predate v2.
  static const int kLength = kLengthV1;

  final int capacityMah;
  final int minVoltageMv;
  final int maxVoltageMv;
  final bool powerControlEnabled;

  /// Sent as hundredths: the firmware stores a float that cannot be memcpy'd.
  final double voltageDividerRatio;

  /// The version this was decoded with, and so the one [encode] writes.
  final int protocolVersion;

  /// Always 14 on v1.
  final int seriesCells;

  /// Learned by the firmware; v2 only. Sent back unchanged on every save.
  final int referenceCurrentA;

  /// Returns null below the length of [version]. Longer decodes its known
  /// prefix, so future firmware appending a field still works; shorter is
  /// corruption, same reasoning as every other group here.
  static PowerConfig? decode(List<int> bytes, {required int version}) {
    final v2 = version == 2;
    if (bytes.length < (v2 ? kLengthV2 : kLengthV1)) return null;

    final d = ByteData.sublistView(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    );
    final unit = v2 ? 10 : 1;

    return PowerConfig(
      capacityMah: d.getUint16(0, Endian.little),
      minVoltageMv: d.getUint16(2, Endian.little) * unit,
      maxVoltageMv: d.getUint16(4, Endian.little) * unit,
      // Any non-zero is true. The firmware writes 1, but a C bool field read
      // as a byte is not contractually 0-or-1.
      powerControlEnabled: d.getUint8(6) != 0,
      voltageDividerRatio: d.getUint16(7, Endian.little) / 100.0,
      protocolVersion: version,
      referenceCurrentA: v2 ? d.getUint16(9, Endian.little) : 0,
      seriesCells: v2 ? d.getUint8(11) : kV1SeriesCells,
    );
  }

  Uint8List encode() {
    final v2 = protocolVersion == 2;
    final d = ByteData(v2 ? kLengthV2 : kLengthV1);
    final unit = v2 ? 10 : 1;
    d.setUint16(0, capacityMah, Endian.little);
    d.setUint16(2, (minVoltageMv / unit).round(), Endian.little);
    d.setUint16(4, (maxVoltageMv / unit).round(), Endian.little);
    d.setUint8(6, powerControlEnabled ? 1 : 0);
    d.setUint16(7, (voltageDividerRatio * 100).round(), Endian.little);
    if (v2) {
      d.setUint16(9, referenceCurrentA, Endian.little);
      d.setUint8(11, seriesCells);
    }
    return d.buffer.asUint8List();
  }
}

/// The firmware's three BMS alert thresholds, the tail of the 13-byte `Bms`
/// group. Ranges live in `settings_validation.dart`.
class BmsAlertThresholds {
  const BmsAlertThresholds({
    required this.lowCellDeltaGateMv,
    required this.maxDeltaMv,
    required this.tempLimitC,
  });

  /// Minimum cell-to-cell difference before a low cell is worth reporting.
  final int lowCellDeltaGateMv;

  /// Largest tolerated difference between the highest and lowest cell.
  final int maxDeltaMv;

  /// BMS temperature limit, in degrees Celsius.
  final int tempLimitC;

  @override
  bool operator ==(Object other) =>
      other is BmsAlertThresholds &&
      other.lowCellDeltaGateMv == lowCellDeltaGateMv &&
      other.maxDeltaMv == maxDeltaMv &&
      other.tempLimitC == tempLimitC;

  @override
  int get hashCode => Object.hash(lowCellDeltaGateMv, maxDeltaMv, tempLimitC);

  @override
  String toString() =>
      'BmsAlertThresholds($lowCellDeltaGateMv mV, $maxDeltaMv mV, $tempLimitC C)';
}

/// `ConfigBms`, 7 or 13 bytes: `[type u8][mac 6]` and, on firmware with BMS
/// alerts, `[gate u16][maxDelta u16][temp i16]`, little-endian.
///
/// Same rules as the other groups: shorter than 7 is corruption and decodes to
/// null, longer decodes its known prefix so firmware that appends a field
/// still works.
///
/// **`encode` mirrors what was read.** An older firmware's 7-byte reply has
/// `alerts == null` and is written back as 7 bytes; sending 13 with defaults
/// would overwrite the pilot's stored thresholds with numbers nobody chose
/// (the firmware keeps them on a 7-byte write, `copyKnownPrefix`).
class BmsConfig {
  const BmsConfig({required this.bmsType, required this.bmsMac, this.alerts});

  /// 0 none, 1 JBD, 2 Daly, 3 JK, 4 ANT. Mirrors the firmware's own numbering; there
  /// is no Dart enum here because the value is written straight back and a
  /// type this app does not know must survive the round trip.
  final int bmsType;

  /// Six raw bytes. All zero means unset — see `mac_address.dart`.
  final List<int> bmsMac;

  /// Null when the controller sent only the 7-byte layout.
  final BmsAlertThresholds? alerts;

  /// The minimum, and the whole layout before BMS alerts.
  static const int kLength = 7;

  /// The layout with the alert thresholds.
  static const int kAlertsLength = 13;

  static BmsConfig? decode(List<int> bytes) {
    if (bytes.length < kLength) return null;
    BmsAlertThresholds? alerts;
    if (bytes.length >= kAlertsLength) {
      final d = ByteData.sublistView(Uint8List.fromList(bytes));
      alerts = BmsAlertThresholds(
        lowCellDeltaGateMv: d.getUint16(7, Endian.little),
        maxDeltaMv: d.getUint16(9, Endian.little),
        tempLimitC: d.getInt16(11, Endian.little),
      );
    }
    return BmsConfig(
      bmsType: bytes[0],
      bmsMac: List<int>.unmodifiable(bytes.sublist(1, 7)),
      alerts: alerts,
    );
  }

  Uint8List encode() {
    final a = alerts;
    final out = Uint8List(a == null ? kLength : kAlertsLength);
    out[0] = bmsType;
    out.setRange(1, 7, bmsMac);
    if (a != null) {
      final d = ByteData.sublistView(out);
      d.setUint16(7, a.lowCellDeltaGateMv, Endian.little);
      d.setUint16(9, a.maxDeltaMv, Endian.little);
      d.setInt16(11, a.tempLimitC, Endian.little);
    }
    return out;
  }
}

/// `ConfigSystem`, 8 bytes: `[volume u8][throttleSource u8][mac 6]`.
class SystemConfig {
  const SystemConfig({
    required this.buzzerVolume,
    required this.throttleSource,
    required this.remoteMac,
  });

  /// 0–100.
  final int buzzerVolume;

  /// 0 wired, 1 wireless (ESP-NOW).
  final int throttleSource;

  /// The paired remote throttle. All zero means none — and this field is the
  /// **only** readback the pairing flow has, because `REMOTE_PAIR` answers
  /// `Ok` the moment it sets a flag, long before a remote is heard.
  final List<int> remoteMac;

  static const int kLength = 8;

  static SystemConfig? decode(List<int> bytes) {
    if (bytes.length < kLength) return null;
    return SystemConfig(
      buzzerVolume: bytes[0],
      throttleSource: bytes[1],
      remoteMac: List<int>.unmodifiable(bytes.sublist(2, 8)),
    );
  }

  Uint8List encode() {
    final out = Uint8List(kLength);
    out[0] = buzzerVolume;
    out[1] = throttleSource;
    out.setRange(2, 8, remoteMac);
    return out;
  }
}
