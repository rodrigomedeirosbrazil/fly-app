import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fly_app/protocol/config_groups.dart';
import 'package:fly_app/protocol/mac_address.dart';

/// Builds a wire-shaped 17-byte ConfigThermal. Every setter is an offset
/// assertion: if the firmware moves a field, this helper changes and every
/// test leaning on it fails at once.
Uint8List thermalBytes({
  int motorReductionStartMc = 0,
  int motorMaxMc = 0,
  int escReductionStartMc = 0,
  int escMaxMc = 0,
  int motorTempSource = 0,
  int length = 17,
}) {
  final d = ByteData(17);
  d.setInt32(0, motorReductionStartMc, Endian.little);
  d.setInt32(4, motorMaxMc, Endian.little);
  d.setInt32(8, escReductionStartMc, Endian.little);
  d.setInt32(12, escMaxMc, Endian.little);
  d.setUint8(16, motorTempSource);
  return d.buffer.asUint8List().sublist(0, length);
}

void main() {
  test('a v1 controller has 14 cells', () {
    expect(kV1SeriesCells, 14);
  });

  test('the group id matches the firmware enum', () {
    expect(ConfigGroup.power.id, 0);
    expect(ConfigGroup.thermal.id, 1);
    expect(ConfigGroup.bms.id, 2);
    expect(ConfigGroup.system.id, 3);
  });

  test('every field lands where the header says it does', () {
    final c = ThermalConfig.decode(thermalBytes(
      motorReductionStartMc: 80000,
      motorMaxMc: 100000,
      escReductionStartMc: 70500,
      escMaxMc: 95250,
      motorTempSource: 1,
    ))!;

    expect(c.motorReductionStartC, closeTo(80.0, 1e-9));
    expect(c.motorMaxC, closeTo(100.0, 1e-9));
    expect(c.escReductionStartC, closeTo(70.5, 1e-9));
    expect(c.escMaxC, closeTo(95.25, 1e-9));
    expect(c.motorTempSource, 1);
  });

  test('thresholds are signed', () {
    final c = ThermalConfig.decode(thermalBytes(
      motorReductionStartMc: -5000,
      motorMaxMc: -1000,
    ))!;
    expect(c.motorReductionStartC, closeTo(-5.0, 1e-9));
    expect(c.motorMaxC, closeTo(-1.0, 1e-9));
  });

  test('a short payload is rejected whole', () {
    // At protocol version 1 no older group exists, so short is corruption.
    expect(ThermalConfig.decode(thermalBytes(length: 16)), isNull);
    expect(ThermalConfig.decode(const []), isNull);
  });

  test('a longer payload decodes its first 17 bytes', () {
    final padded = Uint8List(24)
      ..setRange(0, 17, thermalBytes(motorMaxMc: 100000));
    expect(ThermalConfig.decode(padded)!.motorMaxC, closeTo(100.0, 1e-9));
  });

  group('band sanity', () {
    ThermalConfig config(int startMc, int maxMc) => ThermalConfig.decode(
          thermalBytes(
            motorReductionStartMc: startMc,
            motorMaxMc: maxMc,
            escReductionStartMc: startMc,
            escMaxMc: maxMc,
          ),
        )!;

    test('a configured pair is a band', () {
      final c = config(80000, 100000);
      expect(c.motorBandStartC, closeTo(80.0, 1e-9));
      expect(c.motorBandEndC, closeTo(100.0, 1e-9));
      expect(c.escBandStartC, closeTo(80.0, 1e-9));
      expect(c.escBandEndC, closeTo(100.0, 1e-9));
    });

    test('an unconfigured NVS of zeros is not a band', () {
      // Zero to zero would otherwise paint the whole dial red.
      final c = config(0, 0);
      expect(c.motorBandStartC, isNull);
      expect(c.motorBandEndC, isNull);
    });

    test('a start at or past the end is not a band', () {
      expect(config(100000, 100000).motorBandStartC, isNull);
      expect(config(110000, 100000).motorBandStartC, isNull);
    });

    test('a negative start is not a band', () {
      expect(config(-1000, 100000).motorBandStartC, isNull);
    });

    test('motor and ESC are judged independently', () {
      final c = ThermalConfig.decode(thermalBytes(
        motorReductionStartMc: 80000,
        motorMaxMc: 100000,
        escReductionStartMc: 0,
        escMaxMc: 0,
      ))!;
      expect(c.motorBandStartC, closeTo(80.0, 1e-9));
      expect(c.escBandStartC, isNull,
          reason: 'one sensor unconfigured must not cost the other its band');
    });
  });

  group('PowerConfig', () {
    /// Wire-shaped 9-byte ConfigPower. Every setter is an offset assertion.
    Uint8List powerBytes({
      int capacityMah = 0,
      int minVoltageMv = 0,
      int maxVoltageMv = 0,
      int powerControlEnabled = 0,
      int dividerRatioX100 = 0,
      int length = 9,
    }) {
      final d = ByteData(9);
      d.setUint16(0, capacityMah, Endian.little);
      d.setUint16(2, minVoltageMv, Endian.little);
      d.setUint16(4, maxVoltageMv, Endian.little);
      d.setUint8(6, powerControlEnabled);
      d.setUint16(7, dividerRatioX100, Endian.little);
      return d.buffer.asUint8List().sublist(0, length);
    }

    test('every field lands where the header says it does', () {
      final c = PowerConfig.decode(powerBytes(
        capacityMah: 20000,
        minVoltageMv: 42000,
        maxVoltageMv: 58800,
        powerControlEnabled: 1,
        dividerRatioX100: 1105,
      ), version: 1)!;

      expect(c.capacityMah, 20000);
      expect(c.minVoltageMv, 42000);
      expect(c.maxVoltageMv, 58800);
      expect(c.powerControlEnabled, isTrue);
      expect(c.voltageDividerRatio, closeTo(11.05, 1e-9));
    });

    Uint8List v2Bytes({
      int cap = 0,
      int minCv = 0,
      int maxCv = 0,
      int ratioX100 = 0,
      int refA = 0,
      int cells = 0,
      int length = 12,
    }) {
      final d = ByteData(12);
      d.setUint16(0, cap, Endian.little);
      d.setUint16(2, minCv, Endian.little);
      d.setUint16(4, maxCv, Endian.little);
      d.setUint8(6, 1);
      d.setUint16(7, ratioX100, Endian.little);
      d.setUint16(9, refA, Endian.little);
      d.setUint8(11, cells);
      return d.buffer.asUint8List().sublist(0, length);
    }

    test('v2 decodes 10 mV, reference current and cells', () {
      final bytes = v2Bytes(
          cap: 20000, minCv: 7560, maxCv: 9960, ratioX100: 3700, refA: 52, cells: 24);
      final c = PowerConfig.decode(bytes, version: 2)!;
      expect(c.minVoltageMv, 75600);
      expect(c.maxVoltageMv, 99600);
      expect(c.referenceCurrentA, 52);
      expect(c.seriesCells, 24);
      expect(c.protocolVersion, 2);
      expect(c.encode(), bytes);
    });

    test('v2 shorter than 12 bytes is null', () {
      expect(PowerConfig.decode(v2Bytes(length: 11), version: 2), isNull);
      expect(PowerConfig.decode(powerBytes(), version: 2), isNull);
    });

    test('v2 rounds the pack voltage to the nearest 10 mV when encoding', () {
      const c = PowerConfig(
        capacityMah: 1,
        minVoltageMv: 42699,
        maxVoltageMv: 58805,
        powerControlEnabled: true,
        voltageDividerRatio: 1,
        protocolVersion: 2,
      );
      final d = ByteData.sublistView(c.encode());
      expect(d.getUint16(2, Endian.little), 4270);
      expect(d.getUint16(4, Endian.little), 5881);
    });

    test('v1 decodes as 14 cells and encodes the same 9 bytes', () {
      final bytes = powerBytes(
          capacityMah: 20000, minVoltageMv: 44100, maxVoltageMv: 58800, dividerRatioX100: 2313);
      final c = PowerConfig.decode(bytes, version: 1)!;
      expect(c.seriesCells, 14);
      expect(c.protocolVersion, 1);
      expect(c.encode(), bytes);
    });

    test('the enable flag is any non-zero, not just 1', () {
      expect(PowerConfig.decode(powerBytes(powerControlEnabled: 0), version: 1)!
          .powerControlEnabled, isFalse);
      expect(PowerConfig.decode(powerBytes(powerControlEnabled: 2), version: 1)!
          .powerControlEnabled, isTrue);
    });

    test('a short payload is rejected whole', () {
      expect(PowerConfig.decode(powerBytes(length: 8), version: 1), isNull);
      expect(PowerConfig.decode(const [], version: 1), isNull);
    });

    test('a longer payload decodes its first 9 bytes', () {
      final padded = Uint8List(16)..setRange(0, 9, powerBytes(capacityMah: 20000));
      expect(PowerConfig.decode(padded, version: 1)!.capacityMah, 20000);
    });
  });

  group('encoding', () {
    test('a power group round-trips through decode', () {
      const original = PowerConfig(
        capacityMah: 20000,
        minVoltageMv: 42000,
        maxVoltageMv: 58800,
        powerControlEnabled: true,
        voltageDividerRatio: 11.05,
      );
      final back = PowerConfig.decode(original.encode(), version: 1)!;

      expect(back.capacityMah, 20000);
      expect(back.minVoltageMv, 42000);
      expect(back.maxVoltageMv, 58800);
      expect(back.powerControlEnabled, isTrue);
      expect(back.voltageDividerRatio, closeTo(11.05, 1e-9));
    });

    test('a thermal group round-trips through decode', () {
      const original = ThermalConfig(
        motorReductionStartC: 80,
        motorMaxC: 100,
        escReductionStartC: 70.5,
        escMaxC: 95.25,
        motorTempSource: 1,
      );
      final back = ThermalConfig.decode(original.encode())!;

      expect(back.motorReductionStartC, closeTo(80, 1e-9));
      expect(back.motorMaxC, closeTo(100, 1e-9));
      expect(back.escReductionStartC, closeTo(70.5, 1e-9));
      expect(back.escMaxC, closeTo(95.25, 1e-9));
      expect(back.motorTempSource, 1);
    });

    test('encoded groups are exactly the length the firmware expects', () {
      expect(
        const PowerConfig(
          capacityMah: 1,
          minVoltageMv: 1,
          maxVoltageMv: 1,
          powerControlEnabled: false,
          voltageDividerRatio: 1,
        ).encode().length,
        PowerConfig.kLength,
      );
      expect(
        const ThermalConfig(
          motorReductionStartC: 1,
          motorMaxC: 2,
          escReductionStartC: 1,
          escMaxC: 2,
          motorTempSource: 0,
        ).encode().length,
        ThermalConfig.kLength,
      );
    });

    test('a negative temperature survives the round trip', () {
      const original = ThermalConfig(
        motorReductionStartC: -5.25,
        motorMaxC: 100,
        escReductionStartC: 70,
        escMaxC: 95,
        motorTempSource: 0,
      );
      expect(ThermalConfig.decode(original.encode())!.motorReductionStartC,
          closeTo(-5.25, 1e-9));
    });
  });

  group('BmsConfig', () {
    test('decodes the 7-byte layout offset by offset', () {
      final c = BmsConfig.decode(
          [3, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])!;
      expect(c.bmsType, 3);
      expect(c.bmsMac, [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]);
    });

    test('round trips', () {
      const c = BmsConfig(bmsType: 1, bmsMac: [1, 2, 3, 4, 5, 6]);
      expect(BmsConfig.decode(c.encode())!.bmsType, 1);
      expect(BmsConfig.decode(c.encode())!.bmsMac, [1, 2, 3, 4, 5, 6]);
    });

    test('a short payload is corruption, not an old struct', () {
      expect(BmsConfig.decode([3, 0xAA, 0xBB]), isNull);
      expect(BmsConfig.decode(const []), isNull);
    });

    test('a longer payload decodes its known prefix', () {
      final c = BmsConfig.decode([2, 1, 2, 3, 4, 5, 6, 99, 99])!;
      expect(c.bmsType, 2);
      expect(c.bmsMac, [1, 2, 3, 4, 5, 6]);
      expect(c.alerts, isNull);
    });

    test('decodes the 13-byte layout offset by offset', () {
      final c = BmsConfig.decode(
          [1, 1, 2, 3, 4, 5, 6, 0x64, 0x00, 0xC8, 0x00, 0x37, 0x00])!;
      expect(
          c.alerts,
          const BmsAlertThresholds(
              lowCellDeltaGateMv: 100, maxDeltaMv: 200, tempLimitC: 55));
    });

    test('a 7-to-12-byte payload has no thresholds', () {
      expect(BmsConfig.decode([1, 1, 2, 3, 4, 5, 6])!.alerts, isNull);
      expect(
          BmsConfig.decode([1, 1, 2, 3, 4, 5, 6, 0x64, 0, 0xC8, 0, 0x37])!
              .alerts,
          isNull);
    });

    test('without thresholds it encodes exactly 7 bytes', () {
      expect(
          const BmsConfig(bmsType: 1, bmsMac: [1, 2, 3, 4, 5, 6]).encode(),
          hasLength(7));
    });

    test('with thresholds it encodes 13 and round trips', () {
      const t = BmsAlertThresholds(
          lowCellDeltaGateMv: 500, maxDeltaMv: 1000, tempLimitC: 80);
      final bytes =
          const BmsConfig(bmsType: 3, bmsMac: [1, 2, 3, 4, 5, 6], alerts: t)
              .encode();
      expect(bytes, hasLength(13));
      expect(BmsConfig.decode(bytes)!.alerts, t);
    });

    test('a negative temperature limit survives the round trip', () {
      const t = BmsAlertThresholds(
          lowCellDeltaGateMv: 100, maxDeltaMv: 200, tempLimitC: -5);
      final c = BmsConfig.decode(
          const BmsConfig(bmsType: 0, bmsMac: [0, 0, 0, 0, 0, 0], alerts: t)
              .encode())!;
      expect(c.alerts, t);
    });

    test('a 15-byte payload reads the thresholds and ignores the rest', () {
      final c = BmsConfig.decode(
          [1, 1, 2, 3, 4, 5, 6, 0x64, 0, 0xC8, 0, 0x37, 0, 9, 9])!;
      expect(c.alerts!.tempLimitC, 55);
    });
  });

  group('SystemConfig', () {
    test('decodes the 8-byte layout offset by offset', () {
      final c = SystemConfig.decode(
          [70, 1, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])!;
      expect(c.buzzerVolume, 70);
      expect(c.throttleSource, 1);
      expect(c.remoteMac, [0x11, 0x22, 0x33, 0x44, 0x55, 0x66]);
    });

    test('round trips', () {
      const c = SystemConfig(
          buzzerVolume: 55, throttleSource: 0, remoteMac: kUnsetMac);
      final back = SystemConfig.decode(c.encode())!;
      expect(back.buzzerVolume, 55);
      expect(back.throttleSource, 0);
      expect(back.remoteMac, kUnsetMac);
    });

    test('a short payload is corruption', () {
      expect(SystemConfig.decode([70, 1, 0x11]), isNull);
    });
  });
}
