// Xin quyền runtime cho BLE — flutter_blue_plus KHÔNG tự xin trên Android.
// Android 12+ (API 31+): BLUETOOTH_SCAN + BLUETOOTH_CONNECT (+ Location tùy chọn cho GPS)
// Android < 12 (API <= 30): CHỈ yêu cầu ACCESS_FINE_LOCATION (BLUETOOTH_SCAN/CONNECT chưa tồn tại)
// iOS: Quyền Bluetooth được cấp phép tự nhiên qua NSBluetoothAlwaysUsageDescription
// và CBCentralManager của FlutterBluePlus.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

class BlePermissions {
  BlePermissions._();

  static int? _cachedAndroidSdkInt;

  /// Cho phép unit test giả lập Android API level.
  @visibleForTesting
  static int? Function()? androidSdkIntProvider;

  /// Đọc Android API level (`ro.build.version.sdk`) không phụ thuộc plugin ngoài.
  static int? detectAndroidSdkInt() {
    if (androidSdkIntProvider != null) return androidSdkIntProvider!();
    if (_cachedAndroidSdkInt != null) return _cachedAndroidSdkInt;
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final res = Process.runSync('getprop', const ['ro.build.version.sdk']);
      if (res.exitCode == 0) {
        final parsed = int.tryParse(res.stdout.toString().trim());
        if (parsed != null && parsed > 0) {
          _cachedAndroidSdkInt = parsed;
          return parsed;
        }
      }
    } catch (_) {}
    return null;
  }

  /// Kiểm tra kết quả quyền BLE trên Android theo đúng API level:
  /// - API < 31 (Android 11 trở xuống): chỉ yêu cầu `location.isGranted` (KHÔNG yêu cầu `BLUETOOTH_CONNECT`).
  /// - API >= 31 (Android 12 trở lên): yêu cầu cả `scan.isGranted && connect.isGranted`.
  static bool evaluateAndroidPermissions({
    required int? sdkInt,
    required PermissionStatus scan,
    required PermissionStatus connect,
    required PermissionStatus location,
  }) {
    if (sdkInt != null && sdkInt < 31) {
      return location.isGranted;
    }
    return scan.isGranted && connect.isGranted;
  }

  /// Kiểm tra trạng thái từ chối vĩnh viễn theo đúng API level Android.
  static bool evaluateAndroidPermanentlyDenied({
    required int? sdkInt,
    required PermissionStatus scan,
    required PermissionStatus connect,
    required PermissionStatus location,
  }) {
    if (sdkInt != null && sdkInt < 31) {
      return location.isPermanentlyDenied;
    }
    return scan.isPermanentlyDenied || connect.isPermanentlyDenied;
  }

  /// Xin đủ quyền BLE. Trả về true nếu scan/connect được phép chạy.
  static Future<bool> ensure() async {
    if (kIsWeb) return true;
    if (Platform.isIOS) {
      var adapter = FlutterBluePlus.adapterStateNow;
      if (adapter == BluetoothAdapterState.unknown) {
        try {
          adapter = await FlutterBluePlus.adapterState
              .where((s) => s != BluetoothAdapterState.unknown)
              .first
              .timeout(const Duration(seconds: 6));
        } catch (_) {
          adapter = FlutterBluePlus.adapterStateNow;
        }
      }

      try {
        if (!await Permission.locationWhenInUse.isGranted) {
          await Permission.locationWhenInUse.request();
        }
      } catch (_) {}

      try {
        if (await Permission.locationWhenInUse.isGranted) {
          if (!await Permission.locationAlways.isGranted) {
            await Permission.locationAlways.request();
          }
        }
      } catch (_) {}

      try {
        if (!await Permission.notification.isGranted) {
          await Permission.notification.request();
        }
      } catch (_) {}

      return adapter != BluetoothAdapterState.unauthorized;
    }
    if (!Platform.isAndroid) return true;

    final sdkInt = detectAndroidSdkInt();

    // Android < 12 (API <= 30): chỉ xin locationWhenInUse, không yêu cầu BLUETOOTH_SCAN / BLUETOOTH_CONNECT.
    if (sdkInt != null && sdkInt < 31) {
      final location = await Permission.locationWhenInUse.request();
      return evaluateAndroidPermissions(
        sdkInt: sdkInt,
        scan: PermissionStatus.granted,
        connect: PermissionStatus.granted,
        location: location,
      );
    }

    // Android 12+ (API 31+): xin BLUETOOTH_SCAN + BLUETOOTH_CONNECT (+ locationWhenInUse cho GPS).
    final results = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
    ].request();

    final scan = results[Permission.bluetoothScan] ??
        PermissionStatus.permanentlyDenied;
    final connect = results[Permission.bluetoothConnect] ??
        PermissionStatus.permanentlyDenied;
    final location = results[Permission.locationWhenInUse] ??
        PermissionStatus.denied;

    return evaluateAndroidPermissions(
      sdkInt: sdkInt,
      scan: scan,
      connect: connect,
      location: location,
    );
  }

  /// Quyền bị từ chối vĩnh viễn? → cần mở Settings.
  static Future<bool> permanentlyDenied() async {
    if (kIsWeb) return false;
    if (Platform.isIOS) {
      return FlutterBluePlus.adapterStateNow == BluetoothAdapterState.unauthorized;
    }
    if (!Platform.isAndroid) return false;

    final sdkInt = detectAndroidSdkInt();
    if (sdkInt != null && sdkInt < 31) {
      final location = await Permission.locationWhenInUse.status;
      return evaluateAndroidPermanentlyDenied(
        sdkInt: sdkInt,
        scan: PermissionStatus.granted,
        connect: PermissionStatus.granted,
        location: location,
      );
    }

    final scan = await Permission.bluetoothScan.status;
    final connect = await Permission.bluetoothConnect.status;
    final location = await Permission.locationWhenInUse.status;
    return evaluateAndroidPermanentlyDenied(
      sdkInt: sdkInt,
      scan: scan,
      connect: connect,
      location: location,
    );
  }
}
