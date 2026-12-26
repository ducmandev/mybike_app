import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/ble/gatt.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/core/session/bike_session_crypto.dart';

class _TestBleHarness extends BleController {
  final BleState _initial;
  _TestBleHarness(this._initial);

  @override
  BleState build() => _initial;
}

void main() {
  group('1. BikeModel Resolution & Complete 11-Model Matrix Tests', () {
    test('Có chính xác 11 model và nhận diện chuẩn từ modelString', () {
      expect(BikeModel.values, hasLength(11));
      expect(BikeModel.resolve(modelString: 'W200'), BikeModel.w200);
      expect(BikeModel.resolve(modelString: 'W200B'), BikeModel.w200b);
      expect(BikeModel.resolve(modelString: 'W++'), BikeModel.wPlus);
      expect(BikeModel.resolve(modelString: 'QT'), BikeModel.qt);
      expect(BikeModel.resolve(modelString: 'QT_S1'), BikeModel.qtS1);
      expect(BikeModel.resolve(modelString: 'QT_S2'), BikeModel.qtS2);
      expect(BikeModel.resolve(modelString: 'QT_S2_3kw'), BikeModel.qtS2_3kw);
      expect(BikeModel.resolve(modelString: 'QT_S3'), BikeModel.qtS3);
      expect(BikeModel.resolve(modelString: 'QT_S3_3kw'), BikeModel.qtS3_3kw);
      expect(BikeModel.resolve(modelString: 'ERA_E1'), BikeModel.eraE1);
      expect(BikeModel.resolve(modelString: 'ERA_E2'), BikeModel.eraE2);
    });

    test('Mỗi model trong 11 model có đúng seriesCells (20 hoặc 23, KHÔNG BAO GIỜ 24), packTopologyLabel & maxRangeKm', () {
      for (final m in BikeModel.values) {
        expect(m.seriesCells == 20 || m.seriesCells == 23, isTrue,
            reason: '${m.code} không được có 24 cell (seriesCells=${m.seriesCells})');
        expect(m.seriesCells, isNot(24));
        expect(m.maxRangeKm, greaterThanOrEqualTo(200));
        expect(m.packTopologyLabel, isNotEmpty);
      }

      // Weaver Gen 1: 20S9P NMC, 200 km
      for (final m in [BikeModel.w200, BikeModel.w200b, BikeModel.wPlus]) {
        expect(m.seriesCells, 20);
        expect(m.packTopologyLabel, '20S9P NMC');
        expect(m.maxRangeKm, 200);
      }

      // Quantum Gen 2: 23S6P LFP, 270 km
      expect(BikeModel.qt.seriesCells, 23);
      expect(BikeModel.qt.packTopologyLabel, '23S6P LFP');
      expect(BikeModel.qt.maxRangeKm, 270);

      // Quantum S1/S2/S2 3kW: 23S6P LFP, 285 km
      for (final m in [BikeModel.qtS1, BikeModel.qtS2, BikeModel.qtS2_3kw]) {
        expect(m.seriesCells, 23);
        expect(m.packTopologyLabel, '23S6P LFP');
        expect(m.maxRangeKm, 285);
      }

      // Quantum S3 / S3 3kW / Era E1 / Era E2: 23S4P LFP, 200 km
      for (final m in [
        BikeModel.qtS3,
        BikeModel.qtS3_3kw,
        BikeModel.eraE1,
        BikeModel.eraE2,
      ]) {
        expect(m.seriesCells, 23);
        expect(m.packTopologyLabel, '23S4P LFP');
        expect(m.maxRangeKm, 200);
      }
    });

    test('Nhận diện từ số khung VIN Mask', () {
      expect(BikeModel.resolve(vinOrSerial: 'RL9C1FNLS12345678'), BikeModel.w200);
      expect(BikeModel.resolve(vinOrSerial: 'RL9C1FNSS12345678'), BikeModel.qt);
      expect(BikeModel.resolve(vinOrSerial: 'RL9C4NGSS12345678'), BikeModel.qtS1);
      expect(BikeModel.resolve(vinOrSerial: 'RX5C4MHSS12345678'), BikeModel.qtS2);
      expect(BikeModel.resolve(vinOrSerial: 'RX5C4MJSS12345678'), BikeModel.qtS3);
      expect(BikeModel.resolve(vinOrSerial: 'RX5C5FMKM12345678'), BikeModel.eraE1);
      expect(BikeModel.resolve(vinOrSerial: 'RX5C5FMLM12345678'), BikeModel.eraE2);
    });

    test('Nhận diện từ BLE Advertised Name', () {
      expect(BikeModel.resolve(deviceName: 'W200-8825'), BikeModel.w200);
      expect(BikeModel.resolve(deviceName: 'W200B-1123'), BikeModel.w200b);
      expect(BikeModel.resolve(deviceName: 'W++-9912'), BikeModel.wPlus);
      expect(BikeModel.resolve(deviceName: 'QT-0012'), BikeModel.qt);
      expect(BikeModel.resolve(deviceName: 'QTS1-4567'), BikeModel.qtS1);
      expect(BikeModel.resolve(deviceName: 'QTS2-1111'), BikeModel.qtS2);
      expect(BikeModel.resolve(deviceName: 'QTS3-2222'), BikeModel.qtS3);
      expect(BikeModel.resolve(deviceName: 'ERA-E1-3333'), BikeModel.eraE1);
      expect(BikeModel.resolve(deviceName: 'ERA-E2-4444'), BikeModel.eraE2);
      expect(BikeModel.resolve(deviceName: 'UnknownDevice'), BikeModel.qtS1);
    });
  });

  group('2. Hardware Generation & Capabilities Interlock Tests', () {
    test('Dòng Weaver (Gen 1): Không hỗ trợ LOCK, không IMU SlopeOp, không ChargingProfile, không NFC taplo', () {
      for (final m in [BikeModel.w200, BikeModel.w200b, BikeModel.wPlus]) {
        expect(m.generation, BikeGeneration.gen1Weaver);
        expect(m.supportsImmobilizerLock, isFalse, reason: '${m.code} không hỗ trợ khóa chống trộm');
        expect(m.supportsChargingProfile, isFalse);
        expect(m.supportsSlopeOp, isFalse);
        expect(m.hasNfcTaplo, isFalse);
        expect(m.hasDiscreteMainPcb, isTrue);
        expect(m.batteryChemistry, BatteryChemistry.nmc20s);
      }
    });

    test('Dòng Quantum & Quantum S: Hỗ trợ ImmobilizerLock, KHÔNG hỗ trợ ChargingProfile', () {
      for (final m in [
        BikeModel.qt,
        BikeModel.qtS1,
        BikeModel.qtS2,
        BikeModel.qtS2_3kw,
        BikeModel.qtS3,
        BikeModel.qtS3_3kw,
      ]) {
        expect(m.supportsImmobilizerLock, isTrue);
        expect(m.supportsChargingProfile, isFalse);
        expect(m.hasNfcTaplo, isTrue);
      }
    });

    test('Dòng Era (Gen 4): Hỗ trợ cả ImmobilizerLock và ChargingProfile (ChargerOp)', () {
      for (final m in [BikeModel.eraE1, BikeModel.eraE2]) {
        expect(m.generation, BikeGeneration.gen4Era);
        expect(m.supportsImmobilizerLock, isTrue);
        expect(m.supportsChargerOp, isTrue);
        expect(m.supportsChargingProfile, isTrue);
      }
    });
  });

  group('3. Battery Chemistry & Voltage SoC Estimation Tests', () {
    test('Pin NMC 20S của dòng Weaver: tuyến tính 60V (0%) -> 84V (100%)', () {
      final model = BikeModel.w200;
      expect(model.calculateSocFromVoltage(59.0), 0.0);
      expect(model.calculateSocFromVoltage(60.0), 0.0);
      expect(model.calculateSocFromVoltage(72.0), closeTo(50.0, 0.1));
      expect(model.calculateSocFromVoltage(84.0), 100.0);
      expect(model.calculateSocFromVoltage(85.0), 100.0);
    });

    test('Pin LFP 23S của dòng Quantum/Era: đường cong LFP chuẩn', () {
      final model = BikeModel.qtS1;
      expect(model.calculateSocFromVoltage(63.0), 0.0);
      expect(model.calculateSocFromVoltage(64.0), 0.0);
      expect(model.calculateSocFromVoltage(83.95), 100.0);
      final plateauSoc = model.calculateSocFromVoltage(73.6);
      expect(plateauSoc, greaterThan(30.0));
      expect(plateauSoc, lessThan(60.0));
    });
  });

  group('4. Binary-Verified GATT UUIDs & Legacy Auth Algorithm Tests', () {
    test('GATT UUIDs tách biệt hoàn toàn legacyAppAuthChar (4cb05df8) vs addCardChar (c75ebe03)', () {
      expect(Gatt.legacyAppAuthChar, '4cb05df8-9c3a-4d7e-9b2f-8e1a3c6d5b41');
      expect(Gatt.addCardChar, 'c75ebe03-ea2f-4c0e-a720-1e7112a72d81');
      expect(Gatt.legacyAppAuthChar, isNot(equals(Gatt.addCardChar)));
      expect(Gatt.appAuthChar, 'c8eaf27b-9fb7-4bc3-b11a-bf68c97b1b1f');
      expect(Gatt.authorizationChar, '5e9a2c71-0b3d-4f86-a1c2-7d4e8f0b9a63');
      expect(Gatt.advertisedServiceUuids, {Gatt.authService, Gatt.infoService});
    });

    test('Tính toán Legacy Auth Response 16 byte thành công', () {
      final challenge16 = Uint8List.fromList([
        0x10, 0x22, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde,
        0xf0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0x00,
      ]);
      const password = 'mySecretPassword';

      final resp1 = BikeSessionCrypto.computeLegacyAuthResponse(
        password: password,
        challenge16: challenge16,
      );
      expect(resp1.length, 16);
      expect(
        BikeSessionCrypto.computeLegacyAuthResponse(
          password: password,
          challenge16: challenge16,
        ),
        equals(resp1),
      );
      expect(
        BikeSessionCrypto.computeLegacyAuthResponse(
          password: 'otherPassword',
          challenge16: challenge16,
        ),
        isNot(equals(resp1)),
      );
    });

    test('Throw error nếu challenge < 15 bytes', () {
      expect(
        () => BikeSessionCrypto.computeLegacyAuthResponse(
          password: '123',
          challenge16: Uint8List.fromList([1, 2, 3]),
        ),
        throwsArgumentError,
      );
    });
  });

  group('5. Model-Gated Controls & Pure-Toggle Immobilizer Protection', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      VehicleStorageService.instance.resetSecureStorageFallbackForTest();
    });

    test('setChargingProfile chặn trên Quantum S1, gửi raw byte 0x00/0x01/0x02 trên Era E1', () async {
      final writes = <List<int>>[];

      final qtCtrl = _TestBleHarness(BleState(
        phase: BlePhase.connected,
        isAuthorized: true,
        bikeModel: BikeModel.qtS1,
        sessionKey: Uint8List(32),
      ));
      final qtContainer = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => qtCtrl)],
      );
      addTearDown(qtContainer.dispose);
      qtContainer.read(bleProvider);
      qtCtrl.writeSettingTestOverride = (uuid, data, label) async {
        writes.add(data);
        return 'Đã ghi $label xuống xe';
      };

      final blockedMsg = await qtCtrl.setChargingProfile(2);
      expect(blockedMsg, contains('không hỗ trợ'));
      expect(writes, isEmpty);

      final eraCtrl = _TestBleHarness(BleState(
        phase: BlePhase.connected,
        isAuthorized: true,
        bikeModel: BikeModel.eraE1,
        sessionKey: Uint8List(32),
      ));
      final eraContainer = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => eraCtrl)],
      );
      addTearDown(eraContainer.dispose);
      eraContainer.read(bleProvider);
      eraCtrl.writeSettingTestOverride = (uuid, data, label) async {
        expect(uuid, Gatt.chargingProfileChar);
        writes.add(data);
        return 'Đã ghi $label xuống xe';
      };

      await eraCtrl.setChargingProfile(2);
      expect(writes, [
        [2]
      ]);
      expect(eraContainer.read(bleProvider).chargingProfile, 2);
    });

    test('setImmobilizerLocked không gửi lặp lệnh pure-toggle khi telemetry đã ở đúng BikeState.lock', () async {
      final tele = BikeLogMsg()
        ..state = BikeState.lock
        ..speed = 0.0;
      final ctrl = _TestBleHarness(BleState(
        phase: BlePhase.connected,
        isAuthorized: true,
        bikeModel: BikeModel.qtS1,
        isLocked: true,
        sessionKey: Uint8List(32),
        lastTelemetry: tele,
      ));
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => ctrl)],
      );
      addTearDown(container.dispose);
      container.read(bleProvider);

      var writeCount = 0;
      ctrl.writeSettingTestOverride = (uuid, data, label) async {
        writeCount++;
        return 'Đã ghi $label xuống xe';
      };

      // Đã khóa -> gọi setImmobilizerLocked(true) KHÔNG được ghi eec8fd7f lần nữa (tránh pure-toggle mở khóa nhầm!)
      final res = await ctrl.setImmobilizerLocked(true);
      expect(writeCount, 0);
      expect(res, contains('đã đang ở trạng thái khóa'));

      // Mở khóa -> gửi 1 lần duy nhất
      await ctrl.setImmobilizerLocked(false);
      expect(writeCount, 1);
      expect(container.read(bleProvider).isLocked, isFalse);
    });

    test('setPairingTokenOverride cập nhật BleState & getter pairingTokenOverride', () async {
      final ctrl = _TestBleHarness(const BleState(phase: BlePhase.idle));
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => ctrl)],
      );
      addTearDown(container.dispose);
      container.read(bleProvider);

      expect(ctrl.pairingTokenOverride, isNull);
      await ctrl.setPairingTokenOverride('deadbeef-1111-2222-3333-444455556666');
      expect(ctrl.pairingTokenOverride, 'deadbeef-1111-2222-3333-444455556666');
      expect(
        container.read(bleProvider).pairingTokenOverride,
        'deadbeef-1111-2222-3333-444455556666',
      );
      await ctrl.setPairingTokenOverride('');
      expect(ctrl.pairingTokenOverride, isNull);
      expect(container.read(bleProvider).pairingTokenOverride, isNull);
    });
  });
}
