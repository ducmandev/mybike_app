// Test decode protobuf BikeLogMsg/BatteryLogMsg/ChargerLogMsg, Dashboard struct,
// driving mode labels (SUPER / TURTLE), và giải mã bitmask lỗi 32-bit binary-verified.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/proto/bike_log.dart';

Uint8List u8(List<int> xs) => Uint8List.fromList(xs);

List<int> varint(int v) {
  final out = <int>[];
  while (v > 0x7f) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return out;
}

List<int> tag(int field, int wire) => varint((field << 3) | wire);

void main() {
  test('BikeLogMsg: speed/state/kmLeft/charging', () {
    final speed = <int>[...tag(16, 5), 0x00, 0x00, 0xCC, 0x41]; // 25.5f
    final state = <int>[...tag(13, 0), 3]; // DRIVE
    final km = <int>[...tag(21, 5), 0x00, 0x00, 0x28, 0x42]; // 42.0f
    final nameBytes = utf8.encode('Xe nha');
    final name = <int>[...tag(1, 2), ...varint(nameBytes.length), ...nameBytes];
    final charger = <int>[...tag(5, 0), ...varint(1500)];
    final charging = <int>[...tag(22, 2), ...varint(charger.length), ...charger];

    final msg = decodeBikeLogMsg(u8([...name, ...state, ...speed, ...km, ...charging]));

    expect(msg.name, 'Xe nha');
    expect(msg.state, BikeState.drive);
    expect(msg.speed, closeTo(25.5, 0.001));
    expect(msg.kmLeft, closeTo(42.0, 0.001));
    expect(msg.charging, isNotNull);
    expect(msg.charging!.power, 1500);
  });

  test('BikeLogMsg: unknown field được bỏ qua', () {
    final unknown = <int>[...tag(99, 0), 5];
    final speed = <int>[...tag(16, 5), 0x00, 0x00, 0xCC, 0x41];
    final msg = decodeBikeLogMsg(u8([...unknown, ...speed]));
    expect(msg.speed, closeTo(25.5, 0.001));
  });

  test('BatteryLogMsg: cellVols packed + voltage', () {
    final f1 = ByteData(4)..setFloat32(0, 3.85, Endian.little);
    final f2 = ByteData(4)..setFloat32(0, 3.86, Endian.little);
    final body = [...f1.buffer.asUint8List(), ...f2.buffer.asUint8List()];
    final cells = <int>[...tag(12, 2), ...varint(body.length), ...body];
    final volt = <int>[...tag(1, 5), 0x9A, 0x99, 0x69, 0x42];
    final soc = <int>[...tag(17, 5), 0x00, 0x00, 0x99, 0x42];

    final m = decodeBatteryLogMsg(u8([...volt, ...cells, ...soc]));
    expect(m.voltage, closeTo(58.4, 0.001));
    expect(m.cellVols, hasLength(2));
    expect(m.cellVols[0], closeTo(3.85, 0.001));
    expect(m.cellVols[1], closeTo(3.86, 0.001));
    expect(m.socSoc, closeTo(76.5, 0.01));
  });

  test('decodeBikeLogMsg trên buffer rỗng trả về message rỗng', () {
    final m = decodeBikeLogMsg(u8([]));
    expect(m.state, BikeState.off);
    expect(m.name, '');
    expect(m.charging, isNull);
  });

  test('field với wire-type sai không làm desync phần sau', () {
    final wrongWire = <int>[...tag(16, 0), 5];
    final km = <int>[...tag(21, 5), 0x00, 0x00, 0x28, 0x42];
    final m = decodeBikeLogMsg(u8([...wrongWire, ...km]));
    expect(m.speed, 0.0);
    expect(m.kmLeft, closeTo(42.0, 0.001));
  });

  test('BatteryLogMsg: decode từ JSON UTF-8 payload (hỗ trợ 23 cell)', () {
    final cell23 = List.generate(23, (i) => 3.70 + (i * 0.005));
    final jsonString = jsonEncode({
      'voltage': 85.1,
      'current': 2.4,
      'balancing': 1,
      'protection': 0,
      'charge': true,
      'discharge': false,
      'cellVols': cell23,
      'NTCs': [31.5, 32.0, 31.8],
      'soc': {
        'V': 85.1,
        'I': 2.4,
        'soc': 82.5,
        'cycles': 145.0,
      },
    });

    final bytes = Uint8List.fromList(utf8.encode(jsonString));
    final m = decodeBatteryLogMsg(bytes);

    expect(m.voltage, closeTo(85.1, 0.001));
    expect(m.current, closeTo(2.4, 0.001));
    expect(m.cellVols, hasLength(23));
    expect(m.cellVols.first, closeTo(3.70, 0.001));
    expect(m.cellVols.last, closeTo(3.81, 0.001));
    expect(m.socSoc, closeTo(82.5, 0.01));
    expect(m.socCycles, closeTo(145.0, 0.01));
  });

  group('Driving Mode Labels & Dashboard Struct Firmware Version', () {
    test('BikeState.super_ là SUPER (S) và BikeState.turtle là TURTLE (T)', () {
      final superMsg = BikeLogMsg()..state = BikeState.super_;
      expect(superMsg.drivingModeLabel, 'SUPER (S)');
      expect(superMsg.drivingModeShort, 'S');

      final turtleMsg = BikeLogMsg()..state = BikeState.turtle;
      expect(turtleMsg.drivingModeLabel, 'TURTLE (T)');
      expect(turtleMsg.drivingModeShort, 'T');
    });

    test('decodeDashboardStruct không hardcode 1.14.0 và cắt bỏ stale-tail > 41B', () {
      final raw = Uint8List(50); // 41B hợp lệ + 9B stale tail
      final bd = ByteData.sublistView(raw);
      bd.setFloat32(0, 31219.5, Endian.little);
      bd.setFloat32(4, 48.0, Endian.little);
      bd.setFloat32(8, -22.5, Endian.little);
      raw[14] = 0; // not parking
      bd.setFloat32(15, 75.8, Endian.little);
      raw[19] = 63;
      bd.setFloat32(20, 29.0, Endian.little);
      bd.setFloat32(24, 34.0, Endian.little);
      bd.setFloat32(28, 32.0, Endian.little);
      raw[32] = BikeState.super_.index;
      bd.setUint32(33, 0x08, Endian.little);
      bd.setFloat32(37, 171.4, Endian.little);
      // Stale tail garbage
      for (var i = 41; i < 50; i++) {
        raw[i] = 0xFF;
      }

      final defaultVer = decodeDashboardStruct(raw);
      expect(defaultVer.version, '');
      expect(defaultVer.odo, closeTo(31219.5, 0.01));
      expect(defaultVer.speed, closeTo(48.0, 0.01));
      expect(defaultVer.voltage, closeTo(75.8, 0.01));
      expect(defaultVer.percent, 63);
      expect(defaultVer.state, BikeState.super_);
      expect(defaultVer.error, 0x08);
      expect(defaultVer.kmLeft, closeTo(171.4, 0.01));

      final fw115 = decodeDashboardStruct(raw, firmwareVersion: '1.15.0');
      expect(fw115.version, '1.15.0');
    });
  });

  group('Binary-Verified Dashboard Error Bitmask (decodeBikeErrorMask)', () {
    test('errorMask == 0 trả về danh sách rỗng', () {
      expect(decodeBikeErrorMask(0), isEmpty);
    });

    test('Giải mã đúng toàn bộ 8 bit 0..7 theo bảng binary v1.15.0', () {
      final expectedCodes = {
        0: ('001', true),
        1: ('002', false),
        2: ('004', true),
        3: ('008', true),
        4: ('016', false),
        5: ('032', true),
        6: ('064', true),
        7: ('128', true),
      };

      for (final entry in expectedCodes.entries) {
        final bit = entry.key;
        final (code, critical) = entry.value;
        final decoded = decodeBikeErrorMask(1 << bit);
        expect(decoded, hasLength(1));
        expect(decoded.first.bit, bit);
        expect(decoded.first.mask, 1 << bit);
        expect(decoded.first.code, code);
        expect(decoded.first.critical, critical);
        expect(decoded.first.title, isNotEmpty);
        expect(decoded.first.detail, isNotEmpty);
      }
    });

    test('Giải mã nhiều bit đồng thời và fallback cho bit 8..31 tương lai', () {
      final multi = decodeBikeErrorMask(0x01 | 0x08 | 0x80 | (1 << 10));
      expect(multi.map((e) => e.bit).toList(), [0, 3, 7, 10]);
      expect(multi[0].code, '001');
      expect(multi[1].code, '008');
      expect(multi[2].code, '128');
      expect(multi[3].bit, 10);
      expect(multi[3].mask, 0x400);
      expect(multi[3].detail, contains('Error bit 10'));
      expect(multi[3].detail, contains('0x400'));
      expect(multi[3].critical, isFalse);
    });
  });
}
