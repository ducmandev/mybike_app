// BLE controller — kết nối ổn định cho Phase 1.
//
// Chiến lược ổn định (khắc phục điểm yếu của app gốc):
// - Nhớ xe kết nối lần cuối (shared_preferences) → tự kết nối lại khi mở app.
// - Nghe connectionState → khi đứt ngoài ý muốn, tự reconnect với backoff
//   2→4→8→16→30s, tối đa 5 lần.
// - Sau 2 lần reconnect fail liên tiếp: nghi bond mismatch → removeBond()
//   rồi thử lại (app gốc bắt user vào Settings xoá bond thủ công).
// - MTU 517 re-request mỗi lần kết nối (chunk 244 byte như app gốc).

import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../proto/bike_log.dart';
import '../models/trip_gps_point.dart';
import '../models/saved_bike.dart';
import '../services/foreground_service.dart';
import '../services/gps_route_snapping_service.dart';
import '../services/trip_gps_tracker.dart';
import '../services/trip_recording_gate.dart';
import '../services/trip_storage_service.dart';
import '../services/vehicle_storage_service.dart';
import '../services/parking_storage_service.dart';
import '../session/bike_session_crypto.dart';
import '../ota/ota_codec.dart';
import '../ota/ota_models.dart';
import '../ota/ota_uploader.dart';
import '../utils/rssi_distance_helper.dart';
import 'ble_command_queue.dart';
import 'ble_logger.dart';
import 'ble_permissions.dart';
import 'gatt.dart';
import 'proximity_rssi_tracker.dart';
import '../models/bike_model_profile.dart';
export '../models/bike_model_profile.dart';

export '../models/trip_gps_point.dart';
export '../models/saved_bike.dart';
export '../models/parked_location.dart';
export '../services/vehicle_storage_service.dart';
export '../services/parking_storage_service.dart';

enum BlePhase { idle, scanning, connecting, connected, reconnecting, disconnected }

class BikeTelemetry {
  final BikeLogMsg? bike;
  final DateTime at;
  BikeTelemetry(this.bike, this.at);
}

class TripData {
  /// Quãng đường đọc từ đồng hồ ODO của ECU xe (km).
  final double distanceKm;

  /// Quãng đường thực tế đo bằng GPS (tự loại đoạn mất sóng / nắn theo đường, km).
  final double gpsDistanceKm;

  /// Số lần mất tín hiệu GPS đã bị loại trừ trong chuyến đi hiện tại.
  final int gpsSignalLossCount;

  final Duration duration;
  final double avgSpeedKmh;
  final double maxSpeedKmh;
  final int usedPercent;
  final double powerKw;

  const TripData({
    this.distanceKm = 0.0,
    this.gpsDistanceKm = 0.0,
    this.gpsSignalLossCount = 0,
    this.duration = Duration.zero,
    this.avgSpeedKmh = 0.0,
    this.maxSpeedKmh = 0.0,
    this.usedPercent = 0,
    this.powerKw = 0.0,
  });

  TripData copyWith({
    double? distanceKm,
    double? gpsDistanceKm,
    int? gpsSignalLossCount,
    Duration? duration,
    double? avgSpeedKmh,
    double? maxSpeedKmh,
    int? usedPercent,
    double? powerKw,
  }) =>
      TripData(
        distanceKm: distanceKm ?? this.distanceKm,
        gpsDistanceKm: gpsDistanceKm ?? this.gpsDistanceKm,
        gpsSignalLossCount: gpsSignalLossCount ?? this.gpsSignalLossCount,
        duration: duration ?? this.duration,
        avgSpeedKmh: avgSpeedKmh ?? this.avgSpeedKmh,
        maxSpeedKmh: maxSpeedKmh ?? this.maxSpeedKmh,
        usedPercent: usedPercent ?? this.usedPercent,
        powerKw: powerKw ?? this.powerKw,
      );
}

/// Bản ghi một chuyến đi thực tế được lưu vào bộ nhớ bền vững (Metadata & Tệp riêng)
class TripRecord {
  final String id;
  final DateTime startTime;
  final DateTime endTime;

  /// Quãng đường do xe báo từ ODO ECU (km).
  final double distanceKm;

  /// Quãng đường thực tế theo GPS bản đồ (đã nắn đường / trừ đoạn mất sóng GPS).
  final double? gpsDistanceKm;

  /// Đánh dấu lộ trình & chỉ số GPS đã được nắn theo đường bộ (OSRM Map Matching).
  final bool isGpsRoadSnapped;

  /// Số lần mất sóng GPS đã bị loại trừ khỏi phép đo KM GPS.
  final int gpsSignalLossCount;

  final int durationSec;
  final double avgSpeedKmh;
  final double maxSpeedKmh;
  final int usedPercent;
  final double? startOdo;
  final double? endOdo;
  final List<TripGpsPoint> route;

  TripRecord({
    String? id,
    required this.startTime,
    required this.endTime,
    required this.distanceKm,
    this.gpsDistanceKm,
    this.isGpsRoadSnapped = false,
    this.gpsSignalLossCount = 0,
    required this.durationSec,
    required this.avgSpeedKmh,
    required this.maxSpeedKmh,
    required this.usedPercent,
    this.startOdo,
    this.endOdo,
    this.route = const [],
  }) : id = id ?? 'trip_${startTime.millisecondsSinceEpoch}';

  /// Trả về chỉ số KM GPS hữu hiệu: ưu tiên [gpsDistanceKm] đã lưu/nắn đường;
  /// nếu bản ghi cũ chưa có thì tính trực tiếp từ [loadedRoute] (hoặc [route])
  /// đã loại trừ các đoạn mất sóng GPS. Trả về `null` nếu không có dữ liệu GPS.
  double? effectiveGpsDistanceKm([List<TripGpsPoint>? loadedRoute]) {
    if (gpsDistanceKm != null) return gpsDistanceKm;
    final pts = (loadedRoute != null && loadedRoute.isNotEmpty) ? loadedRoute : route;
    if (pts.length < 2) return null;
    return GpsRouteAnalyzer.measureRoute(pts, isRoadSnapped: isGpsRoadSnapped).distanceKm;
  }

  TripRecord copyWith({
    String? id,
    DateTime? startTime,
    DateTime? endTime,
    double? distanceKm,
    double? gpsDistanceKm,
    bool? isGpsRoadSnapped,
    int? gpsSignalLossCount,
    int? durationSec,
    double? avgSpeedKmh,
    double? maxSpeedKmh,
    int? usedPercent,
    double? startOdo,
    double? endOdo,
    List<TripGpsPoint>? route,
  }) {
    return TripRecord(
      id: id ?? this.id,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      distanceKm: distanceKm ?? this.distanceKm,
      gpsDistanceKm: gpsDistanceKm ?? this.gpsDistanceKm,
      isGpsRoadSnapped: isGpsRoadSnapped ?? this.isGpsRoadSnapped,
      gpsSignalLossCount: gpsSignalLossCount ?? this.gpsSignalLossCount,
      durationSec: durationSec ?? this.durationSec,
      avgSpeedKmh: avgSpeedKmh ?? this.avgSpeedKmh,
      maxSpeedKmh: maxSpeedKmh ?? this.maxSpeedKmh,
      usedPercent: usedPercent ?? this.usedPercent,
      startOdo: startOdo ?? this.startOdo,
      endOdo: endOdo ?? this.endOdo,
      route: route ?? this.route,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'startTime': startTime.toIso8601String(),
    'endTime': endTime.toIso8601String(),
    'distanceKm': distanceKm,
    if (gpsDistanceKm != null) 'gpsDistanceKm': gpsDistanceKm,
    if (isGpsRoadSnapped) 'isGpsRoadSnapped': true,
    if (gpsSignalLossCount > 0) 'gpsSignalLossCount': gpsSignalLossCount,
    'durationSec': durationSec,
    'avgSpeedKmh': avgSpeedKmh,
    'maxSpeedKmh': maxSpeedKmh,
    'usedPercent': usedPercent,
    if (startOdo != null) 'startOdo': startOdo,
    if (endOdo != null) 'endOdo': endOdo,
    if (route.isNotEmpty) 'route': route.map((e) => e.toJson()).toList(),
  };

  Map<String, dynamic> toMetadataJson() => {
    'id': id,
    'startTime': startTime.toIso8601String(),
    'endTime': endTime.toIso8601String(),
    'distanceKm': distanceKm,
    if (gpsDistanceKm != null) 'gpsDistanceKm': gpsDistanceKm,
    if (isGpsRoadSnapped) 'isGpsRoadSnapped': true,
    if (gpsSignalLossCount > 0) 'gpsSignalLossCount': gpsSignalLossCount,
    'durationSec': durationSec,
    'avgSpeedKmh': avgSpeedKmh,
    'maxSpeedKmh': maxSpeedKmh,
    'usedPercent': usedPercent,
    if (startOdo != null) 'startOdo': startOdo,
    if (endOdo != null) 'endOdo': endOdo,
  };

  factory TripRecord.fromJson(Map<String, dynamic> json) {
    final startTime = DateTime.tryParse(json['startTime'] as String? ?? '') ?? DateTime.now();
    return TripRecord(
      id: json['id'] as String? ?? 'trip_${startTime.millisecondsSinceEpoch}',
      startTime: startTime,
      endTime: DateTime.tryParse(json['endTime'] as String? ?? '') ?? DateTime.now(),
      distanceKm: (json['distanceKm'] as num?)?.toDouble() ?? 0.0,
      gpsDistanceKm: (json['gpsDistanceKm'] as num?)?.toDouble(),
      isGpsRoadSnapped: json['isGpsRoadSnapped'] == true,
      gpsSignalLossCount: (json['gpsSignalLossCount'] as num?)?.toInt() ?? 0,
      durationSec: (json['durationSec'] as num?)?.toInt() ?? 0,
      avgSpeedKmh: (json['avgSpeedKmh'] as num?)?.toDouble() ?? 0.0,
      maxSpeedKmh: (json['maxSpeedKmh'] as num?)?.toDouble() ?? 0.0,
      usedPercent: (json['usedPercent'] as num?)?.toInt() ?? 0,
      startOdo: (json['startOdo'] as num?)?.toDouble(),
      endOdo: (json['endOdo'] as num?)?.toDouble(),
      route: (json['route'] as List?)
              ?.map((e) => TripGpsPoint.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
    );
  }
}

class BleState {
  final BlePhase phase;
  final BluetoothDevice? device;
  final String? bikeName;
  final int reconnectAttempt;
  final String? message;
  final bool dashboardEncrypted; // decode liên tục thất bại → cần handshake
  final List<BluetoothCharacteristic> characteristics;
  final bool isAuthorized;
  final Uint8List? sessionKey;
  final BikeLogMsg? lastTelemetry;
  final BatteryLogMsg? lastBattery;
  final bool isFindingBike;
  final TripData trip;
  final List<TripRecord> tripHistory;
  final String? userName;
  final bool autoLockWalkAway; // Auto-Secure: rời xa → tắt xe → BẬT khóa an toàn
  final bool walkUpUnlock; // Đến gần (RSSI >= ngưỡng) → tự MỞ khóa an toàn
  final bool walkUpAutoPowerOn; // Tính năng phụ: Tự BẬT NGUỒN XE sẵn khi tới gần
  final bool walkUpKeepAwake; // Tùy chọn đỏ: Giữ xe luôn bật khi ở gần (tắt tay / tắt chân chống vẫn tự mở lại)
  final double? walkUpRssiThreshold; // Ngưỡng RSSI tùy chỉnh khi lại gần (-45 .. -72 dBm, mặc định -55.0)
  final double? autoLockRssiThreshold; // Ngưỡng RSSI tùy chỉnh khi rời xa (-68 .. -95 dBm, mặc định -83.0)
  final bool antiTheft5m; // Chống trộm: rời xa ≥5m → TẮT xe bất kể trạng thái → khóa
  final bool antiForgetAlert;
  final int autoLockDistance; // 0: Gần (~-75dBm), 1: Vừa (~-85dBm), 2: Xa (~-92dBm)
  final int antiForgetDistance; // 0: Gần (~-75dBm), 1: Vừa (~-85dBm), 2: Xa (~-92dBm)
  final int? rssi;
  final int? filteredRssi;
  final DateTime? lastTimeSynced;
  final int findBikePattern; // Chu kỳ lặp còi tìm xe (0: 1.5s, 1: 1.4s, 2: 1.0s)
  final String? frameSerial;
  final bool idlingTurnOff; // tự tắt khi đỗ (firmware IDLING_TURN_OFF)
  final int chargingProfile; // 0=Standard, 1=Fast, 2=Boost (firmware CHARGING — chỉ dòng Era)
  final bool isLocked; // Khóa chống trộm / Immobilizer (char eec8fd7f: pure toggle)
  final bool autoReconnect; // Tự động quét & kết nối lại xe khi mất sóng / mở app
  final bool continuousScan; // Chế độ quét liên tục không giới hạn số lần
  final int reconnectMaxAttempts; // Số lần thử quét/kết nối lại tối đa (mặc định 5)
  final int reconnectIntervalSeconds; // Chu kỳ quét / thời gian giữa các lần thử (mặc định 5s)
  final String? bikeModelCode; // từ 4aae98e9 (vd: "QT_S1")
  final String? boardManifest; // từ 73d50009 (vd: "1adadba-#-8c02b07-896e9a7")
  final double? vescCurrent; // từ 35a9b4f6 float[0] (A)
  final double? vescVoltage; // từ 35a9b4f6 float[1] (V)
  final double? vescDutyCycle; // từ 35a9b4f6 float[2] (0.0..1.0)
  final bool vescProgActive; // chỉ đọc (read-only) từ b0ca953d
  final List<SavedBike> savedBikes; // Danh sách xe trong nhà xe (Garage)
  final String? activeBikeId; // ID xe đang kích hoạt điều khiển
  final BikeModel bikeModel; // Model phân loại (Weaver, Quantum, Quantum S, Era)
  final bool isLegacyAuth; // Cờ đang chạy luồng xác thực Legacy Auth (4cb05df8)
  final String? firmwareVersion; // Phiên bản firmware (đọc từ d1da175e, vd "1.15.0")
  final String? pairingTokenOverride; // Pairing token tùy chỉnh cho firmware tương lai (1.16.0+)

  const BleState({
    required this.phase,
    this.device,
    this.bikeName,
    this.reconnectAttempt = 0,
    this.message,
    this.dashboardEncrypted = false,
    this.characteristics = const [],
    this.isAuthorized = false,
    this.sessionKey,
    this.lastTelemetry,
    this.lastBattery,
    this.isFindingBike = false,
    this.trip = const TripData(),
    this.tripHistory = const [],
    this.userName,
    this.autoLockWalkAway = false,
    this.walkUpUnlock = false,
    this.walkUpAutoPowerOn = false,
    this.walkUpKeepAwake = false,
    this.walkUpRssiThreshold,
    this.autoLockRssiThreshold,
    this.antiTheft5m = false,
    this.antiForgetAlert = true,
    this.autoLockDistance = 1,
    this.antiForgetDistance = 1,
    this.rssi,
    this.filteredRssi,
    this.lastTimeSynced,
    this.findBikePattern = 0,
    this.idlingTurnOff = false,
    this.chargingProfile = 0,
    this.isLocked = false,
    this.autoReconnect = true,
    this.continuousScan = false,
    this.reconnectMaxAttempts = 10,
    this.reconnectIntervalSeconds = 3,
    this.frameSerial,
    this.bikeModelCode,
    this.boardManifest,
    this.vescCurrent,
    this.vescVoltage,
    this.vescDutyCycle,
    this.vescProgActive = false,
    this.savedBikes = const [],
    this.activeBikeId,
    this.bikeModel = BikeModel.qtS1,
    this.isLegacyAuth = false,
    this.firmwareVersion,
    this.pairingTokenOverride,
  });

  BleState copyWith({
    BlePhase? phase,
    BluetoothDevice? device,
    String? bikeName,
    int? reconnectAttempt,
    String? message,
    bool? dashboardEncrypted,
    List<BluetoothCharacteristic>? characteristics,
    bool? isAuthorized,
    Uint8List? sessionKey,
    BikeLogMsg? lastTelemetry,
    BatteryLogMsg? lastBattery,
    bool? isFindingBike,
    TripData? trip,
    List<TripRecord>? tripHistory,
    String? userName,
    bool? autoLockWalkAway,
    bool? walkUpUnlock,
    bool? walkUpAutoPowerOn,
    bool? walkUpKeepAwake,
    double? walkUpRssiThreshold,
    double? autoLockRssiThreshold,
    bool? antiTheft5m,
    bool? antiForgetAlert,
    int? autoLockDistance,
    int? antiForgetDistance,
    int? rssi,
    int? filteredRssi,
    bool clearRssi = false,
    DateTime? lastTimeSynced,
    int? findBikePattern,
    bool? idlingTurnOff,
    int? chargingProfile,
    bool? isLocked,
    bool? autoReconnect,
    bool? continuousScan,
    int? reconnectMaxAttempts,
    int? reconnectIntervalSeconds,
    String? frameSerial,
    String? bikeModelCode,
    String? boardManifest,
    double? vescCurrent,
    double? vescVoltage,
    double? vescDutyCycle,
    bool? vescProgActive,
    List<SavedBike>? savedBikes,
    String? activeBikeId,
    BikeModel? bikeModel,
    bool? isLegacyAuth,
    String? firmwareVersion,
    String? pairingTokenOverride,
    bool clearPairingTokenOverride = false,
  }) =>
      BleState(
        phase: phase ?? this.phase,
        device: device ?? this.device,
        bikeName: bikeName ?? this.bikeName,
        reconnectAttempt: reconnectAttempt ?? this.reconnectAttempt,
        message: message,
        dashboardEncrypted: dashboardEncrypted ?? this.dashboardEncrypted,
        characteristics: characteristics ?? this.characteristics,
        isAuthorized: isAuthorized ?? this.isAuthorized,
        sessionKey: sessionKey ?? this.sessionKey,
        lastTelemetry: lastTelemetry ?? this.lastTelemetry,
        lastBattery: lastBattery ?? this.lastBattery,
        isFindingBike: isFindingBike ?? this.isFindingBike,
        trip: trip ?? this.trip,
        tripHistory: tripHistory ?? this.tripHistory,
        userName: userName ?? this.userName,
        autoLockWalkAway: autoLockWalkAway ?? this.autoLockWalkAway,
        walkUpUnlock: walkUpUnlock ?? this.walkUpUnlock,
        walkUpAutoPowerOn: walkUpAutoPowerOn ?? this.walkUpAutoPowerOn,
        walkUpKeepAwake: walkUpKeepAwake ?? this.walkUpKeepAwake,
        walkUpRssiThreshold: walkUpRssiThreshold ?? this.walkUpRssiThreshold,
        autoLockRssiThreshold: autoLockRssiThreshold ?? this.autoLockRssiThreshold,
        antiTheft5m: antiTheft5m ?? this.antiTheft5m,
        antiForgetAlert: antiForgetAlert ?? this.antiForgetAlert,
        autoLockDistance: autoLockDistance ?? this.autoLockDistance,
        antiForgetDistance: antiForgetDistance ?? this.antiForgetDistance,
        rssi: clearRssi ? null : (rssi ?? this.rssi),
        filteredRssi: clearRssi ? null : (filteredRssi ?? this.filteredRssi),
        lastTimeSynced: lastTimeSynced ?? this.lastTimeSynced,
        findBikePattern: findBikePattern ?? this.findBikePattern,
        idlingTurnOff: idlingTurnOff ?? this.idlingTurnOff,
        chargingProfile: chargingProfile ?? this.chargingProfile,
        isLocked: isLocked ?? this.isLocked,
        autoReconnect: autoReconnect ?? this.autoReconnect,
        continuousScan: continuousScan ?? this.continuousScan,
        reconnectMaxAttempts: reconnectMaxAttempts ?? this.reconnectMaxAttempts,
        reconnectIntervalSeconds: reconnectIntervalSeconds ?? this.reconnectIntervalSeconds,
        frameSerial: frameSerial ?? this.frameSerial,
        bikeModelCode: bikeModelCode ?? this.bikeModelCode,
        boardManifest: boardManifest ?? this.boardManifest,
        vescCurrent: vescCurrent ?? this.vescCurrent,
        vescVoltage: vescVoltage ?? this.vescVoltage,
        vescDutyCycle: vescDutyCycle ?? this.vescDutyCycle,
        vescProgActive: vescProgActive ?? this.vescProgActive,
        savedBikes: savedBikes ?? this.savedBikes,
        activeBikeId: activeBikeId ?? this.activeBikeId,
        bikeModel: bikeModel ?? this.bikeModel,
        isLegacyAuth: isLegacyAuth ?? this.isLegacyAuth,
        firmwareVersion: firmwareVersion ?? this.firmwareVersion,
        pairingTokenOverride: clearPairingTokenOverride
            ? null
            : (pairingTokenOverride ?? this.pairingTokenOverride),
      );

  /// Tạo state kết nối mới nhưng GIỮ NGUYÊN toàn bộ cài đặt & lịch sử người dùng
  /// đã nạp từ SharedPreferences (auto-lock, walk-up, ngưỡng RSSI, garage, trips...).
  BleState forNewConnection({
    required BluetoothDevice device,
    String? bikeName,
    required BikeModel bikeModel,
    TripData? trip,
  }) =>
      BleState(
        phase: BlePhase.connecting,
        device: device,
        bikeName: bikeName ?? this.bikeName,
        bikeModel: bikeModel,
        trip: trip ?? const TripData(),
        tripHistory: tripHistory,
        userName: userName,
        autoLockWalkAway: autoLockWalkAway,
        walkUpUnlock: walkUpUnlock,
        walkUpAutoPowerOn: walkUpAutoPowerOn,
        walkUpKeepAwake: walkUpKeepAwake,
        walkUpRssiThreshold: walkUpRssiThreshold,
        autoLockRssiThreshold: autoLockRssiThreshold,
        antiTheft5m: antiTheft5m,
        antiForgetAlert: antiForgetAlert,
        autoLockDistance: autoLockDistance,
        antiForgetDistance: antiForgetDistance,
        findBikePattern: findBikePattern,
        idlingTurnOff: idlingTurnOff,
        chargingProfile: chargingProfile,
        autoReconnect: autoReconnect,
        continuousScan: continuousScan,
        reconnectMaxAttempts: reconnectMaxAttempts,
        reconnectIntervalSeconds: reconnectIntervalSeconds,
        savedBikes: savedBikes,
        activeBikeId: activeBikeId,
        pairingTokenOverride: pairingTokenOverride,
      );
}

class BleController extends Notifier<BleState> {
  static const _kLastBikeId = 'last_bike_id';
  static const _kLastBikeName = 'last_bike_name';
  static const _backoff = [2, 4, 8, 16, 30]; // giây
  static const int _maxAndroidScansPer30s = 3;
  static const Duration _androidScanThrottleWindow = Duration(seconds: 30);
  static const Duration _androidPostScanSettle = Duration(milliseconds: 250);

  StreamSubscription? _connSub;
  StreamSubscription? _notifySub;
  StreamSubscription<BluetoothAdapterState>? _adapterStateSub;
  BluetoothAdapterState? _lastAdapterState;
  Timer? _adapterResumeTimer;
  Timer? _reconnectTimer;
  int _connectGeneration = 0;
  final List<DateTime> _recentAndroidScanStarts = <DateTime>[];
  Completer<void>? _passiveConnectCancel;
  BluetoothDevice? _passiveConnectDevice;
  Timer? _pollTimer;
  bool _pollBusy = false;
  bool _authInProgress = false;
  bool _otaInProgress = false;
  bool _pendingForceRssiRead = false;
  bool _radarScreenActive = false;
  BluetoothCharacteristic? _dashChar;
  BluetoothCharacteristic? _batteryChar;
  int _batteryPollCounter = 0;
  int _rssiPollCounter = 0;
  bool _manualDisconnect = false;
  bool _reconnectPending = false;
  int _reconnectAttempts = 0;
  int _failStreak = 0;
  int _decodeFailStreak = 0;
  int _dashboardFailStreak = 0;
  int _plainLogCount = 0;

  bool _establishBusy = false; // mutex: 1 handshake/lúc — chống double-flow
  bool _restoreBusy = false; // mutex: 1 restore/lúc — chống khởi động song song
  final BleCommandQueue _commandQueue = BleCommandQueue(
    onBackgroundError: (tag, error) =>
        BleLogger.instance.event('bg_read_err', {'tag': tag, 'error': '$error'}),
  );
  bool _isCommandBusy = false; // mutex: chống gửi dồn dập nhiều lệnh tới BMS
  bool get _hasPendingUserCommand =>
      _isCommandBusy || _commandQueue.hasPendingUserCommand;
  DateTime? _lastCommandCompletedAt; // mốc hoàn tất lệnh trước (cooldown bus CAN/BMS)

  bool _recoveryDisconnect = false; // disconnect trong recovery: ĐỪNG đóng logger
  Uint8List? _sessionKey;
  int _writeCounter = 0;
  String? _lastRawStatusSig;

  final _telemetry = StreamController<BikeTelemetry>.broadcast();

  static const _kAutoLockWalkAway = 'auto_lock_walk_away';
  static const _kWalkUpUnlock = 'walk_up_unlock';
  static const _kWalkUpAutoPowerOn = 'walk_up_auto_power_on';
  static const _kWalkUpKeepAwake = 'walk_up_keep_awake';
  static const _kWalkUpRssiThreshold = 'walk_up_rssi_threshold';
  static const _kAutoLockRssiThreshold = 'auto_lock_rssi_threshold';
  static const _kAntiTheft5m = 'anti_theft_5m';
  static const _kAutoReconnect = 'auto_reconnect_enabled';
  static const _kContinuousScan = 'continuous_scan_enabled';
  static const _kReconnectMaxAttempts = 'reconnect_max_attempts';
  static const _kReconnectIntervalSeconds = 'reconnect_interval_seconds';
  static const _kAntiForgetAlert = 'anti_forget_alert';
  static const _kAutoLockDistance = 'auto_lock_distance';
  static const _kAntiForgetDistance = 'anti_forget_distance';
  static const _kFindBikePattern = 'find_bike_pattern';
  static const _kIdlingTurnOff = 'fw_idling_turn_off';
  static const _kChargingProfile = 'fw_charging_profile';
  static const _kUserName = 'user_profile_name';

  final _rssiTracker = ProximityRssiTracker();
  int _autoLockCounter = 0;
  int _theftCounter = 0;
  int _unlockNearCounter = 0;
  int _nearMarginCounter = 0;
  bool _autoSecureBusy = false; // đang chạy chuỗi tắt→ARM (chống chạy chồng)
  bool _walkUpBusy = false; // đang chạy chuỗi walk-up unlock→turnOn
  DateTime? _lastManualCommandAt; // user-intent-first: ngừng automation 10s CHỈ sau thao tác thủ công của user
  DateTime? _walkUpRetryAfter; // cooldown thử lại nếu walk-up trước thất bại hoặc vừa auto-lock
  int _antiForgetCounter = 0;
  bool _walkUpTriggered = false;
  bool _walkUpConsumed = false;
  bool _openedByWalkUp = false;
  bool _hasEnteredDriveInSession = false;
  DateTime? _walkUpOpenedAt;
  int _rearmFarCounter = 0;
  static const Duration kWalkUpIdleTimeout = Duration(seconds: 90);
  DateTime? _connectedAt;
  bool _hasBeenNearBike = false;
  bool _manualLockInProgress = false;
  bool _wasBikeOnForKeepAwake = false;
  DateTime? _keepAwakeRetryAfter;
  DateTime? _keepAwakeLastAttemptAt;
  DateTime? _keepAwakeOnSince;
  int _keepAwakeFailStreak = 0;

  static bool get isIosPlatform => RssiDistanceHelper.isIosPlatform();

  /// Ngưỡng RSSI rời xa mặc định theo nền tảng (iOS CoreBluetooth thường yếu hơn Android ~3-5 dB).
  static List<double> defaultAutoLockThresholds({bool? isIos}) =>
      RssiDistanceHelper.defaultAutoLockThresholds(isIos: isIos);

  /// Ngưỡng RSSI lại gần mặc định theo nền tảng (iOS để trong túi quần thường đo ~ -58..-65 dBm ngay cạnh xe).
  static double defaultWalkUpThreshold({bool? isIos}) =>
      RssiDistanceHelper.defaultWalkUpThreshold(isIos: isIos);

  double get effectiveWalkUpRssiThreshold =>
      state.walkUpRssiThreshold ?? defaultWalkUpThreshold();

  double get effectiveAutoLockRssiThreshold =>
      state.autoLockRssiThreshold ??
      defaultAutoLockThresholds()[state.autoLockDistance.clamp(0, 2)];

  /// Kiểm tra mẫu RSSI hợp lệ (loại bỏ sentinel `127`, `0`, giá trị dương hoặc cực nhiễu `< -115`).
  static bool isValidRssi(int rssi) => RssiDistanceHelper.isValidRssi(rssi);

  /// Bật/tắt chế độ ưu tiên đọc RSSI mỗi chu kỳ khi màn hình Radar (Tìm xe) đang mở.
  void setRadarScreenActive(bool active) {
    _radarScreenActive = active;
    if (active &&
        state.phase == BlePhase.connected &&
        state.isAuthorized &&
        !_hasPendingUserCommand) {
      unawaited(_pollDashboard(forceRssiRead: true));
    }
  }

  /// Ước tính khoảng cách (mét) từ RSSI bằng mô hình Path-Loss (TxPower -59 dBm @ 1m, n=2.4).
  /// Cộng bù +5 dB trên iOS để cân bằng mức đọc CoreBluetooth với Android.
  static double estimateDistanceMetersFromRssi(int rssi, {bool? isIos}) =>
      RssiDistanceHelper.estimateDistanceMeters(rssi, isIos: isIos);

  void _markCommandTimestamp({required bool isAutomation}) {
    final now = DateTime.now();
    _commandQueue.markCommandTimestamp(isAutomation: isAutomation, now: now);
    if (!isAutomation) {
      _lastManualCommandAt = now;
    }
  }

  final TripSessionCoordinator _tripSession = TripSessionCoordinator();
  bool _archiveBusy = false;
  Timer? _bikeOffArchiveTimer;
  DateTime? _bikeOffSince;
  Timer? _disconnectGraceTimer;
  Duration? _pendingDisconnectGraceDuration;
  DateTime? _lastActiveRideAt;
  bool _hasPendingDisconnectArchive = false;
  RecoveredTripCache? _pendingRecoveredCache;

  void _cancelTripLifecycleTimers() {
    _bikeOffArchiveTimer?.cancel();
    _bikeOffArchiveTimer = null;
    _disconnectGraceTimer?.cancel();
    _disconnectGraceTimer = null;
    _pendingDisconnectGraceDuration = null;
    _hasPendingDisconnectArchive = false;
  }

  void _resetTripRuntimeMetadata() {
    _cancelTripLifecycleTimers();
    _bikeOffSince = null;
    _lastActiveRideAt = null;
  }

  @override
  BleState build() {
    ref.onDispose(_teardown);
    _watchAdapterState();
    _initSavedBike();
    return const BleState(phase: BlePhase.idle);
  }

  /// Lắng nghe trạng thái bật/tắt Bluetooth hệ thống:
  /// - Khi người dùng TẮT Bluetooth: tạm dừng mọi vòng reconnect/passive-connect
  ///   (không đốt số lần retry vô ích, không để GATT handle bị kẹt).
  /// - Khi người dùng BẬT LẠI Bluetooth: reset bộ đếm retry + quota scan, chờ 1.2s cho
  ///   BLE stack Android/iOS khởi tạo xong rồi tự động kết nối lại xe ngay lập tức.
  void _watchAdapterState() {
    if (kIsWeb || Platform.environment.containsKey('FLUTTER_TEST')) return;
    _adapterStateSub?.cancel();
    try {
      _adapterStateSub = FlutterBluePlus.adapterState.listen((adapterState) {
        final prev = _lastAdapterState;
        _lastAdapterState = adapterState;

        if (adapterState == BluetoothAdapterState.off ||
            adapterState == BluetoothAdapterState.turningOff) {
          _adapterResumeTimer?.cancel();
          _adapterResumeTimer = null;
          _cancelReconnect();
          BleLogger.instance.event('bt_adapter_off', {'state': adapterState.name});
          if (ref.mounted && state.activeBikeId != null) {
            state = state.copyWith(
              phase: BlePhase.disconnected,
              isAuthorized: false,
              message: 'Bluetooth đang tắt — sẽ tự kết nối lại ngay khi bạn bật Bluetooth.',
            );
          }
          return;
        }

        if (adapterState == BluetoothAdapterState.on &&
            prev != null &&
            prev != BluetoothAdapterState.on) {
          BleLogger.instance.event('bt_adapter_on', {'prev': prev.name});
          _cancelReconnect();
          _reconnectAttempts = 0;
          _failStreak = 0;
          _recentAndroidScanStarts.clear();
          _adapterResumeTimer?.cancel();
          _adapterResumeTimer = Timer(const Duration(milliseconds: 1500), () async {
            if (!ref.mounted) return;
            if (_manualDisconnect ||
                !state.autoReconnect ||
                state.activeBikeId == null ||
                state.activeBikeId!.isEmpty) {
              return;
            }
            await _waitForEstablishIdle();
            if (!ref.mounted || state.phase == BlePhase.connected) return;
            unawaited(tryRestoreLastBike());
          });
        }
      });
    } catch (_) {}
  }

  void _initSavedBike() async {
    final SharedPreferences prefs;
    try {
      prefs = await _prefs;
    } catch (e, st) {
      if (!ref.mounted) return;
      // shared_preferences hỏng (vd NoSuchMethodError getAll khi cài đè APK
      // bẩn) — phải báo rõ là lỗi bộ nhớ app, không để đội lố lỗi Bluetooth.
      await BleLogger.logAppError('prefs_init', e, st);
      state = state.copyWith(
        message: 'Lỗi bộ nhớ app (không đọc được cài đặt đã lưu): $e\n'
            '→ Gỡ app rồi cài lại APK mới.',
      );
      return;
    }
    if (!ref.mounted) return;
    final savedName = prefs.getString(_kLastBikeName);
    final savedId = prefs.getString(_kLastBikeId);
    final autoLock = prefs.getBool(_kAutoLockWalkAway) ?? false;
    final walkUp = prefs.getBool(_kWalkUpUnlock) ?? false;
    final walkUpPowerOn = prefs.getBool(_kWalkUpAutoPowerOn) ?? true;
    final walkUpKeepAwake = prefs.getBool(_kWalkUpKeepAwake) ?? false;
    final walkUpRssi = prefs.getDouble(_kWalkUpRssiThreshold);
    final autoLockRssi = prefs.getDouble(_kAutoLockRssiThreshold);
    final theft5m = prefs.getBool(_kAntiTheft5m) ?? false;
    final antiForget = prefs.getBool(_kAntiForgetAlert) ?? true;
    final autoLockDist = prefs.getInt(_kAutoLockDistance) ?? 1;
    final antiForgetDist = prefs.getInt(_kAntiForgetDistance) ?? 1;
    final findBikePat = prefs.getInt(_kFindBikePattern) ?? 0;
    final idlingOff = prefs.getBool(_kIdlingTurnOff) ?? false;
    final chargeP = prefs.getInt(_kChargingProfile) ?? 0;
    final savedUserName = prefs.getString(_kUserName);
    final autoReconn = prefs.getBool(_kAutoReconnect) ?? true;
    final contScan = prefs.getBool(_kContinuousScan) ?? false;
    final reconnMax = prefs.getInt(_kReconnectMaxAttempts) ?? 10;
    final reconnInterval = prefs.getInt(_kReconnectIntervalSeconds) ?? 3;

    final savedBikes = await VehicleStorageService.instance.loadSavedBikes();
    final tokenOverride =
        await VehicleStorageService.instance.getPairingTokenOverride();
    String? activeId = savedId;
    String? activeName = savedName;
    SavedBike? activeBike;

    if (savedBikes.isNotEmpty) {
      final defaultBike = savedBikes.firstWhere((b) => b.isDefault, orElse: () => savedBikes.first);
      if (activeId == null || !savedBikes.any((b) => b.id.toLowerCase() == activeId!.toLowerCase())) {
        activeId = defaultBike.id;
        activeName = defaultBike.name;
        activeBike = defaultBike;
      } else {
        activeBike = savedBikes.firstWhere((b) => b.id.toLowerCase() == activeId!.toLowerCase());
        activeName = activeBike.name;
      }
    }

    final resolvedModel = activeBike != null
        ? BikeModel.resolve(
            modelString: activeBike.model,
            vinOrSerial: activeBike.frameSerial,
            deviceName: activeBike.originalAdvName ?? activeBike.name,
          )
        : (activeName != null
            ? BikeModel.resolve(deviceName: activeName)
            : state.bikeModel);

    final loadedHistory = await TripStorageService.instance.loadAllTrips();

    state = state.copyWith(
      savedBikes: savedBikes,
      activeBikeId: activeId,
      bikeName: activeName ?? ((savedId != null && savedName != null) ? savedName : (savedId == null ? null : state.bikeName)),
      bikeModel: resolvedModel,
      userName: savedUserName,
      tripHistory: loadedHistory,
      autoLockWalkAway: autoLock,
      walkUpUnlock: walkUp,
      walkUpAutoPowerOn: walkUpPowerOn,
      walkUpKeepAwake: walkUpKeepAwake,
      walkUpRssiThreshold: walkUpRssi,
      autoLockRssiThreshold: autoLockRssi,
      antiTheft5m: theft5m,
      antiForgetAlert: antiForget,
      autoLockDistance: autoLockDist,
      antiForgetDistance: antiForgetDist,
      findBikePattern: findBikePat,
      idlingTurnOff: idlingOff,
      chargingProfile: chargeP,
      autoReconnect: autoReconn,
      continuousScan: contScan,
      reconnectMaxAttempts: reconnMax,
      reconnectIntervalSeconds: reconnInterval,
      pairingTokenOverride: tokenOverride,
    );
    // Đọc bộ đệm phiên dở dang (nếu app từng bị kill giữa chừng) vào vùng chờ đối chiếu ODO
    // TRƯỚC KHI auto-reconnect kết nối với xe (chặn rò rỉ cache GPS cũ vào ODO mới).
    await _prepareRecoveredTripCache(existingPrefs: prefs);
    if (!ref.mounted) return;
    // Tự động kết nối ngay khi mở app nếu đã từng kết nối xe trước đó
    if (activeId != null && activeId.isNotEmpty && autoReconn) {
      unawaited(tryRestoreLastBike());
    }
  }

  /// Cập nhật tên chủ xe hiển thị
  Future<void> setUserName(String name) async {
    final trimmed = name.trim();
    final prefs = await _prefs;
    await prefs.setString(_kUserName, trimmed);
    state = state.copyWith(userName: trimmed);
    BleLogger.instance.event('user_name_updated', {'name': trimmed});
  }

  /// Xóa toàn bộ lịch sử chuyến đi
  Future<void> clearTripHistory() async {
    state = state.copyWith(tripHistory: const []);
    try {
      await TripStorageService.instance.clearAll();
      BleLogger.instance.event('trip_history_cleared', {});
    } catch (_) {}
  }

  /// Xóa một chuyến đi cụ thể khỏi lịch sử hành trình
  Future<void> deleteTrip(TripRecord trip) async {
    final updated = state.tripHistory.where((t) =>
      t.id != trip.id &&
      !(t.startTime.millisecondsSinceEpoch == trip.startTime.millisecondsSinceEpoch &&
        (t.distanceKm - trip.distanceKm).abs() < 0.001)
    ).toList();
    state = state.copyWith(tripHistory: updated);
    try {
      await TripStorageService.instance.deleteTrip(trip);
      BleLogger.instance.event('trip_deleted', {
        'id': trip.id,
        'start_time': trip.startTime.toIso8601String(),
        'distance_km': trip.distanceKm,
        'remaining': updated.length,
      });
    } catch (e) {
      BleLogger.instance.event('trip_delete_error', {'error': '$e'});
    }
  }

  /// Tự động lưu chuyến đi hiện tại vào lịch sử.
  /// QUY TẮC: Chỉ lưu hành trình nếu quãng đường di chuyển từ 1km trở lên (>= 1.0 km).
  /// Nếu di chuyển dưới 1km (< 1.0 km) thì tuyệt đối không lưu hành trình.
  void _recordParkingSnapshot() {
    if (_device == null && state.bikeName == null) return;
    final devId = _device?.remoteId.str ?? '';
    final name = state.bikeName;
    if (name == null || name.trim().isEmpty) return;
    unawaited(ParkingStorageService.instance.recordParkedLocationOnDisconnect(
      bikeId: devId,
      bikeName: name.trim(),
      batteryPercent: state.lastTelemetry?.percent,
      voltage: state.lastTelemetry?.voltage,
      isLocked: state.isLocked,
    ));
  }

  Future<void> _prepareRecoveredTripCache({
    SharedPreferences? existingPrefs,
    DateTime? now,
  }) async {
    final cached = await TripGpsTracker.instance.loadRecoveredSessionCache(
      existingPrefs: existingPrefs,
    );
    if (cached == null) {
      _pendingRecoveredCache = null;
      return;
    }

    final currentNow = now ?? DateTime.now();
    final age = currentNow.difference(cached.snapshot.lastActiveAt);
    if (age.isNegative || age > TripRecordingPolicy.kMaxCrashResumeGap) {
      await _finalizeRecoveredSnapshotIfMeaningful(cached);
      _pendingRecoveredCache = null;
      return;
    }

    _pendingRecoveredCache = cached;
  }

  Future<void> _finalizeRecoveredSnapshotIfMeaningful(
    RecoveredTripCache cached,
  ) async {
    final snap = cached.snapshot;
    final odoKm = snap.odoDistanceKm;

    if (snap.startOdo != null &&
        odoKm >= TripStorageService.kMinTripDistanceKm) {
      final cleanedRoute = TripGpsTracker.cleanAndSmoothRoute(cached.points);
      final rawGpsMetrics = GpsRouteAnalyzer.measureRoute(cleanedRoute);
      final initialGpsKm = cleanedRoute.length >= 2
          ? double.parse(rawGpsMetrics.distanceKm.toStringAsFixed(2))
          : null;

      final record = TripRecord(
        startTime: snap.startTime,
        endTime: snap.lastActiveAt,
        distanceKm: double.parse(odoKm.toStringAsFixed(2)),
        gpsDistanceKm: initialGpsKm,
        isGpsRoadSnapped: false,
        gpsSignalLossCount: rawGpsMetrics.signalLossCount,
        durationSec: snap.durationSec,
        avgSpeedKmh: snap.avgSpeedKmh,
        maxSpeedKmh: snap.maxSpeedKmh,
        usedPercent: snap.usedPercent,
        startOdo: snap.startOdo,
        endOdo: snap.lastOdo,
        route: cleanedRoute,
      );

      state = state.copyWith(
        tripHistory: [
          record.copyWith(route: const []),
          ...state.tripHistory.where(
            (t) => t.id != record.id && !TripStorageService.isDuplicateTrip(t, record),
          ),
        ].take(250).toList(),
      );

      try {
        await TripStorageService.instance.saveTrip(
          trip: record,
          route: cleanedRoute,
        );
        BleLogger.instance.event('trip_recovered_from_cache', {
          'id': record.id,
          'dist_km': record.distanceKm,
          'gps_dist_km': record.gpsDistanceKm,
          'dur_sec': record.durationSec,
          'route_points': cleanedRoute.length,
        });
        if (cleanedRoute.length >= 2) {
          unawaited(_snapSavedTripInBackground(record, cleanedRoute));
        }
      } catch (e) {
        BleLogger.instance.event('trip_recovery_archive_error', {'error': '$e'});
      }
    }

    await TripGpsTracker.instance.clearSavedCache();
  }

  Future<void> _archiveCurrentTripIfMeaningful({
    DateTime? endTimeOverride,
  }) async {
    if (_archiveBusy) {
      BleLogger.instance.event('trip_archive_skipped_busy', {});
      return;
    }
    _archiveBusy = true;
    try {
      _cancelTripLifecycleTimers();
      final trip = state.trip;
      final startTime = _tripSession.startTime;
      final endTime = endTimeOverride ?? _bikeOffSince ?? _lastActiveRideAt ?? DateTime.now();
      final clampedEndTime = (startTime != null && endTime.isBefore(startTime))
          ? startTime
          : endTime;
      final rawSpanSec = startTime != null
          ? max(0, clampedEndTime.difference(startTime).inSeconds)
          : 0;
      final durSec = rawSpanSec > 0 ? rawSpanSec : trip.duration.inSeconds;
      final gpsDistKm = TripGpsTracker.instance.totalDistanceKm;
      // Dùng trực tiếp quãng đường đọc từ ODO xe chạy (_tripSession / trip.distanceKm)
      final effectiveDistKm = max(_tripSession.odoDistanceKm, trip.distanceKm);
      final currentRoute = TripGpsTracker.instance.getCurrentRoute();

      // Bỏ qua nếu chưa từng kích hoạt chuyến đi thật từ ECU hoặc ODO < 1.0 km
      if (!_tripSession.hasActiveRide ||
          startTime == null ||
          effectiveDistKm < TripStorageService.kMinTripDistanceKm) {
        BleLogger.instance.event('trip_skipped_under_1km', {
          'active_ride': _tripSession.hasActiveRide,
          'distance_km': effectiveDistKm,
          'odo_dist_km': trip.distanceKm,
          'gps_dist_km': gpsDistKm,
          'duration_sec': durSec,
          'gps_points': currentRoute.length,
        });
        // Dừng tracking và giải phóng bộ nhớ GPS của cuốc đi chưa đạt ngưỡng
        TripGpsTracker.instance.stopTracking();
        TripGpsTracker.instance.clear();
        _tripSession.reset();
        _resetTripRuntimeMetadata();
        state = state.copyWith(
          trip: TripData(powerKw: state.trip.powerKw),
        );
        return;
      }

      final startOdo = _tripSession.startOdo;
      final endOdo = _tripSession.lastOdo ?? state.lastTelemetry?.odo;
      final avgSpd = _tripSession.avgSpeedKmh > 0
          ? _tripSession.avgSpeedKmh
          : trip.avgSpeedKmh;
      final maxSpd = max(_tripSession.maxSpeedKmh, trip.maxSpeedKmh);
      final usedPct = max(_tripSession.usedPercent, trip.usedPercent);
      final recordedRoute = TripGpsTracker.instance.stopTracking();
      final rawGpsMetrics = GpsRouteAnalyzer.measureRoute(recordedRoute);
      final hasGpsRoute = recordedRoute.length >= 2;
      final initialGpsKm = hasGpsRoute
          ? double.parse(rawGpsMetrics.distanceKm.toStringAsFixed(2))
          : null;

      final record = TripRecord(
        startTime: startTime,
        endTime: clampedEndTime,
        distanceKm: double.parse(effectiveDistKm.toStringAsFixed(2)),
        gpsDistanceKm: initialGpsKm,
        isGpsRoadSnapped: false,
        gpsSignalLossCount: rawGpsMetrics.signalLossCount,
        durationSec: durSec,
        avgSpeedKmh: avgSpd,
        maxSpeedKmh: maxSpd,
        usedPercent: usedPct,
        startOdo: startOdo,
        endOdo: endOdo,
        route: recordedRoute,
      );

      // Snapshot xong: dọn sạch bộ nhớ RAM GPS & reset toàn bộ bộ đếm đồng bộ
      // NGAY TRƯỚC KHI await saveTrip để các sự kiện nối đuôi (bikeOff / turnOffBike -> disconnected)
      // không bao giờ đọc lại dữ liệu chuyến cũ.
      TripGpsTracker.instance.clear();
      _tripSession.reset();
      _resetTripRuntimeMetadata();
      state = state.copyWith(
        tripHistory: [
          record.copyWith(route: const []),
          ...state.tripHistory.where((t) =>
            t.id != record.id &&
            !TripStorageService.isDuplicateTrip(t, record)
          ),
        ].take(250).toList(),
        trip: TripData(powerKw: state.trip.powerKw),
      );

      // Lưu vào bộ nhớ chuẩn 2 tầng (Tách file tọa độ riêng, lưu metadata nhẹ)
      try {
        await TripStorageService.instance.saveTrip(
          trip: record,
          route: recordedRoute,
        );
        await TripGpsTracker.instance.clearSavedCache();
        BleLogger.instance.event('trip_archived', {
          'id': record.id,
          'dist_km': record.distanceKm,
          'gps_dist_km': record.gpsDistanceKm,
          'gps_loss_count': record.gpsSignalLossCount,
          'dur_sec': record.durationSec,
          'avg_speed': record.avgSpeedKmh,
          'route_points': recordedRoute.length,
        });
        if (recordedRoute.length >= 2) {
          unawaited(_snapSavedTripInBackground(record, recordedRoute));
        }
      } catch (e) {
        BleLogger.instance.event('trip_archive_error', {'error': '$e'});
      }
    } finally {
      _archiveBusy = false;
    }
  }

  /// Tự động nắn lộ trình GPS vừa lưu bám theo đường bộ (nếu online) và cập nhật lại KM GPS.
  Future<void> _snapSavedTripInBackground(
    TripRecord record,
    List<TripGpsPoint> route,
  ) async {
    try {
      final snapped = await GpsRouteSnappingService.instance.snapRouteToRoads(route);
      if (!snapped.metrics.isRoadSnapped) return;

      await updateTripGpsMatchResult(
        tripId: record.id,
        gpsDistanceKm: double.parse(snapped.metrics.distanceKm.toStringAsFixed(2)),
        isRoadSnapped: snapped.metrics.isRoadSnapped,
        signalLossCount: snapped.metrics.signalLossCount,
        snappedRoute: snapped.points,
      );
    } catch (e) {
      BleLogger.instance.event('trip_gps_snap_error', {'id': record.id, 'error': '$e'});
    }
  }

  /// Đồng bộ kết quả nắn đường & KM GPS thực tế xuống Storage và state Riverpod.
  Future<void> updateTripGpsMatchResult({
    required String tripId,
    required double gpsDistanceKm,
    required bool isRoadSnapped,
    required int signalLossCount,
    required List<TripGpsPoint> snappedRoute,
  }) async {
    await TripStorageService.instance.updateTripGpsMetrics(
      tripId: tripId,
      gpsDistanceKm: gpsDistanceKm,
      isRoadSnapped: isRoadSnapped,
      signalLossCount: signalLossCount,
      route: snappedRoute,
    );

    final updatedHistory = state.tripHistory.map((t) {
      if (t.id != tripId) return t;
      return t.copyWith(
        gpsDistanceKm: gpsDistanceKm,
        isGpsRoadSnapped: isRoadSnapped,
        gpsSignalLossCount: signalLossCount,
      );
    }).toList();
    state = state.copyWith(tripHistory: updatedHistory);
  }

  /// Xử lý telemetry ECU cho máy tính chuyến đi & cổng kích hoạt TripGpsTracker.
  TripData _processTripTelemetry(
    BikeLogMsg msg, {
    required bool isConnected,
    DateTime? now,
    bool allowGpsStreamStart = true,
    bool hasAuthoritativeState = true,
  }) {
    final currentNow = now ?? DateTime.now();
    final isDriveMode = TripRecordingPolicy.isEcuDriveMode(msg.state) && !msg.parking;
    final activeBikeId = _device?.remoteId.str ?? state.activeBikeId;

    // 1. Đối chiếu bộ đệm crash recovery (nếu có): CHỈ nối tiếp nếu cùng xe, xe còn bật & ODO khớp.
    // Tuyệt đối không giữ điểm GPS cũ khi bắt đầu cuốc mới.
    var wasResumedFromCrash = false;
    final pendingCrash = _pendingRecoveredCache;
    if (pendingCrash != null) {
      _pendingRecoveredCache = null;
      if (!_tripSession.hasActiveRide &&
          pendingCrash.snapshot.canResumeWith(
            msg: msg,
            bikeId: activeBikeId,
            now: currentNow,
          )) {
        _tripSession.restoreFromSnapshot(pendingCrash.snapshot);
        TripGpsTracker.instance.adoptRecoveredPoints(pendingCrash.points);
        _lastActiveRideAt = pendingCrash.snapshot.lastActiveAt;
        wasResumedFromCrash = true;
      } else {
        unawaited(_finalizeRecoveredSnapshotIfMeaningful(pendingCrash));
      }
    }

    // 2. Nếu vừa rớt BLE ngoài ý muốn rồi reconnect trong cửa sổ grace:
    // Kiểm tra xem xe có còn bật & ODO nối tiếp không; nếu xe đã tắt -> chốt chuyến cũ ngay!
    if (_hasPendingDisconnectArchive) {
      _disconnectGraceTimer?.cancel();
      _disconnectGraceTimer = null;
      _hasPendingDisconnectArchive = false;
      if (_tripSession.hasActiveRide &&
          (!hasAuthoritativeState
              ? TripRecordingPolicy.isEcuPoweredOff(msg)
              : !_tripSession.canContinueWith(msg))) {
        unawaited(
          _archiveCurrentTripIfMeaningful(
            endTimeOverride: _bikeOffSince ?? _lastActiveRideAt ?? currentNow,
          ),
        );
      }
    }

    final snapshot = _tripSession.ingestTelemetry(
      msg,
      gpsDistanceKm: TripGpsTracker.instance.totalDistanceKm,
      gpsSignalLossCount: TripGpsTracker.instance.signalLossCount,
      now: currentNow,
      hasAuthoritativeState: hasAuthoritativeState,
    );

    // Đảm bảo hành trình mới tinh luôn bắt đầu với bộ đệm GPS hoàn toàn trống
    if (snapshot.justStartedRide && !wasResumedFromCrash) {
      TripGpsTracker.instance.ensureFreshTripBuffer();
    }

    TripGpsTracker.instance.updateVehicleState(
      isConnected: isConnected,
      isBikeOn: msg.isBikeOn,
      isSideStandDown: msg.parking,
      isDriveMode: isDriveMode,
      speedKmh: msg.speed,
      activeRideStarted: snapshot.hasActiveRide,
    );

    if (snapshot.hasActiveRide) {
      if (snapshot.lastActiveAt != null) {
        _lastActiveRideAt = snapshot.lastActiveAt;
      }

      final recoverySnap = _tripSession.toRecoverySnapshot(
        bikeId: activeBikeId,
        now: currentNow,
      );
      TripGpsTracker.instance.updateRecoverySnapshot(recoverySnap);

      if (hasAuthoritativeState &&
          TripRecordingPolicy.isEcuPoweredOff(msg) &&
          msg.speed <= 0.5) {
        _bikeOffSince ??= snapshot.suggestedEndTime ?? currentNow;
        if (snapshot.shouldAutoFinalize) {
          _bikeOffArchiveTimer?.cancel();
          _bikeOffArchiveTimer = null;
          BleLogger.instance.event('trip_auto_finalized_on_bike_off', {
            'state': msg.state.name,
            'odo_dist_km': snapshot.distanceKm,
            'gps_dist_km': snapshot.gpsDistanceKm,
          });
          unawaited(
            _archiveCurrentTripIfMeaningful(
              endTimeOverride: _bikeOffSince ?? currentNow,
            ),
          );
          return TripData(powerKw: snapshot.powerKw);
        } else if (_bikeOffArchiveTimer == null) {
          final capturedOffAt = _bikeOffSince!;
          _bikeOffArchiveTimer = Timer(
            TripRecordingPolicy.kBikeOffConfirmDuration,
            () {
              _bikeOffArchiveTimer = null;
              if (!ref.mounted) return;
              if (_tripSession.hasActiveRide && _bikeOffSince != null) {
                unawaited(
                  _archiveCurrentTripIfMeaningful(
                    endTimeOverride: capturedOffAt,
                  ),
                );
              }
            },
          );
        }
      } else if (msg.isBikeOn || msg.speed > 0.5) {
        _bikeOffSince = null;
        _bikeOffArchiveTimer?.cancel();
        _bikeOffArchiveTimer = null;
      }

      if (allowGpsStreamStart &&
          !TripGpsTracker.instance.isTracking &&
          (snapshot.justStartedRide ||
              wasResumedFromCrash ||
              TripRecordingPolicy.isInActiveRideGear(msg) ||
              TripRecordingPolicy.isEcuActivelyRiding(msg))) {
        unawaited(TripGpsTracker.instance.startTracking());
      }
    } else {
      TripGpsTracker.instance.updateRecoverySnapshot(null);
    }

    return TripData(
      distanceKm: snapshot.distanceKm,
      gpsDistanceKm: snapshot.gpsDistanceKm,
      gpsSignalLossCount: snapshot.gpsSignalLossCount,
      duration: snapshot.duration,
      avgSpeedKmh: snapshot.avgSpeedKmh,
      maxSpeedKmh: snapshot.maxSpeedKmh,
      usedPercent: snapshot.usedPercent,
      powerKw: snapshot.powerKw,
    );
  }

  /// Tiếp nhận bản tin telemetry ECU trong môi trường kiểm thử (không mở luồng GPS OS).
  @visibleForTesting
  TripData ingestTripTelemetryForTesting(
    BikeLogMsg msg, {
    bool isConnected = true,
    DateTime? now,
    bool hasAuthoritativeState = true,
  }) {
    final trip = _processTripTelemetry(
      msg,
      isConnected: isConnected,
      now: now,
      allowGpsStreamStart: false,
      hasAuthoritativeState: hasAuthoritativeState,
    );
    state = state.copyWith(lastTelemetry: msg, trip: trip);
    return trip;
  }

  @visibleForTesting
  Future<void> prepareRecoveredTripCacheForTesting({DateTime? now}) =>
      _prepareRecoveredTripCache(now: now);

  @visibleForTesting
  void simulateConnectionLostForTesting({required bool manual, DateTime? now}) =>
      _handleConnectionLost(manual: manual, now: now);

  @visibleForTesting
  bool get hasPendingDisconnectArchiveForTesting => _hasPendingDisconnectArchive;

  @visibleForTesting
  Duration? get pendingDisconnectGraceForTesting => _pendingDisconnectGraceDuration;

  @visibleForTesting
  DateTime? get bikeOffSinceForTesting => _bikeOffSince;

  /// Pairing token tùy chỉnh (cho firmware tương lai 1.16.0+) lưu trong Secure Storage.
  String? get pairingTokenOverride => state.pairingTokenOverride;

  /// Lưu hoặc xóa pairing token tùy chỉnh (truyền `null` hoặc chuỗi rỗng để dùng bảng mặc định theo firmware).
  Future<void> setPairingTokenOverride(String? token) async {
    final trimmed = token?.trim();
    final effective = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    await VehicleStorageService.instance.setPairingTokenOverride(effective);
    state = state.copyWith(
      pairingTokenOverride: effective,
      clearPairingTokenOverride: effective == null,
    );
    BleLogger.instance.event('pairing_token_override_updated', {
      'has_override': effective != null,
    });
  }

  Future<void> setFindBikePattern(int val) async {
    final prefs = await _prefs;
    await prefs.setInt(_kFindBikePattern, val);
    state = state.copyWith(findBikePattern: val);
  }

  Future<void> setIdlingTurnOff(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kIdlingTurnOff, val);
    state = state.copyWith(idlingTurnOff: val);
  }

  /// Chọn cấu hình sạc (0=Standard, 1=Fast, 2=Boost) — CHỈ hỗ trợ phần cứng dòng Era (E1/E2).
  /// Firmware handler `8a2b0d10` nhận 1 byte RAW (`0x00`/`0x01`/`0x02`), KHÔNG phải ASCII.
  Future<String> setChargingProfile(int profile) async {
    if (!state.bikeModel.supportsChargingProfile) {
      return 'Dòng xe ${state.bikeModel.displayName} không hỗ trợ chọn cấu hình sạc '
          '(chỉ hỗ trợ dòng Era E1/E2 có bộ sạc thông minh ChargerOp).';
    }
    final clamped = profile.clamp(0, 2);
    final prefs = await _prefs;
    await prefs.setInt(_kChargingProfile, clamped);
    state = state.copyWith(chargingProfile: clamped);
    if (state.phase != BlePhase.connected || !state.isAuthorized) {
      return '⚠️ Xe chưa kết nối BLE. Đã lưu cấu hình sạc trên ứng dụng.';
    }
    return _writeSetting(
      Gatt.chargingProfileChar,
      [clamped],
      'profile sạc',
    );
  }

  /// Alias tương thích ngược tới [setChargingProfile].
  Future<String> setFwChargingProfile(int profile) =>
      setChargingProfile(profile);

  // ------------------------------------------------------------------
  // GATT Command Queue & Expected Length Table (Phase 1 normalization)
  // ------------------------------------------------------------------

  /// Hàng đợi tuần tự các thao tác GATT read/write chống đụng độ lỗi 129 / 133 trên Android & CoreBluetooth iOS.
  /// Bổ sung explicit timeout (mặc định 3500ms) để không bao giờ bị nghẽn chuỗi Future vô hạn khi thiết bị ngắt kết nối/bận.
  Future<T> _enqueueGatt<T>(
    Future<T> Function() action, {
    Duration timeout = const Duration(milliseconds: 3500),
  }) =>
      _commandQueue.enqueueGatt(action, timeout: timeout);

  /// Hàng đợi ưu tiên tuyệt đối cho lệnh điều khiển của người dùng (Bật/Tắt xe, Khóa/Mở xe, Tìm xe, Ghi cài đặt).
  /// Ngay khi gọi, tăng pending counter trong [_commandQueue] để mọi tác vụ nền
  /// (polling, RSSI, telemetry, fw settings) phát hiện và tự động nhường quyền ngay lập tức trong 0ms.
  Future<T> _enqueueUserCommand<T>(
    Future<T> Function() action, {
    String tag = 'UserCmd',
    Duration timeout = const Duration(milliseconds: 2500),
    bool isAutomation = false,
  }) {
    if (!isAutomation) {
      _lastManualCommandAt = DateTime.now();
    }
    return _commandQueue.enqueueUserCommand(
      action,
      tag: tag,
      timeout: timeout,
      isAutomation: isAutomation,
    );
  }

  /// Hàng đợi các tác vụ đọc nền định kỳ (Dashboard telemetry, RSSI, Battery details, FW settings).
  /// Nhường quyền ngay lập tức trong 0ms nếu có lệnh người dùng đang chờ hoặc đang bận.
  Future<T?> _enqueueBackgroundRead<T>(
    Future<T> Function() action, {
    String tag = 'BgRead',
    Duration timeout = const Duration(milliseconds: 1500),
  }) =>
      _commandQueue.enqueueBackgroundRead(
        action,
        tag: tag,
        timeout: timeout,
        shouldProceed: () =>
            !_isCommandBusy && !_otaInProgress && state.phase == BlePhase.connected,
      );

  /// Ghi characteristic thông minh — tự động nhận diện withoutResponse dựa theo thuộc tính characteristic
  /// và bọc timeout (mặc định 2000ms) để không bao giờ bị treo vĩnh viễn trên iOS CoreBluetooth.
  Future<void> _writeCharSmart(
    BluetoothCharacteristic c,
    List<int> data, {
    Duration timeout = const Duration(milliseconds: 2000),
  }) async {
    final withoutResp = !c.properties.write && c.properties.writeWithoutResponse;
    await c.write(data, withoutResponse: withoutResp).timeout(
      timeout,
      onTimeout: () => throw TimeoutException('Ghi characteristic ${c.uuid.str128} quá ${timeout.inMilliseconds}ms không phản hồi'),
    );
  }

  /// Bảng expectedLength chuẩn theo binary firmware để cắt NimBLE Stale-Tail buffer
  static int? expectedLengthForUuid(String uuid) {
    final clean = uuid.replaceAll('-', '').toLowerCase();
    if (clean.startsWith('6d2eb205')) return 41; // dashboard struct
    if (clean.startsWith('018e6a6f')) return 108; // bikeLog identity
    if (clean.startsWith('84c7be0b')) return 207; // batteryLog
    if (clean.startsWith('2c73e84e')) return 16;  // logBufferStats (4x uint32 LE)
    if (clean.startsWith('35a9b4f6')) return 12;  // vescSnapshot (3x float32 LE)
    if (clean.startsWith('4cb05df8')) return 12;  // legacyAppAuth
    if (clean.startsWith('eec8fd7f')) return 2;   // lockBike (uint16 LE)
    if (clean.startsWith('5d681587')) return 2;   // distance (uint16 LE)
    if (clean.startsWith('c75ebe03')) return 2;   // addCard
    if (clean.startsWith('0a19a49a') ||
        clean.startsWith('3b56ac38') ||
        clean.startsWith('a1d8e7c4') ||
        clean.startsWith('69c79762') ||
        clean.startsWith('b0ca953d') ||
        clean.startsWith('8a2b0d10') ||
        clean.startsWith('91e84eb0')) {
      return 1;
    }
    return null;
  }

  // ------------------------------------------------------------------
  // SETTINGS THẬT — service MASTER_CONFIG f7e2c8a1 (protected write)
  // ------------------------------------------------------------------

  @visibleForTesting
  Future<String> Function(String uuid, List<int> data, String label)?
      writeSettingTestOverride;

  @visibleForTesting
  Future<void> Function(String value, String label)? sendPowerTestOverride;

  @visibleForTesting
  void ingestRssiForTest(int curRssi, {DateTime? now}) =>
      _ingestRssiSample(curRssi, now: now);

  @visibleForTesting
  double? get smoothedRssiForTest => _rssiTracker.smoothedRssi;

  @visibleForTesting
  bool get walkUpConsumedForTest => _walkUpConsumed;

  @visibleForTesting
  bool get hasBeenNearBikeForTest => _hasBeenNearBike;

  @visibleForTesting
  bool get radarScreenActiveForTest => _radarScreenActive;

  @visibleForTesting
  void handleDashboardPayloadForTest(List<int> raw) => _handleDashboardPayload(raw);

  @visibleForTesting
  void setProximityTestTimestamps({DateTime? connectedAt, DateTime? lastManualCommandAt}) {
    if (connectedAt != null) _connectedAt = connectedAt;
    if (lastManualCommandAt != null) _lastManualCommandAt = lastManualCommandAt;
  }

  /// Ghi 1 lệnh setting xuống xe: protected write [counter][data][tag4]
  /// lên char trong service MASTER_CONFIG qua _enqueueUserCommand và _writeCharSmart.
  /// Mặc định verifyRead = false để trả về kết quả tức thì (< 80ms) khi BLE ATT Write Response xác nhận.
  /// Chỉ kích hoạt verifyRead khi cần xác minh firmware NVS parse value mới.
  Future<String> _writeSetting(
    String uuid,
    List<int> data,
    String label, {
    bool verifyRead = false,
    bool isAutomation = false,
  }) async {
    if (state.phase != BlePhase.connected || !state.isAuthorized) {
      return 'Xe chưa kết nối/xác thực — không ghi được $label';
    }
    if (writeSettingTestOverride != null) {
      _markCommandTimestamp(isAutomation: isAutomation);
      return writeSettingTestOverride!(uuid, data, label);
    }
    final c = _findCharacteristic(uuid);
    if (c == null) {
      BleLogger.instance.event('setting_write_err', {
        'char': uuid, 'label': label, 'error': 'char not found',
      });
      return 'Xe không expose characteristic $label';
    }
    if (_sessionKey == null) {
      return 'Chưa có session key — không ghi được $label';
    }
    return _enqueueUserCommand(() async {
      final cnt = _writeCounter;
      try {
        final frame = BikeSessionCrypto.buildProtectedWrite(
          sessionKey: _sessionKey!,
          counter: cnt,
          characteristicUuid: uuid,
          data: data,
        );
        await _writeCharSmart(c, frame, timeout: const Duration(milliseconds: 2000));
        _writeCounter++;
        BleLogger.instance.event('setting_write', {
          'char': uuid,
          'label': label,
          'data': String.fromCharCodes(data),
          'counter': cnt,
        });

        if (verifyRead) {
          // Đọc lại verify — firmware parse xong mới trả giá trị mới (đợi ~60ms)
          await Future.delayed(const Duration(milliseconds: 60));
          String newHex = '';
          try {
            final re = await c.read().timeout(
              const Duration(milliseconds: 800),
              onTimeout: () => Uint8List(0),
            );
            final dec = (re.length >= 4)
                ? BikeSessionCrypto.decryptProtectedRead(
                    sessionKey: _sessionKey!,
                    characteristicUuid: uuid,
                    response: re,
                    expectedLength: expectedLengthForUuid(uuid),
                  )
                : Uint8List(0);
            newHex = dec.isEmpty ? '' : BleLogger.hex(dec, maxBytes: 16);
            BleLogger.instance.event('setting_verify_read', {
              'char': uuid,
              'label': label,
              'hex': BleLogger.hex(re, maxBytes: 48),
              'dec_hex': dec.isEmpty ? '' : BleLogger.hex(dec, maxBytes: 48),
              'new': newHex,
            });
          } catch (e) {
            // Verify read lỗi trên iOS không được coi là ghi thất bại nếu write đã thành công
            BleLogger.instance.event('setting_verify_read_err', {
              'char': uuid, 'label': label, 'error': '$e',
            });
          }
          final tail = newHex.isNotEmpty ? ' — xe xác nhận: $newHex' : '';
          return 'Đã ghi $label xuống xe (${String.fromCharCodes(data)})$tail';
        }

        return 'Đã ghi $label xuống xe (${String.fromCharCodes(data)})';
      } catch (e) {
        BleLogger.instance.event('setting_write_err', {
          'char': uuid, 'label': label, 'error': '$e',
        });
        return 'Lỗi ghi $label: $e';
      }
    }, tag: 'WriteSetting_$label', isAutomation: isAutomation);
  }

  /// Xác định trạng thái khóa chống trộm hiện tại từ telemetry thực tế (ưu tiên `BikeState.lock`).
  bool _isCurrentlyImmobilizerLocked() {
    final tele = state.lastTelemetry;
    if (tele != null) {
      if (tele.state == BikeState.lock) return true;
      if (tele.state != BikeState.off) return false;
    }
    return state.isLocked;
  }

  /// KHÓA / MỞ KHÓA CHỐNG TRỘM ĐIỆN TỬ (Immobilizer — char `eec8fd7f`).
  ///
  /// QUAN TRỌNG (xác minh trên binary v1.14 & v1.15):
  /// - Handler firmware `eec8fd7f` là **PURE TOGGLE** (`toggleLockState()`, bỏ qua nội dung payload).
  /// - Không hỗ trợ dòng Weaver (`W200`, `W200B`, `W++`).
  /// - Phải kiểm tra `telemetry.state == BikeState.lock` TRƯỚC khi gửi để tránh đảo ngược trạng thái!
  Future<String> setImmobilizerLocked(
    bool lock, {
    bool isAutomation = false,
    bool rearmWalkUpAfter = false,
  }) async {
    final spd = state.lastTelemetry?.speed ?? 0.0;
    if (lock && spd > 0.5) {
      return '⚠️ CẢNH BÁO: Không thể khóa khi xe đang di chuyển (${spd.toStringAsFixed(1)} km/h)!';
    }
    if (!state.bikeModel.supportsImmobilizerLock) {
      return 'Dòng xe ${state.bikeModel.displayName} không hỗ trợ khóa chống trộm điện tử.';
    }
    if (state.phase != BlePhase.connected) {
      if (lock) {
        _walkUpConsumed = true;
        _openedByWalkUp = false;
        _walkUpOpenedAt = null;
      }
      state = state.copyWith(isLocked: lock);
      return '⚠️ Xe chưa kết nối BLE. Đã đổi trạng thái trên giao diện.';
    }

    // Vì eec8fd7f là PURE TOGGLE, tuyệt đối không gửi lại nếu xe đã ở đúng trạng thái mong muốn!
    final currentlyLocked = _isCurrentlyImmobilizerLocked();
    if (currentlyLocked == lock) {
      state = state.copyWith(isLocked: lock);
      return lock
          ? 'Xe đã đang ở trạng thái khóa an toàn.'
          : 'Xe đã ở trạng thái mở khóa sẵn sàng.';
    }

    final msg = await _writeSetting(
      Gatt.powerProtectedChar,
      [lock ? 0x31 : 0x30],
      lock ? 'khóa an toàn chống trộm' : 'mở khóa an toàn',
      isAutomation: isAutomation,
    );
    if (!msg.startsWith('Đã ghi')) {
      return msg;
    }

    final tele = state.lastTelemetry;
    if (tele != null) {
      if (lock) {
        tele.state = BikeState.lock;
      } else if (tele.state == BikeState.lock) {
        tele.state = BikeState.off;
      }
    }
    if (lock) {
      _openedByWalkUp = false;
      _walkUpOpenedAt = null;
      if (rearmWalkUpAfter) {
        _walkUpConsumed = false;
        _walkUpTriggered = false;
        _rearmFarCounter = 0;
        _walkUpRetryAfter = DateTime.now().add(const Duration(seconds: 5));
      } else {
        _walkUpConsumed = true;
      }
    }
    state = state.copyWith(isLocked: lock, lastTelemetry: tele);
    if (lock) {
      unawaited(
        _archiveCurrentTripIfMeaningful(
          endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
        ),
      );
      return '$msg\n🔒 Xe đang KHÓA AN TOÀN: cần QUẸT THẺ NFC hoặc mở khóa qua ứng dụng để tiếp tục sử dụng.';
    }
    return msg;
  }

  /// Đảo trạng thái khóa chống trộm điện tử (kiểm tra `supportsImmobilizerLock` + `BikeState.lock` trước khi gửi).
  Future<String> toggleImmobilizerLock({bool isAutomation = false}) async {
    if (!state.bikeModel.supportsImmobilizerLock) {
      return 'Dòng xe ${state.bikeModel.displayName} không hỗ trợ khóa chống trộm điện tử.';
    }
    final currentlyLocked = _isCurrentlyImmobilizerLocked();
    if (currentlyLocked) {
      return unlockBike(isAutomation: isAutomation);
    }
    return lockBike(isAutomation: isAutomation);
  }

  /// Alias tương thích ngược tới [setImmobilizerLocked].
  Future<String> setImmobilizer(
    bool lock, {
    bool isAutomation = false,
    bool rearmWalkUpAfter = false,
  }) =>
      setImmobilizerLocked(
        lock,
        isAutomation: isAutomation,
        rearmWalkUpAfter: rearmWalkUpAfter,
      );

  /// Tự tắt xe khi đỗ — '1' bật / '0' tắt.
  Future<String> setFwIdlingTurnOff(bool on) =>
      _writeSetting(Gatt.idlingTurnOffChar, [on ? 0x31 : 0x30], 'tự tắt khi đỗ');

  /// Bắt đầu đăng ký thẻ NFC mới — user quẹt thẻ vào xe trong ~10s
  /// (firmware RfidCardManager: "Adding new card...").
  Future<String> startAddNfcCard() async {
    final r = await _writeSetting(Gatt.addCardChar, [0x31], 'thêm thẻ NFC');
    return '$r\n👉 Quẹt thẻ MỚI vào đầu đọc trên xe trong ~10 giây…';
  }

  /// Tắt hẳn BMS — chỉ dùng khi đỗ lâu (nguy hiểm: phải mở ca-pô/bật lại xe).
  Future<String> turnOffBms() =>
      _writeSetting(Gatt.turnOffBmsChar, [0x31], 'tắt BMS');

  /// Factory reset cài đặt BLE của xe (firmware: "Factory reset BLE settings").
  Future<String> factoryResetBle() =>
      _writeSetting(Gatt.resetBleChar, [0x31], 'factory reset BLE');

  /// Đọc giá trị hiện tại của 1 char setting (protected-decrypt + cắt stale-tail theo expectedLength).
  Future<Uint8List> readFwSettingRaw(String uuid, String label) async {
    final empty = Uint8List(0);
    if (state.phase != BlePhase.connected ||
        _hasPendingUserCommand ||
        _authInProgress ||
        _otaInProgress) {
      return empty;
    }
    final c = _findCharacteristic(uuid);
    if (c == null) return empty;
    try {
      final raw = await _enqueueBackgroundRead(
        () => c.read().timeout(
          const Duration(milliseconds: 1200),
          onTimeout: () => Uint8List(0),
        ),
        tag: 'FwSettingRead_$label',
        timeout: const Duration(milliseconds: 1500),
      );
      if (raw == null || raw.length < 4) return empty;
      if (_sessionKey == null) return empty;
      final dec = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: _sessionKey!,
        characteristicUuid: uuid,
        response: raw,
        expectedLength: expectedLengthForUuid(uuid),
      );
      BleLogger.instance.event('setting_read', {
        'char': uuid,
        'label': label,
        'hex': BleLogger.hex(raw, maxBytes: 48),
        'dec_hex': dec.isEmpty ? '' : BleLogger.hex(dec, maxBytes: 48),
      });
      return dec;
    } catch (_) {
      return empty;
    }
  }

  /// Đồng bộ settings thật từ xe về BleState (CHỈ đọc những đặc tính đã xác minh và an toàn).
  Future<void> refreshFwSettings() async {
    if (state.phase != BlePhase.connected ||
        _sessionKey == null ||
        _hasPendingUserCommand ||
        _authInProgress ||
        _otaInProgress) {
      return;
    }
    final idling =
        await readFwSettingRaw(Gatt.idlingTurnOffChar, 'tự tắt khi đỗ');
    if (_hasPendingUserCommand) return;
    final chgDec = state.bikeModel.supportsChargingProfile
        ? await readFwSettingRaw(Gatt.chargingProfileChar, 'profile sạc')
        : const <int>[];
    if (_hasPendingUserCommand) return;
    // Chỉ đọc (read-only) trạng thái VESC Programming để cảnh báo người dùng khởi động lại xe nếu bị kẹt true.
    final vescProgDec =
        await readFwSettingRaw(Gatt.vescProgrammingChar, 'vesc programming');

    final isVescProg = vescProgDec.isNotEmpty && vescProgDec[0] == 0x01;

    int? chgProfile;
    if (chgDec.isNotEmpty && chgDec[0] >= 0 && chgDec[0] <= 2) {
      chgProfile = chgDec[0];
    }
    state = state.copyWith(
      idlingTurnOff: idling.isNotEmpty ? idling[0] == 1 : state.idlingTurnOff,
      vescProgActive: isVescProg,
      chargingProfile: chgProfile ?? state.chargingProfile,
      isLocked: state.lastTelemetry?.state == BikeState.lock
          ? true
          : state.isLocked,
    );
    BleLogger.instance.event('fw_settings_synced', {
      'idling': idling.isEmpty ? null : idling[0],
      'vesc_prog_active': isVescProg,
      'charging_profile': chgProfile,
    });
  }

  /// Đọc tên xe hiện tại từ char 88c30d2c (getName — trả cipher khi session
  /// sống, decrypt rồi decode UTF-8).
  Future<String?> readFwBikeName() async {
    final dec = await readFwSettingRaw(Gatt.fwNameChar, 'tên xe');
    if (dec.isEmpty) return null;
    return BleLogger.tryUtf8(dec)?.trim();
  }

  /// Đặt tên xe — ghi THẬT xuống flash xe qua char 88c30d2c (firmware
  /// setName: NVS 'ble-info'/'name', maxLen 20).
  Future<String> setFwBikeName(String name) async {
    final trimmed = name.trim();
    final bytes = utf8.encode(
        trimmed.length > 20 ? trimmed.substring(0, 20) : trimmed);
    final res = await _writeSetting(Gatt.fwNameChar, bytes, 'tên xe');
    final prefs = await _prefs;
    await prefs.setString(_kLastBikeName, trimmed);

    final currentId = state.activeBikeId ?? state.device?.remoteId.str;
    if (currentId != null) {
      final existing = state.savedBikes.where((b) => b.id.toLowerCase() == currentId.toLowerCase()).firstOrNull;
      if (existing != null) {
        final updated = existing.copyWith(name: trimmed);
        final list = await VehicleStorageService.instance.addOrUpdateBike(updated);
        state = state.copyWith(bikeName: trimmed, savedBikes: list);
        return res;
      }
    }

    state = state.copyWith(bikeName: trimmed);
    return res;
  }

  /// Đặt tên xe cục bộ trên ứng dụng khi chưa kết nối Bluetooth
  Future<void> setLocalBikeName(String name) async {
    final trimmed = name.trim();
    final prefs = await _prefs;
    await prefs.setString(_kLastBikeName, trimmed);

    final currentId = state.activeBikeId ?? state.device?.remoteId.str;
    if (currentId != null) {
      final existing = state.savedBikes.where((b) => b.id.toLowerCase() == currentId.toLowerCase()).firstOrNull;
      if (existing != null) {
        final updated = existing.copyWith(name: trimmed);
        final list = await VehicleStorageService.instance.addOrUpdateBike(updated);
        state = state.copyWith(bikeName: trimmed, savedBikes: list);
        return;
      }
    }

    state = state.copyWith(bikeName: trimmed);
  }

  /// Đọc trọn bộ thông tin định danh & snapshot VESC (đã qua _enqueueBackgroundRead + cắt Stale-Tail)
  /// và tự động phân giải lại `state.bikeModel` từ `4aae98e9` (`MODEL`) + `041d5a06` (`VIN`).
  Future<void> fetchVehicleDiagnostics() async {
    if (state.phase != BlePhase.connected ||
        _sessionKey == null ||
        _hasPendingUserCommand ||
        _authInProgress ||
        _otaInProgress) {
      return;
    }

    // 1. Model xe (4aae98e9)
    final modelDec = await readFwSettingRaw(Gatt.bikeModelChar, 'bike_model');
    if (_hasPendingUserCommand) return;
    final modelStr = modelDec.isEmpty ? null : BleLogger.tryUtf8(modelDec)?.trim();

    // 2. Manifest 3 boards (73d50009)
    final mfDec = await readFwSettingRaw(Gatt.boardManifestChar, 'board_manifest');
    if (_hasPendingUserCommand) return;
    final mfStr = mfDec.isEmpty ? null : BleLogger.tryUtf8(mfDec)?.trim();

    // 3. Serial khung xe (041d5a06)
    final frameVin = await readDeviceSerial();
    if (_hasPendingUserCommand) return;

    // 4. Tên xe lưu trong NVS (88c30d2c)
    final fwName = await readFwBikeName();
    if (_hasPendingUserCommand) return;

    // 5. VESC Snapshot 12B = 3 x float32 LE (35a9b4f6)
    double? vI, vV, vDuty;
    final vescDec = await readFwSettingRaw(Gatt.vescSnapshotChar, 'vesc_snapshot');
    if (vescDec.length >= 12) {
      final bd = ByteData.sublistView(vescDec, 0, 12);
      vI = bd.getFloat32(0, Endian.little);
      vV = bd.getFloat32(4, Endian.little);
      vDuty = bd.getFloat32(8, Endian.little);
    }

    final resolvedModel = BikeModel.resolve(
      modelString: modelStr ?? state.bikeModelCode,
      vinOrSerial: frameVin ?? state.frameSerial,
      deviceName: fwName ?? state.bikeName ?? _device?.platformName,
    );
    final prevSupportsCharging = state.bikeModel.supportsChargingProfile;

    state = state.copyWith(
      bikeName: (fwName != null && fwName.isNotEmpty) ? fwName : state.bikeName,
      bikeModelCode: modelStr ?? state.bikeModelCode,
      bikeModel: resolvedModel,
      boardManifest: mfStr ?? state.boardManifest,
      vescCurrent: vI ?? state.vescCurrent,
      vescVoltage: vV ?? state.vescVoltage,
      vescDutyCycle: vDuty ?? state.vescDutyCycle,
    );

    if (!prevSupportsCharging && resolvedModel.supportsChargingProfile) {
      final chgDec =
          await readFwSettingRaw(Gatt.chargingProfileChar, 'profile sạc');
      if (chgDec.isNotEmpty && chgDec[0] >= 0 && chgDec[0] <= 2) {
        state = state.copyWith(chargingProfile: chgDec[0]);
      }
    }
  }

  Future<String?> readDeviceSerial() async {
    final dev = _device;
    if (dev == null || state.phase != BlePhase.connected || _hasPendingUserCommand) return null;
    final c = _findCharacteristic(Gatt.deviceSerialChar);
    if (c == null) return null;
    try {
      final raw = await _enqueueBackgroundRead(
        () => c.read().timeout(const Duration(milliseconds: 1500)),
        tag: 'DeviceSerialRead',
        timeout: const Duration(milliseconds: 1800),
      );
      if (raw == null) return null;
      BleLogger.instance.event('device_serial_read_raw', {
        'len': raw.length,
        'hex': BleLogger.hex(raw),
      });

      String? best;

      // (a) Giải mã protected read — char này trả cipher khi session đang sống
      if (_sessionKey != null && raw.length >= 4) {
        try {
          final dec = BikeSessionCrypto.decryptProtectedRead(
            sessionKey: _sessionKey!,
            characteristicUuid: Gatt.deviceSerialChar,
            response: raw,
            expectedLength: expectedLengthForUuid(Gatt.deviceSerialChar),
          );
          if (dec.isNotEmpty) {
            BleLogger.instance.event('device_serial_read_decrypted', {
              'hex': BleLogger.hex(dec),
            });
            final s = BleLogger.tryUtf8(dec);
            if (s != null && s.trim().isNotEmpty) best = s.trim();
          }
        } catch (_) {}
      }

      // (b) Plain UTF-8 (strip control chars) — dùng khi char trả text thô
      final plain = utf8
          .decode(raw, allowMalformed: true)
          .replaceAll(RegExp(r'[\x00-\x1F\x7F-\x9F]'), '')
          .trim();
      final printable = plain.isEmpty
          ? 0.0
          : plain.runes.where((r) => r >= 32 && r <= 126).length / plain.runes.length;
      if (best == null || (plain.isNotEmpty && printable > 0.85 && plain.length >= 4)) {
        best = (printable > 0.85 && plain.isNotEmpty) ? plain : best;
      }

      BleLogger.instance.event('device_serial_read', {
        'serial': best ?? '',
        'source': (best == plain && best != null) ? 'plain' : (best != null ? 'decrypted' : 'none'),
      });
      if (best != null && best.isNotEmpty) {
        state = state.copyWith(frameSerial: best);
        return best;
      }
      return null;
    } catch (e) {
      BleLogger.instance.event('device_serial_read_err', {'error': '$e'});
      return null;
    }
  }

  /// Chuỗi Auto-Secure / Chống trộm: [tắt xe (bất kể trạng thái nếu theft)]
  /// → đợi 2s cho BMS ổn định → BẬT KHÓA AN TOÀN (ARM eec8fd7f).
  /// Đây là NGOẠI LỆ duy nhất được tắt nguồn khi đang chạy (theo cấu hình chủ xe).
  Future<void> _runAutoSecureSequence({
    required bool theft,
    required double speed,
    required double rssi,
    bool idleTimeout = false,
  }) async {
    _autoSecureBusy = true;
    try {
      if (idleTimeout) {
        BleLogger.instance.event('walk_up_idle_timeout_90s', {
          'rssi': rssi,
          'speed': speed,
          'bike_on': state.lastTelemetry?.isBikeOn,
        });
      } else {
        BleLogger.instance.event(
            theft ? 'anti_theft_triggered' : 'auto_secure_triggered',
            {'rssi': rssi, 'speed': speed, 'bike_on': state.lastTelemetry?.isBikeOn});
      }
      // 1. Tắt nguồn
      if (state.lastTelemetry?.isBikeOn == true) {
        try {
          if (theft && speed > 0.5) {
            // Chống trộm khi đang chạy: bypass guard tốc độ (lựa chọn chủ xe),
            // gửi thẳng chuỗi tắt nguồn.
            await _forceSendPowerOff();
          } else {
            await turnOffBike(isAutomation: true);
          }
        } catch (e) {
          BleLogger.instance.event('auto_secure_power_off_err', {'error': '$e'});
          return; // không ARM nếu không tắt được — tránh khóa khi xe đang cấp nguồn
        }
        await Future.delayed(const Duration(seconds: 2));
      }
      // 2. Bật khóa an toàn (nếu model hỗ trợ)
      if (!state.bikeModel.supportsImmobilizerLock) {
        _hasBeenNearBike = false;
        state = state.copyWith(
          message: theft
              ? '🚨 CHỐNG TRỘM: thiết bị ở cách xa — xe đã TẮT.'
              : (idleTimeout
                  ? '🔒 Xe đã tự TẮT sau 90 giây chờ không di chuyển.'
                  : '🔒 Xe đã TẮT (bạn đã rời xa xe).'),
        );
        return;
      }
      final lockMsg = await setImmobilizer(
        true,
        isAutomation: true,
        rearmWalkUpAfter: !idleTimeout,
      );
      if (!lockMsg.startsWith('Đã ghi')) {
        BleLogger.instance.event('auto_secure_lock_err', {'msg': lockMsg});
        return;
      }
      _hasBeenNearBike = false;
      state = state.copyWith(
        message: theft
            ? '🚨 CHỐNG TRỘM: thiết bị ở cách xa — xe đã TẮT và KHÓA AN TOÀN.'
            : (idleTimeout
                ? '🔒 Xe đã tự TẮT & KHÓA AN TOÀN sau 90 giây chờ không di chuyển.'
                : '🔒 Xe đã TẮT và TỰ KHÓA AN TOÀN (bạn đã rời xa xe).'),
      );
    } finally {
      _autoSecureBusy = false;
    }
  }

  /// Tìm cổng BẬT/TẮT NGUỒN THẬT (`7f13fe5c` — Protected Write: `'1'` = Bật nguồn, `'0'` = Tắt nguồn).
  /// Tìm chính xác theo UUID `Gatt.powerOnOffChar` (KHÔNG fallback sang characteristic kế tiếp).
  BluetoothCharacteristic? _findPowerCmdChar() =>
      _findCharacteristic(Gatt.powerOnOffChar);

  /// Tắt nguồn KHÔNG qua guard tốc độ — chỉ dùng cho luồng chống trộm.
  Future<void> _forceSendPowerOff() async {
    final pwrChar = _findPowerCmdChar();
    if (pwrChar != null && _sessionKey != null) {
      await _enqueueUserCommand(() async {
        final cnt = _writeCounter;
        final frame = BikeSessionCrypto.buildProtectedWrite(
          sessionKey: _sessionKey!,
          counter: cnt,
          characteristicUuid: pwrChar.uuid.str128,
          data: '0'.codeUnits,
        );
        await _writeCharSmart(pwrChar, frame, timeout: const Duration(milliseconds: 2000));
        _writeCounter++;
      }, tag: 'ForcePowerOff', isAutomation: true);
      BleLogger.instance.event('power_command', {
        'target': 'powerOnOffChar (7f13fe5c)',
        'val': '0',
        'note': 'anti-theft force',
      });
      unawaited(
        _archiveCurrentTripIfMeaningful(
          endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
        ),
      );
    }
  }

  Duration _keepAwakeBackoffDuration() {
    if (_keepAwakeFailStreak <= 0) return const Duration(seconds: 4);
    if (_keepAwakeFailStreak == 1) return const Duration(seconds: 8);
    return const Duration(seconds: 15);
  }

  /// Walk-up: tự MỞ khóa an toàn & tùy chọn BẬT XE SẴN khi user tới gần
  /// Kiểm tra chặt chẽ status thực tế của xe để không bao giờ gửi nhầm lệnh làm tắt xe đang mở.
  Future<void> _runWalkUpUnlockAndPower(
    double rssi, {
    DateTime? now,
    bool fromKeepAwake = false,
  }) async {
    if (_walkUpBusy) return;
    _walkUpBusy = true;
    final refNow = now ?? DateTime.now();
    try {
      final tele = state.lastTelemetry;
      if (tele == null) return;

      final isLocked = state.isLocked || tele.state == BikeState.lock;
      final isBikeOn = tele.isBikeOn;
      final wantPower = state.walkUpAutoPowerOn || state.walkUpKeepAwake;

      BleLogger.instance.event('walk_up_triggered', {
        'rssi': rssi,
        'auto_power': wantPower,
        'keep_awake': state.walkUpKeepAwake,
        'from_keep_awake': fromKeepAwake,
        'is_locked': isLocked,
        'is_bike_on': isBikeOn,
      });

      var unlockedNow = false;
      var powerOnNow = false;

      // 1. Chỉ mở khóa bánh nếu xe ĐANG KHÓA AN TOÀN
      if (isLocked) {
        final unlockMsg = await unlockBike(isAutomation: true);
        final unlockOk = unlockMsg.startsWith('Đã ghi') ||
            unlockMsg.contains('mở khóa sẵn sàng');
        if (!unlockOk) {
          _walkUpConsumed = false;
          _openedByWalkUp = false;
          _walkUpOpenedAt = null;
          _walkUpRetryAfter = refNow.add(const Duration(seconds: 3));
          BleLogger.instance.event('walk_up_unlock_failed', {'msg': unlockMsg});
          return;
        }
        unlockedNow = true;
        _openedByWalkUp = true;
        _hasEnteredDriveInSession = false;
        _walkUpOpenedAt = state.walkUpKeepAwake ? null : (_walkUpOpenedAt ?? refNow);
        await Future.delayed(const Duration(milliseconds: 350));
      }

      // 2. Gửi lệnh bật xe nếu user bật Tự bật nguồn hoặc Giữ nguồn khi ở gần và xe ĐANG TẮT
      // Tuyệt đối không gửi lệnh bật xe nếu xe đã đang bật (tránh toggling làm tắt xe)
      if (wantPower && !isBikeOn) {
        final currentlyOn = state.lastTelemetry?.isBikeOn == true;
        if (!currentlyOn) {
          if (state.walkUpKeepAwake || fromKeepAwake) {
            _keepAwakeLastAttemptAt = refNow;
            _keepAwakeRetryAfter = refNow.add(_keepAwakeBackoffDuration());
            _keepAwakeFailStreak++;
          }
          await turnOnBike(isAutomation: true);
          powerOnNow = true;
          _wasBikeOnForKeepAwake = true;
          _keepAwakeOnSince = refNow;
        }
      }

      if (powerOnNow || isBikeOn) {
        _wasBikeOnForKeepAwake = true;
        _keepAwakeOnSince ??= refNow;
      }

      _walkUpConsumed = true;
      _openedByWalkUp = true;
      _hasEnteredDriveInSession = false;
      _walkUpOpenedAt = state.walkUpKeepAwake ? null : (_walkUpOpenedAt ?? refNow);

      if (fromKeepAwake && powerOnNow) {
        BleLogger.instance.event('walk_up_keep_awake_reopen', {
          'rssi': rssi,
          'fail_streak': _keepAwakeFailStreak,
        });
        state = state.copyWith(
          message: '🔴 Giữ nguồn khi ở gần: Đã tự bật lại xe!',
        );
      } else if (powerOnNow) {
        state = state.copyWith(
          message: '⚡ Đã tự MỞ KHÓA & BẬT ĐÈN TAPLO XE — Sẵn sàng khởi hành!',
        );
      } else if (unlockedNow) {
        state = state.copyWith(
          message: '🔓 Đã tự MỞ KHÓA BÁNH XE khi lại gần!',
        );
      } else if (isBikeOn) {
        state = state.copyWith(
          message: '✅ Xe đang mở sẵn — Sẵn sàng khởi hành!',
        );
      }
    } catch (e) {
      _walkUpConsumed = false;
      _walkUpRetryAfter = refNow.add(const Duration(seconds: 3));
      BleLogger.instance.event('walk_up_err', {'error': '$e'});
    } finally {
      _walkUpBusy = false;
    }
  }

  Future<void> setAutoLockWalkAway(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kAutoLockWalkAway, val);
    state = state.copyWith(autoLockWalkAway: val);
  }

  Future<void> setWalkUpUnlock(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kWalkUpUnlock, val);
    state = state.copyWith(walkUpUnlock: val);
  }

  /// Bật/tắt tính năng phụ: Tự động khởi động nguồn xe sẵn khi bước lại gần
  Future<void> setWalkUpAutoPowerOn(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kWalkUpAutoPowerOn, val);
    state = state.copyWith(walkUpAutoPowerOn: val);
    BleLogger.instance.event('walk_up_auto_power_changed', {'enabled': val});
  }

  /// Bật/tắt tùy chọn đỏ: Giữ xe luôn bật khi ở gần (tắt tay hay tự tắt do chân chống vẫn tự bật lại)
  Future<void> setWalkUpKeepAwake(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kWalkUpKeepAwake, val);
    state = state.copyWith(walkUpKeepAwake: val);
    BleLogger.instance.event('walk_up_keep_awake_changed', {'enabled': val});
    if (val &&
        state.phase == BlePhase.connected &&
        state.isAuthorized &&
        _rssiTracker.smoothedRssi != null) {
      _keepAwakeRetryAfter = null;
      _keepAwakeFailStreak = 0;
      _checkAutoLockAndAlert();
    }
  }

  /// Tùy chỉnh mức sóng RSSI kích hoạt khi đến gần (-45.0 .. -72.0 dBm)
  Future<void> setWalkUpRssiThreshold(double val) async {
    final prefs = await _prefs;
    await prefs.setDouble(_kWalkUpRssiThreshold, val);
    state = state.copyWith(walkUpRssiThreshold: val);
    BleLogger.instance.event('walk_up_rssi_threshold_changed', {'threshold': val});
  }

  /// Tùy chỉnh mức sóng RSSI kích hoạt khi rời xa (-68.0 .. -95.0 dBm)
  /// Bật/tắt tính năng tự động quét & kết nối lại với xe
  Future<void> setAutoReconnect(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kAutoReconnect, val);
    state = state.copyWith(autoReconnect: val);
    if (!val) {
      _cancelReconnect();
    }
  }

  /// Bật/tắt chế độ quét liên tục không giới hạn số lần
  Future<void> setContinuousScan(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kContinuousScan, val);
    state = state.copyWith(continuousScan: val);
  }

  /// Tùy chỉnh số lần quét/kết nối lại tối đa (3, 5, 10, 15)
  Future<void> setReconnectMaxAttempts(int val) async {
    final prefs = await _prefs;
    await prefs.setInt(_kReconnectMaxAttempts, val);
    state = state.copyWith(reconnectMaxAttempts: val);
  }

  /// Tùy chỉnh chu kỳ quét / thời gian giữa các lần thử lại (3s, 5s, 10s, 20s)
  Future<void> setReconnectIntervalSeconds(int val) async {
    final prefs = await _prefs;
    await prefs.setInt(_kReconnectIntervalSeconds, val);
    state = state.copyWith(reconnectIntervalSeconds: val);
  }

  Future<void> setAutoLockRssiThreshold(double val) async {
    final prefs = await _prefs;
    await prefs.setDouble(_kAutoLockRssiThreshold, val);
    int distIndex = 1;
    if (val >= -78.0) {
      distIndex = 0;
    } else if (val <= -88.0) {
      distIndex = 2;
    }
    await prefs.setInt(_kAutoLockDistance, distIndex);
    state = state.copyWith(
      autoLockRssiThreshold: val,
      autoLockDistance: distIndex,
    );
    BleLogger.instance.event('auto_lock_rssi_threshold_changed', {'threshold': val});
  }

  Future<void> setAntiTheft5m(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kAntiTheft5m, val);
    state = state.copyWith(antiTheft5m: val);
  }

  Future<void> setAntiForgetAlert(bool val) async {
    final prefs = await _prefs;
    await prefs.setBool(_kAntiForgetAlert, val);
    state = state.copyWith(antiForgetAlert: val);
  }

  Future<void> setAutoLockDistance(int val) async {
    final prefs = await _prefs;
    await prefs.setInt(_kAutoLockDistance, val);
    final lockThresholds = defaultAutoLockThresholds();
    final rssi = lockThresholds[val.clamp(0, 2)];
    await prefs.setDouble(_kAutoLockRssiThreshold, rssi);
    state = state.copyWith(
      autoLockDistance: val,
      autoLockRssiThreshold: rssi,
    );
  }

  Future<void> setAntiForgetDistance(int val) async {
    final prefs = await _prefs;
    await prefs.setInt(_kAntiForgetDistance, val);
    state = state.copyWith(antiForgetDistance: val);
  }

  Future<void> resetTrip() async {
    await _archiveCurrentTripIfMeaningful();
    TripGpsTracker.instance.stopTracking();
    TripGpsTracker.instance.clear();
    _tripSession.reset();
    _resetTripRuntimeMetadata();
    state = state.copyWith(
      trip: TripData(powerKw: state.trip.powerKw),
    );
  }

  Stream<BikeTelemetry> get telemetry => _telemetry.stream;

  BluetoothDevice? get _device => state.device;

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  // ------------------------------------------------------------------
  // Kết nối
  // ------------------------------------------------------------------

  Future<void> connect(BluetoothDevice device, {String? name}) async {
    if (state.phase == BlePhase.connected &&
        state.isAuthorized &&
        state.device?.remoteId == device.remoteId) {
      return;
    }
    final isSameBike = _device?.remoteId == device.remoteId ||
        (state.activeBikeId != null &&
            state.activeBikeId!.toLowerCase() == device.remoteId.str.toLowerCase());
    if (!isSameBike && _tripSession.hasActiveRide) {
      await _archiveCurrentTripIfMeaningful(
        endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
      );
    }
    _manualDisconnect = false;
    _writeCounter = 0;
    _dashboardFailStreak = 0;
    _resetProximitySession();
    _cancelReconnect();
    await _waitForEstablishIdle();
    final resolvedModel = BikeModel.resolve(
      deviceName: name ?? (device.platformName.isNotEmpty ? device.platformName : device.advName),
      modelString: state.bikeModelCode,
    );
    state = state.forNewConnection(
      device: device,
      bikeName: name,
      bikeModel: resolvedModel,
      trip: (isSameBike && _tripSession.hasActiveRide) ? state.trip : null,
    );
    unawaited(ForegroundService.start(
      title: 'Dat Bike',
      text: 'Đang kết nối với ${name ?? device.platformName}...',
    ));
    await BleLogger.instance.startSession();
    BleLogger.instance.event('connect_start', {
      'device_id': device.remoteId.str,
      'name': name ?? device.platformName,
    });
    // Health-check storage trước khi vào BLE: shared_preferences hỏng (vd
    // NoSuchMethodError getAll khi cài đè APK bẩn) sẽ nổ ngay trong handshake
    // khi đọc password đã lưu — phải báo đúng bệnh thay vì "kết nối xe thất bại".
    try {
      await _prefs;
    } catch (e, st) {
      BleLogger.instance.event('prefs_broken', {'error': '$e'});
      await BleLogger.logAppError('prefs_connect', e, st);
      state = state.copyWith(
        phase: BlePhase.disconnected,
        message: 'Lỗi bộ nhớ app (shared_preferences): $e\n'
            '→ Gỡ app rồi cài lại APK mới.',
      );
      unawaited(ForegroundService.stop());
      throw Exception(
          'Lỗi bộ nhớ app (shared_preferences) — gỡ app và cài lại APK mới. '
          'Chi tiết: $e');
    }
    // Auth bị từ chối sau kill-app: xe giữ session-lock một khoảng ngắn
    // (quan sát thực tế: còn khoá ở +10s, mở ở +35s). DÒ DẦY mỗi 3s (15 vòng
    // ≈ 45s) để vào ngay khoảnh khắc xe mở khoá — app gốc cũng chỉ nhanh vì
    // nối lại liên tục.
    var recovered = false;
    for (var cycle = 1; cycle <= 3 && !recovered; cycle++) {
      if (cycle > 1) {
        state = state.copyWith(
          phase: BlePhase.reconnecting,
          message: 'Xe giữ khoá phiên sau lần kết nối bị đứt — đang thử lại '
              '($cycle/3, mỗi 3s)...',
        );
        BleLogger.instance
            .event('auth_recovery_wait', {'cycle': cycle, 'delay_s': 3});
        _manualDisconnect = true; // chặn reconnect scheduler đua
        _recoveryDisconnect = true; // giữ logger sống
        try {
          await device.disconnect();
        } catch (_) {}
        await Future.delayed(const Duration(seconds: 3));
        _recoveryDisconnect = false;
        _manualDisconnect = false;
      }
      var ok = false;
      try {
        ok = await _establish(device);
      } catch (e) {
        BleLogger.instance.event('establish_err', {'cycle': cycle, 'error': '$e'});
        ok = false;
      }
      if (ok && state.isAuthorized) {
        await _saveLastBike(device, name);
        _watchConnection(device);
        state = state.copyWith(phase: BlePhase.connected, isAuthorized: true, message: null);
        unawaited(ForegroundService.start(
          title: 'Dat Bike: ${state.bikeName ?? device.platformName}',
          text: 'Đã kết nối Bluetooth — Sẵn sàng điều khiển',
        ));
        _failStreak = 0;
        recovered = true;
      }
    }
    if (recovered) return;
    final err = state.message ?? 'Không thể xác thực phiên xe sau 3 chu kỳ thử lại';
    BleLogger.instance.event('connect_failed', {'error': err});
    state = state.copyWith(
      phase: BlePhase.disconnected,
      message: 'Kết nối thất bại: $err',
    );
    unawaited(ForegroundService.stop());
    throw Exception(err);
  }

  Future<bool> _establish(
    BluetoothDevice device, {
    bool isBackgroundReconnect = false,
  }) async {
    // Auto-connect khi mở app (tryRestoreLastBike) và reconnect scheduler đi
    // THẲNG vào _establish, không qua connect() — nếu không tự mở session log
    // thì toàn bộ event của phiên tự động kết nối bị mất (sink null, event()
    // bỏ lặng lẽ). Chỉ mở khi chưa có session để không đẻ file mỗi lần retry.
    if (!BleLogger.instance.active) {
      await BleLogger.instance.startSession();
      BleLogger.instance.event('auto_session_start', {
        'device_id': device.remoteId.str,
        'name': device.platformName,
      });
    }
    // Mutex: nếu một handshake đang chạy (recovery loop đua với reconnect
    // scheduler…), không chạy chồng — log 19:02 cho thấy 2 flow song song
    // đăng ký 2 password khác nhau làm session key loạn hoàn toàn.
    if (_establishBusy) {
      BleLogger.instance.event('establish_skipped', {'reason': 'busy'});
      return state.isAuthorized;
    }
    _establishBusy = true;
    try {
      return await _establishInner(device, isBackgroundReconnect: isBackgroundReconnect);
    } finally {
      _establishBusy = false;
    }
  }

  /// Chờ ngắn tối đa 600ms để luồng `_establish` cũ thoát sạch `finally` sau khi vừa hủy passive-connect.
  Future<void> _waitForEstablishIdle() async {
    var waited = 0;
    while (_establishBusy && waited < 600) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      waited += 50;
    }
  }

  /// Giới hạn số lần gọi `startScan` trên Android trong cửa sổ 30 giây (tối đa 3 lần)
  /// để tránh chạm ngưỡng Android Scan Throttle (5 lần / 30 giây bị OS chặn ngầm).
  @visibleForTesting
  bool tryReserveAndroidScanSlot({DateTime? now}) {
    final t = now ?? DateTime.now();
    _recentAndroidScanStarts.removeWhere(
      (ts) => t.difference(ts) >= _androidScanThrottleWindow,
    );
    if (_recentAndroidScanStarts.length >= _maxAndroidScansPer30s) {
      return false;
    }
    _recentAndroidScanStarts.add(t);
    return true;
  }

  /// Hủy ngay tiến trình chờ `autoConnect: true` trên Android để giải phóng GATT handle
  /// và tránh xung đột khi người dùng ngắt kết nối hoặc mở màn hình Quét thủ công.
  void _cancelPassiveConnect() {
    final c = _passiveConnectCancel;
    _passiveConnectCancel = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    final dev = _passiveConnectDevice;
    _passiveConnectDevice = null;
    if (dev != null) {
      unawaited(
        dev.disconnect(queue: false, androidDelay: 500).catchError((_) {}),
      );
    }
  }

  /// Chờ kết nối thụ động bằng `autoConnect: true` của Android Bluetooth stack.
  /// - Không tốn hạn mức scan 5 lần/30s của Android.
  /// - Bắt dính xe ngay mili-giây đầu tiên xe bật quảng bá / vào tầm phủ sóng.
  /// - Luôn giải phóng GATT handle bằng `disconnect(queue: false)` nếu timeout hoặc bị hủy.
  Future<void> _connectAndroidPassiveAutoConnect(
    BluetoothDevice device, {
    required Duration window,
    required bool isBonded,
    required bool isBackgroundReconnect,
  }) async {
    if (device.isConnected) return;
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
      throw Exception('Bluetooth đang tắt');
    }
    _cancelPassiveConnect();
    final cancelCompleter = Completer<void>();
    _passiveConnectCancel = cancelCompleter;
    _passiveConnectDevice = device;

    BleLogger.instance.event('connect_passive_autoconnect_start', {
      'device_id': device.remoteId.str,
      'window_s': window.inSeconds,
      'bonded': isBonded,
      'background': isBackgroundReconnect,
    });

    StreamSubscription<BluetoothConnectionState>? stateSub;
    final connectedCompleter = Completer<void>();
    try {
      stateSub = device.connectionState.listen((s) {
        if (s == BluetoothConnectionState.connected &&
            !connectedCompleter.isCompleted) {
          connectedCompleter.complete();
        }
      });

      // Bắt buộc mtu: null khi autoConnect: true theo yêu cầu của flutter_blue_plus;
      // _establishInner sẽ gọi requestMtu(517) ngay sau khi kết nối thành công.
      await device.connect(
        license: License.nonprofit,
        mtu: null,
        autoConnect: true,
      );

      if (device.isConnected) {
        BleLogger.instance.event('connect_passive_autoconnect_hit', {
          'device_id': device.remoteId.str,
          'immediate': true,
        });
        return;
      }

      var cancelled = false;
      final winner = await Future.any<String>([
        connectedCompleter.future.then((_) => 'connected'),
        cancelCompleter.future.then((_) {
          cancelled = true;
          return 'cancelled';
        }),
        Future<String>.delayed(window, () => 'timeout'),
      ]);

      if (winner == 'connected' || device.isConnected) {
        BleLogger.instance.event('connect_passive_autoconnect_hit', {
          'device_id': device.remoteId.str,
          'immediate': false,
        });
        return;
      }

      try {
        await device.disconnect(queue: false, androidDelay: 500);
      } catch (_) {}

      if (cancelled) {
        throw Exception('Đã hủy chờ kết nối tự động');
      }
      throw TimeoutException(
        'Không tìm thấy tín hiệu xe sau ${window.inSeconds}s chờ kết nối thụ động',
      );
    } catch (e) {
      if (!device.isConnected) {
        try {
          await device.disconnect(queue: false, androidDelay: 500);
        } catch (_) {}
      }
      rethrow;
    } finally {
      await stateSub?.cancel();
      if (identical(_passiveConnectCancel, cancelCompleter)) {
        _passiveConnectCancel = null;
      }
      if (identical(_passiveConnectDevice, device)) {
        _passiveConnectDevice = null;
      }
    }
  }

  Future<BluetoothDevice> _connectWithCachePrime(
    BluetoothDevice device, {
    Duration timeout = const Duration(seconds: 12),
    bool isBackgroundReconnect = false,
  }) async {
    final gen = _connectGeneration;
    void checkCancelled() {
      if (gen != _connectGeneration || _manualDisconnect) {
        throw Exception('Đã hủy tiến trình kết nối cũ');
      }
    }

    BluetoothDevice targetDevice = device;
    final targetIdLower = device.remoteId.str.toLowerCase();
    var isBonded = false;
    var isSystemConnected = false;
    var systemDevicesCount = 0;

    // 0. Chờ Bluetooth adapter ON trước khi tra thiết bị hệ thống / scan / connect
    try {
      var curAdapter = FlutterBluePlus.adapterStateNow;
      if (curAdapter != BluetoothAdapterState.on) {
        curAdapter = await FlutterBluePlus.adapterState
            .where((s) => s == BluetoothAdapterState.on)
            .first
            .timeout(const Duration(seconds: 6));
      }
    } catch (_) {
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        throw Exception('Bluetooth đang tắt');
      }
    }
    checkCancelled();

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        final sys = await FlutterBluePlus.systemDevices([
          Guid(Gatt.dashboardService),
          Guid(Gatt.authService),
          Guid(Gatt.infoService),
        ]);
        systemDevicesCount = sys.length;
        final sysMatch = sys
            .where((d) => d.remoteId.str.toLowerCase() == targetIdLower)
            .firstOrNull;
        if (sysMatch != null) {
          targetDevice = sysMatch;
          isSystemConnected = true;
        }
      } catch (_) {}
    } else if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      // Trên Android: kiểm tra CẢ systemDevices (xe đang nối ở cấp OS bởi app khác / GATT còn sống ->
      // xe sẽ NGỪNG quảng bá!) LẪN bondedDevices!
      try {
        final sys = await FlutterBluePlus.systemDevices(const []);
        systemDevicesCount = sys.length;
        final sysMatch = sys
            .where((d) => d.remoteId.str.toLowerCase() == targetIdLower)
            .firstOrNull;
        if (sysMatch != null) {
          targetDevice = sysMatch;
          isSystemConnected = true;
          BleLogger.instance.event('system_device_match', {
            'device_id': sysMatch.remoteId.str,
            'platform_name': sysMatch.platformName,
          });
        }
      } catch (_) {}
      try {
        final bonded = await FlutterBluePlus.bondedDevices;
        final bondedMatch = bonded
            .where((d) => d.remoteId.str.toLowerCase() == targetIdLower)
            .firstOrNull;
        if (bondedMatch != null) {
          if (!isSystemConnected) targetDevice = bondedMatch;
          isBonded = true;
        }
      } catch (_) {}
    }

    // 1. Kiểm tra nếu thiết bị đã được kết nối ở cấp độ app hoặc OS
    final alreadyConnected = FlutterBluePlus.connectedDevices
        .where((d) => d.remoteId.str.toLowerCase() == targetIdLower)
        .firstOrNull;
    if (alreadyConnected != null) {
      targetDevice = alreadyConnected;
      if (targetDevice.isConnected) return targetDevice;
      try {
        await targetDevice.connect(
          license: License.nonprofit,
          timeout: const Duration(seconds: 5),
          autoConnect: false,
        );
        return targetDevice;
      } catch (_) {}
    }

    // Nếu Android báo thiết bị ĐANG kết nối ở cấp hệ thống (systemDevices): gắn thẳng không cần scan!
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android && isSystemConnected) {
      try {
        await targetDevice.connect(
          license: License.nonprofit,
          timeout: const Duration(seconds: 8),
          mtu: Gatt.androidMtu,
          autoConnect: false,
        );
        return targetDevice;
      } catch (e) {
        BleLogger.instance.event('system_device_connect_err', {
          'device_id': targetDevice.remoteId.str,
          'error': '$e',
        });
      }
    }

    // 2. Chiến lược lai (Hybrid) cho Android:
    //    - Pha A: Quét chủ động 3.5s có ScanFilter (OR giữa remoteId + Dat Bike Auth/Info Service UUIDs)
    //      trên 1M Legacy PHY. Bắt buộc có ScanFilter để Android 8.1+ KHÔNG chặn scan khi tắt màn hình
    //      và vẫn nhận diện được xe nếu đổi MAC (RPA).
    //    - Pha B: Nếu scan miss -> THỬ KẾT NỐI TRỰC TIẾP NGẮN (autoConnect: false, 7s) trước
    //      (cực quan trọng sau khi tắt/mở lại Bluetooth trên Samsung/Xiaomi/OPPO vì bảng whitelist
    //      của autoConnect: true bị xóa sạch sau khi reset adapter!).
    //    - Pha C: Nếu kết nối trực tiếp vẫn timeout -> chuyển sang Android passive autoConnect: true (18s).
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      checkCancelled();
      BluetoothDevice? scannedDevice;
      int? scannedRssi;
      final seenDeviceIds = <String>{};
      final datBikeSeen = <Map<String, Object?>>[];

      if (!FlutterBluePlus.isScanningNow && tryReserveAndroidScanSlot()) {
        StreamSubscription<List<ScanResult>>? scanSub;
        try {
          final completer = Completer<ScanResult?>();
          scanSub = FlutterBluePlus.scanResults.listen((results) {
            for (final r in results) {
              final rId = r.device.remoteId.str.toLowerCase();
              seenDeviceIds.add(rId);
              final hasDatBikeUuid = r.advertisementData.serviceUuids.any((u) {
                final s = u.str128.toLowerCase();
                return s == Gatt.authService || s == Gatt.infoService;
              });
              if (rId == targetIdLower) {
                if (!completer.isCompleted) {
                  completer.complete(r);
                }
                break;
              } else if (hasDatBikeUuid && datBikeSeen.length < 3) {
                datBikeSeen.add({
                  'id': r.device.remoteId.str,
                  'name': r.advertisementData.advName,
                  'rssi': r.rssi,
                });
              }
            }
          });
          final sdkInt = BlePermissions.detectAndroidSdkInt();
          await FlutterBluePlus.startScan(
            withRemoteIds: [targetDevice.remoteId.str],
            withServices: [
              Guid(Gatt.authService),
              Guid(Gatt.infoService),
            ],
            timeout: const Duration(milliseconds: 3500),
            androidScanMode: AndroidScanMode.lowLatency,
            androidLegacy: true,
            androidCheckLocationServices: sdkInt != null && sdkInt < 31,
          );
          final hit = await completer.future.timeout(
            const Duration(milliseconds: 3500),
            onTimeout: () => null,
          );
          if (hit != null) {
            scannedDevice = hit.device;
            scannedRssi = hit.rssi;
            BleLogger.instance.event('cache_prime_scan_hit', {
              'device_id': hit.device.remoteId.str,
              'rssi': scannedRssi,
              'adv_name': hit.advertisementData.advName,
              'seen_total': seenDeviceIds.length,
            });
          } else {
            BleLogger.instance.event('cache_prime_scan_miss', {
              'device_id': targetDevice.remoteId.str,
              'bonded': isBonded,
              'seen_total': seenDeviceIds.length,
              'sys_count': systemDevicesCount,
              if (datBikeSeen.isNotEmpty) 'other_datbike_seen': datBikeSeen,
            });
          }
        } catch (e) {
          BleLogger.instance.event('cache_prime_scan_err', {'error': '$e'});
        } finally {
          await scanSub?.cancel();
          if (FlutterBluePlus.isScanningNow) {
            try {
              await FlutterBluePlus.stopScan();
            } catch (_) {}
          }
          // Chờ HCI controller kết thúc hẳn stopLeScan trước khi gọi connectGatt
          await Future<void>.delayed(_androidPostScanSettle);
        }
      }
      checkCancelled();

      if (scannedDevice != null) {
        final directDev = scannedDevice;
        try {
          await directDev.connect(
            license: License.nonprofit,
            timeout: timeout,
            mtu: Gatt.androidMtu,
            autoConnect: false,
          );
          return directDev;
        } catch (e) {
          checkCancelled();
          if (!isBackgroundReconnect) rethrow;
          BleLogger.instance.event('direct_connect_fallback_passive', {
            'device_id': directDev.remoteId.str,
            'error': '$e',
          });
        }
      }

      // Pha B: Khi scan không thấy (đặc biệt sau khi tắt/bật lại Bluetooth khiến BLE cache/whitelist
      // bị xóa trắng) — thử 1 nhịp kết nối trực tiếp ngắn (7s, autoConnect: false) để đánh thức
      // Android controller trước khi rơi xuống chờ thụ động.
      checkCancelled();
      BleLogger.instance.event('connect_direct_probe_start', {
        'device_id': targetDevice.remoteId.str,
        'bonded': isBonded,
        'timeout_s': 7,
      });
      try {
        await targetDevice.connect(
          license: License.nonprofit,
          timeout: const Duration(seconds: 7),
          mtu: Gatt.androidMtu,
          autoConnect: false,
        );
        BleLogger.instance.event('connect_direct_probe_hit', {
          'device_id': targetDevice.remoteId.str,
        });
        return targetDevice;
      } catch (e) {
        checkCancelled();
        BleLogger.instance.event('connect_direct_probe_miss', {
          'device_id': targetDevice.remoteId.str,
          'error': '$e',
        });
        // Đợi ngắn cho FBP hoàn tất cancel-disconnect sau timeout trước khi mở passive autoConnect
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }

      // Pha C: Chờ thụ động bằng autoConnect: true (18s) để bắt ngay khi xe bật quảng bá trở lại
      checkCancelled();
      await _connectAndroidPassiveAutoConnect(
        targetDevice,
        window: isBackgroundReconnect
            ? const Duration(seconds: 18)
            : const Duration(seconds: 12),
        isBonded: isBonded,
        isBackgroundReconnect: isBackgroundReconnect,
      );
      return targetDevice;
    }

    // 4. Đường kết nối trực tiếp (iOS / fallback)
    final effectiveTimeout = (!kIsWeb &&
            defaultTargetPlatform == TargetPlatform.iOS &&
            isBackgroundReconnect)
        ? const Duration(seconds: 25)
        : timeout;

    try {
      await targetDevice.connect(
        license: License.nonprofit,
        timeout: effectiveTimeout,
        autoConnect: false,
      );
      return targetDevice;
    } catch (e) {
      final isIosMissingPeripheral = !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.iOS &&
          e.toString().toLowerCase().contains('peripheral not found');
      if (!isIosMissingPeripheral) {
        try {
          await targetDevice.disconnect(queue: false, androidDelay: 0);
        } catch (_) {}
        rethrow;
      }

      // CoreBluetooth đã xóa cache peripheral sau thời gian dài ngắt kết nối:
      // quét nhanh theo remoteId để đăng ký lại peripheral trước khi kết nối.
      BluetoothDevice matchedDevice = targetDevice;
      StreamSubscription? scanSub;
      try {
        final completer = Completer<BluetoothDevice?>();
        scanSub = FlutterBluePlus.scanResults.listen((results) {
          for (final r in results) {
            if (r.device.remoteId.str.toLowerCase() == targetIdLower) {
              if (!completer.isCompleted) completer.complete(r.device);
              try {
                FlutterBluePlus.stopScan();
              } catch (_) {}
              break;
            }
          }
        });
        if (!FlutterBluePlus.isScanningNow) {
          await FlutterBluePlus.startScan(
            withRemoteIds: [targetDevice.remoteId.str],
            timeout: const Duration(seconds: 3),
          );
        }
        final found = await completer.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () => null,
        );
        if (found != null) matchedDevice = found;
      } finally {
        await scanSub?.cancel();
        if (FlutterBluePlus.isScanningNow) {
          try {
            await FlutterBluePlus.stopScan();
          } catch (_) {}
        }
      }
      await matchedDevice.connect(
        license: License.nonprofit,
        timeout: effectiveTimeout,
        autoConnect: false,
      );
      return matchedDevice;
    }
  }

  Future<bool> _establishInner(
    BluetoothDevice device, {
    bool isBackgroundReconnect = false,
  }) async {
    final activeDevice = await _connectWithCachePrime(
      device,
      isBackgroundReconnect: isBackgroundReconnect,
    );
    _connectedAt = DateTime.now();
    _resetStaleRssiFilter();
    _walkUpRetryAfter = null;
    BleLogger.instance.event('connected', {'device_id': activeDevice.remoteId.str});
    _writeCounter = 0;
    _dashboardFailStreak = 0;
    int mtu = activeDevice.mtuNow;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      if (mtu < 247) {
        try {
          mtu = await activeDevice.requestMtu(Gatt.androidMtu);
        } catch (_) {}
      }
      try {
        await activeDevice.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high,
        );
      } catch (_) {}
    }
    BleLogger.instance.event('mtu', {'mtu': mtu});

    final services = await activeDevice.discoverServices();

    // BẢNG GATT ĐẦY ĐỦ — dữ liệu vàng để hoàn thiện bản đồ UUID.
    final gattTable = <Map<String, Object?>>[];
    for (final service in services) {
      gattTable.add({
        'service': service.uuid.str128.toLowerCase(),
        'characteristics': [
          for (final c in service.characteristics)
            {
              'uuid': c.uuid.str128.toLowerCase(),
              'properties': [
                if (c.properties.read) 'read',
                if (c.properties.write) 'write',
                if (c.properties.writeWithoutResponse) 'writeNoResp',
                if (c.properties.notify) 'notify',
                if (c.properties.indicate) 'indicate',
              ],
            },
        ],
      });
    }
    BleLogger.instance.event('gatt_table', {'services': gattTable});

    // expose cho AuthProbe / Phase 2
    final allChars = <BluetoothCharacteristic>[];
    for (final s in services) {
      allChars.addAll(s.characteristics);
    }
    state = state.copyWith(device: activeDevice, characteristics: allChars);

    // Đọc firmware version (d1da175e) qua _commandQueue — trả semver thuần ("1.14.0"/"1.14.1"/"1.15.0").
    // Xe yêu cầu link đã bond/mã hoá: chưa bond sẽ báo ATT 0x05 / GATT 137 -> gọi _ensureBonded rồi đọc lại.
    for (final service in services) {
      for (final c in service.characteristics) {
        if (c.uuid.str128.toLowerCase() != Gatt.firmwareVersion.toLowerCase()) {
          continue;
        }
        Future<void> recordFw(List<int> value) async {
          final fwStr = BleLogger.tryUtf8(value)?.trim();
          BleLogger.instance.event('char_read', {
            'uuid': Gatt.firmwareVersion,
            'len': value.length,
            'hex': BleLogger.hex(value),
            'utf8': fwStr,
          });
          if (fwStr != null && fwStr.isNotEmpty) {
            state = state.copyWith(firmwareVersion: fwStr);
          }
        }

        try {
          final value = await _enqueueGatt(
            () => c.read().timeout(const Duration(milliseconds: 1500)),
            timeout: const Duration(milliseconds: 2000),
          );
          await recordFw(value);
        } catch (e) {
          BleLogger.instance.event('char_read_error', {
            'uuid': Gatt.firmwareVersion,
            'error': '$e',
          });
          if (_isAuthError(e)) {
            await _ensureBonded(activeDevice, reason: 'fw char bị err auth');
            try {
              final value = await _enqueueGatt(
                () => c.read().timeout(const Duration(milliseconds: 1500)),
                timeout: const Duration(milliseconds: 2000),
              );
              await recordFw(value);
            } catch (_) {}
          }
        }
      }
    }

    // Tự động kích hoạt bắt tay xác thực phiên xe (Flow A / Flow B) qua _commandQueue
    await authenticateSession(targetDevice: activeDevice, chars: allChars);

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android && !_otaInProgress) {
      try {
        await activeDevice.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.balanced,
        );
      } catch (_) {}
    }

    // Dashboard — ĐÃ XÁC MINH TRÊN XE THẬT: characteristic 6d2eb205 chỉ có
    // read/write, KHÔNG có notify. App gốc POLL đọc định kỳ
    // (DASHBOARD_REFRESH_INTERVAL), không subscribe.
    for (final service in services) {
      if (service.uuid.str128.toLowerCase() != Gatt.dashboardService) continue;
      for (final c in service.characteristics) {
        if (c.uuid.str128.toLowerCase() != Gatt.dashboardCharacteristic) continue;
        _dashChar = c;
        if (c.properties.notify) {
          // phòng xa: firmware tương lai thêm notify thì dùng notify
          await c.setNotifyValue(true);
          BleLogger.instance.event('notify_subscribed', {
            'uuid': c.uuid.str128.toLowerCase(),
          });
          _notifySub?.cancel();
          _notifySub = c.lastValueStream.listen((List<int> raw) {
            BleLogger.instance.event('notify', {
              'uuid': c.uuid.str128.toLowerCase(),
              'len': raw.length,
              'hex': BleLogger.hex(raw),
            });
            _handleDashboardPayload(raw);
          });
        }
      }
    }

    // Poll 1 giây/lần (giữ GATT sống + nhận telemetry). Blob mã hoá trước
    // handshake là hành vi xe gốc — cờ dashboardEncrypted báo lên UI.
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!_otaInProgress) {
      _pollTimer = Timer.periodic(
          Duration(milliseconds: Gatt.dashboardPollMs), (_) => _pollDashboard());
      await _pollDashboard(); // đọc ngay 1 lần
      if (state.isAuthorized) {
        // KHÔNG tự bật TripGpsTracker khi mới kết nối BLE (chống ghi nhầm khi đi ngang xe).
        // TripGpsTracker chỉ được kích hoạt khi ECU xác nhận xe vào mode chạy & tốc độ > 4 km/h.

        // Đọc RSSI & Kiểm tra Walk-Up tức thì ở giây thứ 0 (Fast Walk-Up Check on Connect)
        await _readAndIngestRssi(activeDevice, timeoutMs: 900);

        // Giãn cách các tác vụ đọc thông số xe: refreshFwSettings ở 1500ms, fetchVehicleDiagnostics ở 4000ms
        // để chống nghẽn hàng đợi GATT trên CoreBluetooth iOS (vốn chạy ở MTU = 23).
        Future.delayed(const Duration(milliseconds: 1500), () {
          if (state.phase == BlePhase.connected &&
              state.isAuthorized &&
              !_otaInProgress) {
            unawaited(refreshFwSettings());
          }
        });
        Future.delayed(const Duration(milliseconds: 4000), () {
          if (state.phase == BlePhase.connected &&
              state.isAuthorized &&
              !_otaInProgress) {
            unawaited(fetchVehicleDiagnostics());
          }
        });
      }
    }
    return state.isAuthorized;
  }

  Future<void> _pollDashboard({bool forceRssiRead = false}) async {
    final c = _dashChar;
    if (c == null ||
        state.phase != BlePhase.connected ||
        _authInProgress ||
        _otaInProgress) {
      return;
    }
    if (_pollBusy) {
      if (forceRssiRead) _pendingForceRssiRead = true;
      return;
    }
    _pollBusy = true;
    try {
      final shouldForceRssi = forceRssiRead || _pendingForceRssiRead;
      _pendingForceRssiRead = false;

      // ƯU TIÊN KÊNH BLUETOOTH CHO LỆNH NGƯỜI DÙNG:
      // Nếu có lệnh người dùng đang chờ hoặc đang bận, bỏ qua lượt poll này để giải phóng hoàn toàn băng thông GATT
      if (_hasPendingUserCommand) return;

      final pollTimeoutMs = _dashboardFailStreak >= 2 ? 800 : 1500;
      try {
        final raw = await _enqueueBackgroundRead(
          () => c.read().timeout(Duration(milliseconds: pollTimeoutMs)),
          tag: 'DashboardRead',
          timeout: Duration(milliseconds: pollTimeoutMs + 300),
        );
        if (raw != null && raw.isNotEmpty) {
          _dashboardFailStreak = 0;
          _handleDashboardPayload(raw);
        } else {
          _dashboardFailStreak++;
        }
      } catch (e) {
        _dashboardFailStreak++;
        BleLogger.instance.event('poll_error', {'error': '$e', 'streak': _dashboardFailStreak});
      }

      // Cơ chế phát hiện mất kết nối nhanh: Nếu thất bại 2 chu kỳ và thiết bị đã ngắt kết nối thực tế ở tầng OS, ngừng poll ngay
      if (_dashboardFailStreak >= 2) {
        final dev = _device;
        if (dev != null && !dev.isConnected) {
          BleLogger.instance.event('poll_detected_disconnect', {'device': dev.remoteId.str});
          return;
        }
      }

      // Tần suất đọc RSSI: Khi màn hình Radar đang mở, hoặc xe đứng yên/đỗ/khóa/tắt và có bật tính năng theo cự ly,
      // đọc mỗi chu kỳ đo để nhận diện walk-up & rời xa nhanh chóng; khi xe đang chạy > 1 km/h, đọc mỗi 2 chu kỳ để giảm tải CoreBluetooth trên iOS.
      final tele = state.lastTelemetry;
      final proximityActive = state.walkUpUnlock ||
          state.autoLockWalkAway ||
          state.antiTheft5m ||
          state.antiForgetAlert;
      final isStandstillOrLocked = state.isLocked ||
          (tele?.state == BikeState.lock) ||
          (tele?.isBikeOn != true) ||
          (tele?.speed ?? 0.0) <= 1.0 ||
          (tele?.parking == true);
      final rssiThresholdCycles =
          ((proximityActive || _radarScreenActive) && isStandstillOrLocked) ? 1 : 2;
      _rssiPollCounter++;
      if (shouldForceRssi || _rssiPollCounter >= rssiThresholdCycles) {
        _rssiPollCounter = 0;
        final dev = _device;
        if (dev != null && !_hasPendingUserCommand) {
          await _readAndIngestRssi(dev);
        }
      }

      // Xóa RSSI cũ nếu bị kẹt > 6s không có mẫu hợp lệ mới (tránh giữ giá trị đóng băng ở cự ly xa)
      if (_rssiTracker.lastRssiAt != null &&
          _rssiTracker.isStaleAt(DateTime.now(), threshold: const Duration(seconds: 6)) &&
          (state.rssi != null || state.filteredRssi != null)) {
        _resetStaleRssiFilter();
        state = state.copyWith(clearRssi: true);
      }

      // Định kỳ đọc Battery Log (207 byte) mỗi 10 chu kỳ đo — chạy SAU RSSI để không chặn slot RSSI trên MTU=23
      _batteryPollCounter++;
      if (_batteryPollCounter >= 10) {
        _batteryPollCounter = 0;
        if (!shouldForceRssi) {
          unawaited(fetchBatteryDetails());
        } else {
          _batteryPollCounter = 9;
        }
      }
    } finally {
      _pollBusy = false;
    }
  }

  void _resetStaleRssiFilter() {
    _rssiTracker.reset();
    _rssiPollCounter = 0;
    _autoLockCounter = 0;
    _theftCounter = 0;
    _unlockNearCounter = 0;
    _antiForgetCounter = 0;
    _nearMarginCounter = 0;
    _rearmFarCounter = 0;
  }

  void _resetProximitySession() {
    _resetStaleRssiFilter();
    _walkUpTriggered = false;
    _walkUpConsumed = false;
    _openedByWalkUp = false;
    _hasEnteredDriveInSession = false;
    _walkUpOpenedAt = null;
    _walkUpRetryAfter = null;
    _hasBeenNearBike = false;
    _manualLockInProgress = false;
    _wasBikeOnForKeepAwake = false;
    _keepAwakeRetryAfter = null;
    _keepAwakeLastAttemptAt = null;
    _keepAwakeOnSince = null;
    _keepAwakeFailStreak = 0;
  }

  /// Theo dõi chuyển đổi Bật <-> Tắt để giữ cooldown an toàn cho chế độ giữ nguồn khi ở gần.
  void _trackKeepAwakePowerState(bool isBikeOn, DateTime currentTime) {
    if (isBikeOn) {
      _wasBikeOnForKeepAwake = true;
      _keepAwakeOnSince ??= currentTime;
      // Chỉ reset backoff khi xe thực sự duy trì bật ổn định >= 6 giây (tránh reset giả do optimistic state).
      if (_keepAwakeLastAttemptAt == null ||
          currentTime.difference(_keepAwakeOnSince!) >= const Duration(seconds: 6)) {
        _keepAwakeFailStreak = 0;
      }
      return;
    }

    _keepAwakeOnSince = null;
    if (_wasBikeOnForKeepAwake) {
      _wasBikeOnForKeepAwake = false;
      // Đợi ECU ổn định tối thiểu 2 giây sau khi tắt nguồn trước khi gửi lệnh bật lại.
      final settleAt = currentTime.add(const Duration(seconds: 2));
      if (_keepAwakeRetryAfter == null || _keepAwakeRetryAfter!.isBefore(settleAt)) {
        _keepAwakeRetryAfter = settleAt;
      }
    }
  }

  Future<void> _readAndIngestRssi(BluetoothDevice dev, {int timeoutMs = 1200}) async {
    try {
      final curRssi = await _enqueueBackgroundRead(
        () => dev.readRssi(timeout: 1),
        tag: 'RssiRead',
        timeout: Duration(milliseconds: timeoutMs),
      );
      if (curRssi != null) {
        _ingestRssiSample(curRssi);
      }
    } catch (e) {
      BleLogger.instance.event('rssi_read_skip', {'error': '$e'});
    }
  }

  void _ingestRssiSample(int curRssi, {DateTime? now}) {
    final sampleTime = now ?? DateTime.now();
    final smoothed = _rssiTracker.ingest(
      curRssi,
      nearThreshold: effectiveWalkUpRssiThreshold,
      farThreshold: effectiveAutoLockRssiThreshold,
      now: sampleTime,
    );
    if (smoothed == null) return;

    state = state.copyWith(
      rssi: curRssi,
      filteredRssi: smoothed.round(),
    );
    _checkAutoLockAndAlert(now: sampleTime);
  }

  /// Đồng bộ lại RSSI & kết nối khi user đưa app quay lại foreground (đặc biệt trên iOS).
  Future<void> onAppResumed() async {
    if (state.phase == BlePhase.connected && state.isAuthorized) {
      if (_rssiTracker.isStaleAt(DateTime.now())) {
        _resetStaleRssiFilter();
        state = state.copyWith(clearRssi: true);
      }
      unawaited(_pollDashboard(forceRssiRead: true));
      return;
    }
    if (!_manualDisconnect &&
        state.autoReconnect &&
        !_restoreBusy &&
        (state.phase == BlePhase.idle || state.phase == BlePhase.disconnected)) {
      unawaited(tryRestoreLastBike());
    }
  }

  void _checkAutoLockAndAlert({DateTime? now}) {
    final rssi = _rssiTracker.smoothedRssi;
    if (rssi == null) return;
    // BẮT BUỘC có ít nhất 1 gói telemetry hợp lệ từ xe trước khi tính toán cự ly / tự động hóa
    final tele = state.lastTelemetry;
    if (tele == null) return;

    final currentTime = now ?? DateTime.now();
    final isBikeOn = tele.isBikeOn;
    final isLocked = state.isLocked || tele.state == BikeState.lock;
    final speed = tele.speed;
    final isParkedOrStandby = tele.parking ||
        tele.state == BikeState.parking ||
        tele.state == BikeState.standBy ||
        tele.state == BikeState.off;

    // Theo dõi xem user đã từng ở gần xe trong phiên kết nối này chưa
    final nearThreshold = effectiveWalkUpRssiThreshold;
    final targetThreshold = effectiveAutoLockRssiThreshold;
    if (rssi >= nearThreshold) {
      _hasBeenNearBike = true;
      _nearMarginCounter = 0;
    } else if (_hasEnteredDriveInSession) {
      _hasBeenNearBike = true;
      _nearMarginCounter = 0;
    } else if (rssi >= nearThreshold - 5.0) {
      _nearMarginCounter++;
      if (_nearMarginCounter >= 3) {
        _hasBeenNearBike = true;
      }
    } else {
      _nearMarginCounter = 0;
    }

    // Tái vũ trang Walk-Up khi rời xa (clamp tối thiểu -78 dBm và cách ngưỡng gần ít nhất 10 dB):
    final maxRearm = nearThreshold - 10.0;
    final rearmThreshold = min(max(targetThreshold + 5.0, -78.0), maxRearm);
    if (rssi <= rearmThreshold) {
      _rearmFarCounter++;
      if (_rearmFarCounter >= 3) {
        _walkUpConsumed = false;
        _walkUpTriggered = false;
      }
    } else if (rssi >= nearThreshold - 5.0) {
      _rearmFarCounter = 0;
    }

    // Bảo hộ 15 giây đầu sau khi vừa kết nối: tuyệt đối không kích hoạt auto-lock hay chống trộm,
    // vì lúc mới kết nối từ xa, RSSI ban đầu luôn yếu và user đang tiến lại gần xe!
    final justConnected = _connectedAt != null &&
        currentTime.difference(_connectedAt!) < const Duration(seconds: 15);

    // ===== TỰ ĐỘNG THEO CỰ LY =====
    // User-intent-first: chỉ chặn automation 10s sau THAO TÁC THỦ CÔNG của user (không chặn bởi lệnh tự động)
    final userRecent = _lastManualCommandAt != null &&
        currentTime.difference(_lastManualCommandAt!) < const Duration(seconds: 10);
    // Một khi người dùng đã tiến vào vùng gần xe (_hasBeenNearBike == true) hoặc xe vừa mở bằng Walk-Up,
    // phải gỡ bỏ ngay lập tức rào chắn 15s justConnected để nếu người dùng lấy đồ trong 5s rồi bước đi là khóa ngay!
    final effectiveJustConnected = justConnected && !_hasBeenNearBike && !_openedByWalkUp;
    final autoLockAllowed = !_autoSecureBusy && !_isCommandBusy && !userRecent && !effectiveJustConnected;
    // Walk-Up Unlock KHÔNG bị chặn bởi justConnected — nếu người dùng vừa bước tới và điện thoại kết nối BLE
    // với RSSI >= nearThreshold, xe phải MỞ KHÓA NGAY LẬP TỨC
    final walkUpAllowed = !_autoSecureBusy && !_isCommandBusy && !userRecent;

    // Theo dõi chuyển trạng thái Bật/Tắt cho tính năng Giữ xe luôn bật khi ở gần
    _trackKeepAwakePowerState(isBikeOn, currentTime);

    // Timeout 90 giây đứng gần 2-3m nhưng không vào số chạy (Idle Standstill Timeout):
    // Tuyệt đối không chạy khi đang có chuyến đi mở (_tripSession.hasActiveRide),
    // hoặc khi user bật chế độ giữ xe không tự tắt (walkUpKeepAwake).
    final keepAwakeMode = state.walkUpUnlock && state.walkUpKeepAwake;
    if (keepAwakeMode) {
      _walkUpOpenedAt = null;
    } else if (isBikeOn &&
        (_openedByWalkUp || state.autoLockWalkAway) &&
        !_hasEnteredDriveInSession &&
        !_tripSession.hasActiveRide &&
        isParkedOrStandby &&
        speed <= 0.5 &&
        autoLockAllowed) {
      _walkUpOpenedAt ??= currentTime;
      if (currentTime.difference(_walkUpOpenedAt!) >= kWalkUpIdleTimeout) {
        _openedByWalkUp = false;
        _walkUpOpenedAt = null;
        _walkUpConsumed = true; // giữ _walkUpConsumed = true để không tự bật lại khi người dùng vẫn ngồi gần 2-3m!
        unawaited(_runAutoSecureSequence(theft: false, speed: speed, rssi: rssi, idleTimeout: true));
      }
    }

    // (c) CHỐNG TRỘM ≥5m: Chỉ kích hoạt khi user ĐÃ TỪNG Ở GẦN XE và sau đó rời xa
    if (state.antiTheft5m && autoLockAllowed && isBikeOn && _hasBeenNearBike) {
      final theftThreshold = (speed > 15.0) ? -85.0 : -78.0;
      final requiredTheftCycles = (speed > 15.0) ? 8 : 5;
      if (rssi <= theftThreshold) {
        _theftCounter++;
        if (_theftCounter >= requiredTheftCycles) {
          _theftCounter = 0;
          unawaited(_runAutoSecureSequence(theft: true, speed: speed, rssi: rssi));
        }
      } else {
        _theftCounter = 0;
      }
    } else {
      _theftCounter = 0;
    }

    // (a) AUTO-SECURE rời xa: Chỉ kích hoạt khi user ĐÃ TỪNG Ở GẦN XE và sau đó đi ra xa
    // Cho phép khóa cả trường hợp xe đang tắt nguồn nhưng CHƯA KHÓA AN TOÀN (vd Walk-Up chỉ mở khóa bánh, chưa bật xe)
    // BẮT BUỘC kiểm tra thêm isParkedOrStandby: tuyệt đối không cho autoLockWalkAway tắt máy khi đang dừng đèn đỏ ở Drive/Super
    final canAutoSecureWalkAway =
        isBikeOn || (!isLocked && state.bikeModel.supportsImmobilizerLock);
    if (state.autoLockWalkAway &&
        autoLockAllowed &&
        canAutoSecureWalkAway &&
        isParkedOrStandby &&
        speed <= 0.5 &&
        _hasBeenNearBike) {
      if (rssi <= targetThreshold) {
        _autoLockCounter++;
        final requiredCycles = (_openedByWalkUp && !_hasEnteredDriveInSession) ? 2 : 3;
        if (_autoLockCounter >= requiredCycles) {
          _autoLockCounter = 0;
          unawaited(_runAutoSecureSequence(theft: false, speed: speed, rssi: rssi));
        }
      } else {
        _autoLockCounter = 0;
      }
    } else {
      _autoLockCounter = 0;
    }

    // (b) WALK-UP UNLOCK, BẬT XE SẴN & GIỮ XE KHÔNG TỰ TẮT KHI TỚI GẦN
    final walkUpCoolingDown =
        _walkUpRetryAfter != null && currentTime.isBefore(_walkUpRetryAfter!);
    final keepAwakeCoolingDown =
        _keepAwakeRetryAfter != null && currentTime.isBefore(_keepAwakeRetryAfter!);
    final rssiFresh =
        !_rssiTracker.isStaleAt(currentTime, threshold: const Duration(seconds: 12));
    final isChargingNow = tele.charging != null;
    if (state.walkUpUnlock) {
      // Nếu xe đã mở sẵn khi ở gần -> đánh dấu _walkUpConsumed = true
      if (walkUpAllowed && isBikeOn && !isLocked && rssi >= nearThreshold && !_walkUpConsumed) {
        _walkUpConsumed = true;
      }

      // KIỂM TRA STATUS THỰC TẾ:
      // 1) Mở khóa / bật nguồn Walk-Up bình thường khi !_walkUpConsumed.
      final needsUnlock = isLocked;
      final needsPower = (state.walkUpAutoPowerOn || state.walkUpKeepAwake) && !isBikeOn;
      final normalWalkUpTrigger = walkUpAllowed &&
          !_walkUpConsumed &&
          !walkUpCoolingDown &&
          (needsUnlock || needsPower);

      // 2) Tùy chọn đỏ (walkUpKeepAwake): dù tắt tay hay tự tắt chân chống về BikeState.off,
      //    miễn không khóa an toàn (!isLocked) và không cắm sạc, ở gần vẫn tự bật nguồn lại sau 2s settle.
      final keepAwakeReopenTrigger = keepAwakeMode &&
          !_autoSecureBusy &&
          !_isCommandBusy &&
          !_manualLockInProgress &&
          !isLocked &&
          !isBikeOn &&
          !isChargingNow &&
          rssiFresh &&
          !keepAwakeCoolingDown;

      if (!_walkUpBusy &&
          rssi >= nearThreshold &&
          (normalWalkUpTrigger || keepAwakeReopenTrigger)) {
        _unlockNearCounter++;
        if (_unlockNearCounter >= 1) {
          _unlockNearCounter = 0;
          unawaited(_runWalkUpUnlockAndPower(
            rssi,
            now: currentTime,
            fromKeepAwake: !normalWalkUpTrigger && keepAwakeReopenTrigger,
          ));
        }
      } else {
        _unlockNearCounter = 0;
      }
    } else {
      _unlockNearCounter = 0;
    }

    // 2. Walk-Up Proximity: Khi bước lại gần -> thông báo sẵn sàng
    final proximityNoticeThreshold = nearThreshold - 8.0;
    if (rssi > proximityNoticeThreshold) {
      if (!_walkUpTriggered) {
        _walkUpTriggered = true;
        BleLogger.instance.event('walk_up_ready', {'rssi': rssi});
        state = state.copyWith(
          message: (state.walkUpAutoPowerOn || state.walkUpKeepAwake)
              ? '👋 Đã lại gần xe! Đang tự động sẵn sàng khởi hành.'
              : '👋 Đã lại gần xe! Sẵn sàng vận hành.',
        );
      }
    }

    // 3. Cảnh báo quên tắt xe khi rời xa (Anti-Forget Alert):
    if (state.antiForgetAlert && isBikeOn) {
      const alertThresholds = [-80, -88, -94];
      final threshold = alertThresholds[state.antiForgetDistance.clamp(0, 2)];
      if (rssi <= threshold) {
        _antiForgetCounter++;
        if (_antiForgetCounter == 3) {
          BleLogger.instance.event('anti_forget_alert_triggered', {
            'smoothed_rssi': rssi,
            'threshold': threshold,
          });
          state = state.copyWith(
            message: '⚠️ CẢNH BÁO: Bạn đang rời xa nhưng xe vẫn đang BẬT nguồn!',
          );
        }
      } else {
        _antiForgetCounter = 0;
      }
    } else {
      _antiForgetCounter = 0;
    }
  }
  /// Kiểm tra dữ liệu telemetry có nằm trong giới hạn vật lý hợp lý của xe không.
  bool _isTelemetrySane(BikeLogMsg msg) {
    if (!msg.speed.isFinite || msg.speed < 0 || msg.speed > 250) return false;
    if (!msg.odo.isFinite || msg.odo < 0 || msg.odo > 500000) return false;
    if (!msg.voltage.isFinite || msg.voltage < 40 || msg.voltage > 100) return false;
    if (msg.percent < 0 || msg.percent > 100) return false;
    if (!msg.kmLeft.isFinite || msg.kmLeft < 0 || msg.kmLeft > 500) return false;
    if (!msg.bmsTemp.isFinite || !msg.motor.isFinite || !msg.ecu.isFinite) return false;
    if (!msg.phase.isFinite) return false;
    return true;
  }

  /// Oracle kiểm tra nghiêm ngặt gói Dashboard 41B sau giải mã + tính đơn điệu của `readCounter`.
  /// Tuyệt đối KHÔNG chấp nhận chỉ vì `c2 != c1`: bắt buộc kiểm tra toàn bộ giới hạn vật lý
  /// (`voltage ∈ [40, 100]V`, `soc ∈ [0, 100]`, `state ≤ 8`, toàn bộ float hữu hạn).
  @visibleForTesting
  static bool isValidDecryptedDashboard(
    Uint8List decrypted, {
    int? previousCounter,
    int? currentCounter,
  }) {
    if (previousCounter != null && currentCounter != null) {
      if (currentCounter < 0 || currentCounter < previousCounter) return false;
    } else if (currentCounter != null && currentCounter < 0) {
      return false;
    }
    if (decrypted.length < 41) return false;
    final slice = decrypted.length > 41
        ? Uint8List.sublistView(decrypted, 0, 41)
        : decrypted;
    final rawState = slice[32];
    if (rawState > 8) return false;

    final bd = ByteData.sublistView(slice);
    final odo = bd.getFloat32(0, Endian.little);
    final speed = bd.getFloat32(4, Endian.little);
    final current = bd.getFloat32(8, Endian.little);
    final voltage = bd.getFloat32(15, Endian.little);
    final soc = slice[19];
    final bmsTemp = bd.getFloat32(20, Endian.little);
    final motorTemp = bd.getFloat32(24, Endian.little);
    final ecuTemp = bd.getFloat32(28, Endian.little);
    final kmLeft = bd.getFloat32(37, Endian.little);

    if (!odo.isFinite || odo < 0 || odo > 500000) return false;
    if (!speed.isFinite || speed < 0 || speed > 250) return false;
    if (!current.isFinite || current < -500 || current > 500) return false;
    if (!voltage.isFinite || voltage < 40.0 || voltage > 100.0) return false;
    if (soc < 0 || soc > 100) return false;
    if (!bmsTemp.isFinite || bmsTemp < -40.0 || bmsTemp > 150.0) return false;
    if (!motorTemp.isFinite || motorTemp < -40.0 || motorTemp > 200.0) return false;
    if (!ecuTemp.isFinite || ecuTemp < -40.0 || ecuTemp > 150.0) return false;
    if (!kmLeft.isFinite || kmLeft < 0 || kmLeft > 500) return false;
    return true;
  }

  /// Kiểm tra gói Dashboard Protected Read thô sau khi giải mã với [sessionKey].
  bool _isValidTelemetry(
    Uint8List sessionKey,
    List<int> raw, {
    int? previousCounter,
  }) {
    final curCounter = BikeSessionCrypto.extractReadCounter(raw);
    if (curCounter < 0) return false;
    try {
      final decrypted = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: sessionKey,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: raw,
        expectedLength: 41,
      );
      if (decrypted.length >= 41) {
        return isValidDecryptedDashboard(
          decrypted,
          previousCounter: previousCounter,
          currentCounter: curCounter,
        );
      }
      // Ở ATT_MTU = 23 (iOS), gói trả tối đa 22B -> decrypted 18B: vẫn kiểm tra hữu hạn + đơn điệu counter
      if (decrypted.length >= 18) {
        if (previousCounter != null && curCounter < previousCounter) {
          return false;
        }
        final bd = ByteData.sublistView(decrypted);
        final odo = bd.getFloat32(0, Endian.little);
        final speed = bd.getFloat32(4, Endian.little);
        final current = bd.getFloat32(8, Endian.little);
        if (speed.isFinite && speed >= 0 && speed <= 250 &&
            odo.isFinite && odo >= 0 && odo <= 500000 &&
            current.isFinite && current >= -500 && current <= 500) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  BluetoothCharacteristic? _findCharacteristic(String uuid) {
    final clean = uuid.toLowerCase().replaceAll('-', '');
    for (final c in state.characteristics) {
      if (c.uuid.str128.toLowerCase().replaceAll('-', '') == clean) return c;
    }
    return null;
  }

  void _handleBatteryPayload(List<int> raw) {
    if (raw.isEmpty) return;
    Uint8List payload = Uint8List.fromList(raw);

    // 1. Thử decode trực tiếp (Plain Protobuf hoặc JSON UTF-8) như app gốc Dat Bike (Br.d)
    try {
      final directMsg = decodeBatteryLogMsg(payload);
      if (directMsg.cellVols.isNotEmpty || directMsg.voltage > 0) {
        state = state.copyWith(lastBattery: directMsg);
        BleLogger.instance.event('battery_log_received_plain', {
          'voltage': directMsg.voltage,
          'current': directMsg.current,
          'cells': directMsg.cellVols.length,
          'balancing': directMsg.balancing,
          'protection': directMsg.protection,
        });
        return;
      }
    } catch (_) {}

    // 2. Nếu payload bị mã hoá session key (Protected Read) -> Thực hiện giải mã
    if (_sessionKey != null) {
      try {
        final decrypted = BikeSessionCrypto.decryptProtectedRead(
          sessionKey: _sessionKey!,
          characteristicUuid: Gatt.batteryLogCharacteristic,
          response: raw,
          expectedLength: 207,
        );
        if (decrypted.isNotEmpty) {
          final bMsg = decodeBatteryLogMsg(decrypted);
          state = state.copyWith(lastBattery: bMsg);
          BleLogger.instance.event('battery_log_received_decrypted', {
            'voltage': bMsg.voltage,
            'current': bMsg.current,
            'cells': bMsg.cellVols.length,
            'balancing': bMsg.balancing,
            'protection': bMsg.protection,
          });
          return;
        }
      } catch (e) {
        BleLogger.instance.event('battery_decode_err', {'error': '$e'});
      }
    }
  }

  /// Đọc dữ liệu chi tiết Battery Log (207 byte) từ xe
  Future<void> fetchBatteryDetails() async {
    final dev = _device;
    if (dev == null ||
        state.phase != BlePhase.connected ||
        _hasPendingUserCommand ||
        _otaInProgress) {
      return;
    }
    _batteryChar ??= _findCharacteristic(Gatt.batteryLogCharacteristic);
    final bChar = _batteryChar;
    if (bChar == null) return;
    try {
      final raw = await _enqueueBackgroundRead(
        () => bChar.read().timeout(const Duration(milliseconds: 1500)),
        tag: 'BatteryRead',
        timeout: const Duration(milliseconds: 1800),
      );
      if (raw != null && raw.isNotEmpty) {
        _handleBatteryPayload(raw);
      }
    } catch (e) {
      BleLogger.instance.event('battery_read_err', {'error': '$e'});
    }
  }

  void _handleDashboardPayload(List<int> raw) {
    // Piggyback chẩn đoán vào chính event này (luôn chạy): plain = hex sau
    // giải mã, dk = tóm tắt decode dạng string — None nếu chưa có key.
    String? plainHex;
    Uint8List payloadToDecode = Uint8List.fromList(raw);
    if (_sessionKey != null) {
      try {
        final decrypted = BikeSessionCrypto.decryptProtectedRead(
          sessionKey: _sessionKey!,
          characteristicUuid: Gatt.dashboardCharacteristic,
          response: raw,
          expectedLength: 41,
        );
        if (decrypted.isNotEmpty) {
          payloadToDecode = decrypted;
          plainHex = BleLogger.hex(decrypted, maxBytes: 96);
        }
      } catch (_) {}
    } else if (state.isLegacyAuth) {
      // Legacy firmware: Plaintext telemetry (4B counter + 41B data hoặc 41B data thuần)
      if (raw.length == 45) {
        payloadToDecode = Uint8List.fromList(raw.sublist(4));
        plainHex = BleLogger.hex(payloadToDecode, maxBytes: 96);
      } else if (raw.length >= 41) {
        payloadToDecode = Uint8List.fromList(raw.sublist(0, 41));
        plainHex = BleLogger.hex(payloadToDecode, maxBytes: 96);
      }
    }

    String? dk;
    try {
      // 6d2eb205 = struct thô 41B (không phải protobuf) — decode struct;
      // nếu sau này char đổi sang protobuf thật thì fallback tự động.
      final isRawStruct = payloadToDecode.length >= 15 && payloadToDecode.length <= 45;
      final msg = isRawStruct
          ? decodeDashboardStruct(
              payloadToDecode,
              firmwareVersion: state.firmwareVersion,
            )
          : decodeBikeLogMsg(payloadToDecode);

      if (isRawStruct && payloadToDecode.length < 33) {
        final prev = state.lastTelemetry;
        if (prev != null) {
          if (payloadToDecode.length < 19 && prev.voltage > 10) msg.voltage = prev.voltage;
          if (payloadToDecode.length < 20 && prev.percent > 0) msg.percent = prev.percent;
          msg.bmsTemp = prev.bmsTemp;
          msg.motor = prev.motor;
          msg.ecu = prev.ecu;
          msg.kmLeft = prev.kmLeft;
          msg.error = prev.error;
          // Nếu xe đang không hạ chân chống và có tốc độ > 0.5 km/h -> chắc chắn đang chạy (Drive/Super)
          if (!msg.parking && msg.speed > 0.5) {
            msg.state = (prev.state == BikeState.super_) ? BikeState.super_ : BikeState.drive;
          } else if (prev.state != BikeState.off) {
            msg.state = msg.parking ? BikeState.parking : prev.state;
          }
        }
      }

      // Kiểm tra tính hợp lý của Telemetry trước khi cập nhật state
      if (!_isTelemetrySane(msg)) {
        _decodeFailStreak++;
        BleLogger.instance.event('dashboard_insane_telemetry', {
          'streak': _decodeFailStreak,
          'speed': msg.speed,
          'odo': msg.odo,
          'volts': msg.voltage,
          'percent': msg.percent,
        });
        if (_decodeFailStreak >= 3) {
          state = state.copyWith(dashboardEncrypted: true);
          // Session key bị lệch với xe -> tạm dừng poll và re-authenticate qua _commandQueue
          if (state.phase == BlePhase.connected &&
              !_establishBusy &&
              !_authInProgress &&
              _device != null) {
            BleLogger.instance.event('session_resync_triggered', {'reason': 'telemetry_corrupted'});
            unawaited(authenticateSession(targetDevice: _device, chars: state.characteristics));
          }
        }
        return;
      }

      _decodeFailStreak = 0;
      if (state.dashboardEncrypted) {
        state = state.copyWith(dashboardEncrypted: false);
      }

      if (payloadToDecode.length >= 41) {
        final b12 = payloadToDecode[12];
        final bd = ByteData.sublistView(payloadToDecode);
        final b13_14 = bd.getUint16(13, Endian.little);
        final b32 = payloadToDecode[32];
        final sig = '$b12:$b13_14:$b32';
        if (sig != _lastRawStatusSig) {
          _lastRawStatusSig = sig;
          BleLogger.instance.event('dashboard_raw_status_bytes', {
            'byte12': b12,
            'byte13_14': b13_14,
            'byte32': b32,
            'mode': msg.drivingModeLabel,
            'parking': msg.parking,
            'speed': msg.speed,
          });
        }
      }

      dk = 'st=${msg.state.name} sp=${msg.speed} odo=${msg.odo} '
          'km=${msg.kmLeft} ecu=${msg.ecu} mot=${msg.motor} '
          'fw=${msg.version} model=${msg.model}';

      final isInDriveGear = !msg.parking && (
          msg.state == BikeState.drive ||
          msg.state == BikeState.super_ ||
          msg.state == BikeState.reverse ||
          msg.state == BikeState.cruiseControl ||
          msg.state == BikeState.turtle ||
          msg.speed > 1.0);
      if (isInDriveGear) {
        _hasEnteredDriveInSession = true;
        _walkUpOpenedAt = null;
        _walkUpConsumed = true;
      } else if (!msg.isBikeOn && msg.state != BikeState.lock) {
        final walkUpTransitioning = _walkUpOpenedAt != null &&
            DateTime.now().difference(_walkUpOpenedAt!) < const Duration(seconds: 6);
        if (!walkUpTransitioning) {
          _hasEnteredDriveInSession = false;
          _walkUpOpenedAt = null;
          _openedByWalkUp = false;
        }
      }

      // Cập nhật máy tính chuyến đi & TripGpsTracker theo rule ECU (> 4 km/h ở mode chạy)
      final hasAuthoritativeState = !isRawStruct || payloadToDecode.length >= 33;
      final currentTrip = _processTripTelemetry(
        msg,
        isConnected: state.phase == BlePhase.connected || state.isAuthorized,
        hasAuthoritativeState: hasAuthoritativeState,
      );

      String? autoSerial = state.frameSerial;
      if (autoSerial == null && msg.frame.isNotEmpty) {
        final clean = msg.frame.replaceAll(RegExp(r'[\x00-\x1F\x7F-\x9F]'), '').trim();
        if (clean.isNotEmpty) autoSerial = clean;
      }

      // Đồng bộ trạng thái khóa xe thực tế từ MCU (msg.state):
      // - msg.state == BikeState.lock (7): Chắc chắn đang KHÓA AN TOÀN
      // - msg.state đang chạy (parking, drive, super_, standBy, cruiseControl, reverse, turtle): Chắc chắn KHÔNG KHÓA
      // - msg.state == BikeState.off (0): Giữ nguyên cờ khóa trước đó
      final isLockedNow = (msg.state == BikeState.lock);
      final isRunningNow = (msg.state == BikeState.parking ||
                            msg.state == BikeState.drive ||
                            msg.state == BikeState.super_ ||
                            msg.state == BikeState.standBy ||
                            msg.state == BikeState.cruiseControl ||
                            msg.state == BikeState.reverse ||
                            msg.state == BikeState.turtle);
      final updatedIsLocked = isLockedNow ? true : (isRunningNow ? false : state.isLocked);

      state = state.copyWith(
        lastTelemetry: msg,
        trip: currentTrip,
        frameSerial: autoSerial,
        isLocked: updatedIsLocked,
      );
      _telemetry.add(BikeTelemetry(msg, DateTime.now()));
      if (_rssiTracker.smoothedRssi != null) {
        _checkAutoLockAndAlert();
      }
    } catch (e) {
      _decodeFailStreak++;
      dk = 'parse_fail: $e';
      if (_decodeFailStreak >= 3) {
        state = state.copyWith(dashboardEncrypted: true);
      }
    }

    final n = _plainLogCount++;
    final detail = n < 3 || n % 20 == 0;
    BleLogger.instance.event('dashboard_payload', {
      'len': raw.length,
      'hex': detail ? BleLogger.hex(raw, maxBytes: 64) : null,
      'plain': detail ? plainHex : null,
      'dk': detail ? dk : null,
    });
  }

  /// Tự kết nối lại xe lần trước khi mở app.
  Future<bool> tryRestoreLastBike() async {
    if (_restoreBusy) return state.phase == BlePhase.connected;
    if (state.phase == BlePhase.connected || state.phase == BlePhase.connecting) return true;
    _restoreBusy = true;
    try {
      final SharedPreferences prefs;
      try {
        prefs = await _prefs;
      } catch (e, st) {
        await BleLogger.logAppError('prefs_restore', e, st);
        state = state.copyWith(
          phase: BlePhase.disconnected,
          message: 'Không đọc được bộ nhớ app (shared_preferences): $e\n'
              '→ Gỡ app rồi cài lại APK mới.',
        );
        return false;
      }
      final id = prefs.getString(_kLastBikeId);
      if (id == null || id.isEmpty) {
        return false;
      }
      if (state.phase == BlePhase.connected || state.phase == BlePhase.connecting) return true;

      // Đảm bảo đủ quyền BLE trên Android
      await BlePermissions.ensure();

      // Chờ Bluetooth bật nếu vừa mở app
      try {
        if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
          state = state.copyWith(
            phase: BlePhase.connecting,
            message: 'Đang đợi Bluetooth bật…',
          );
          await FlutterBluePlus.adapterState
              .where((s) => s == BluetoothAdapterState.on)
              .first
              .timeout(const Duration(seconds: 4));
        }
      } catch (_) {}

      final name = prefs.getString(_kLastBikeName) ?? 'Xe Dat Bike';
      final savedBikes = state.savedBikes.isNotEmpty
          ? state.savedBikes
          : await VehicleStorageService.instance.loadSavedBikes();
      final matchedSaved = savedBikes
          .where((b) => b.id.toLowerCase() == id.toLowerCase())
          .firstOrNull;
      final resolvedModel = BikeModel.resolve(
        modelString: matchedSaved?.model ?? state.bikeModelCode,
        vinOrSerial: matchedSaved?.frameSerial ?? state.frameSerial,
        deviceName: matchedSaved?.originalAdvName ?? name,
      );
      BluetoothDevice device = BluetoothDevice.fromId(id);
      final idLower = id.toLowerCase();
      final connectedMatch = FlutterBluePlus.connectedDevices
          .where((d) => d.remoteId.str.toLowerCase() == idLower)
          .firstOrNull;
      if (connectedMatch != null) {
        device = connectedMatch;
      } else if (!kIsWeb && Platform.isAndroid) {
        try {
          final bonded = await FlutterBluePlus.bondedDevices;
          final bondedMatch = bonded
              .where((d) => d.remoteId.str.toLowerCase() == idLower)
              .firstOrNull;
          if (bondedMatch != null) device = bondedMatch;
        } catch (_) {}
      } else if ((!kIsWeb && Platform.isIOS)) {
        try {
          final sys = await FlutterBluePlus.systemDevices([
            Guid(Gatt.dashboardService),
            Guid(Gatt.authService),
            Guid(Gatt.infoService),
          ]);
          final sysMatch = sys.where((d) => d.remoteId.str.toLowerCase() == idLower).firstOrNull;
          if (sysMatch != null) device = sysMatch;
        } catch (_) {}
      }

      _reconnectAttempts = 0;
      state = state.copyWith(
        phase: BlePhase.connecting,
        device: device,
        bikeName: matchedSaved?.name ?? name,
        bikeModel: resolvedModel,
        savedBikes: savedBikes,
        activeBikeId: id,
        message: 'Đang kết nối với xe ${matchedSaved?.name ?? name}…',
      );
      unawaited(ForegroundService.start(
        title: 'Dat Bike: $name',
        text: 'Đang duy trì kết nối ngầm & tự động mở khóa...',
      ));
      try {
        final ok = await _establish(device);
        if (ok && state.isAuthorized) {
          await _saveLastBike(device, name);
          _watchConnection(device);
          state = state.copyWith(phase: BlePhase.connected, reconnectAttempt: 0, message: null);
          unawaited(ForegroundService.start(
            title: 'Dat Bike: $name',
            text: 'Đã kết nối Bluetooth — Sẵn sàng điều khiển',
          ));
          return true;
        }
      } catch (e) {
        BleLogger.instance.event('restore_attempt_failed', {'error': '$e'});
      }

      // Xe chưa ở gần hoặc chưa bật nguồn: chuyển sang reconnect loop nếu autoReconnect bật
      if (state.autoReconnect) {
        _scheduleReconnect(device);
      } else {
        state = state.copyWith(
          phase: BlePhase.disconnected,
          message: 'Không tìm thấy xe $name. Bấm "Kết nối lại" khi ở gần xe.',
        );
      }
      return false;
    } finally {
      _restoreBusy = false;
    }
  }

  /// Chờ tối thiểu 100ms kể từ lần gửi lệnh trước để bảo đảm MCU và CAN bus
  /// truyền tin cậy tới BMS, không bị nghẽn mailbox hoặc rớt gói tin BMS.
  Future<void> _throttleCommand() async {
    if (_lastCommandCompletedAt != null) {
      final elapsed = DateTime.now().difference(_lastCommandCompletedAt!);
      const minInterval = Duration(milliseconds: 100);
      if (elapsed < minInterval) {
        final waitMs = minInterval.inMilliseconds - elapsed.inMilliseconds;
        BleLogger.instance.event('cmd_throttle_wait', {'wait_ms': waitMs});
        await Future.delayed(Duration(milliseconds: waitMs));
      }
    }
  }

  /// Chờ nếu đang có lệnh BLE trước đó chưa hoàn tất (tránh văng Exception làm đứt auto-lock).
  Future<void> _waitWhileCommandBusy({int maxWaitMs = 1500}) async {
    var waited = 0;
    while (_isCommandBusy && waited < maxWaitMs) {
      await Future.delayed(const Duration(milliseconds: 50));
      waited += 50;
    }
  }

  /// Lệnh BẬT XE — theo flow app gốc trong btsnoop 16:16:34:
  /// plain '1' (0x31) vào POWER_SWITCH_CHAR khi có session key.
  /// Chỉ gửi khi ĐÃ xác thực. CHẶN khi xe đang KHÓA AN TOÀN.
  Future<void> turnOnBike({bool isAutomation = false}) async {
    _markCommandTimestamp(isAutomation: isAutomation);
    final tele = state.lastTelemetry;
    final isLocked = state.isLocked || tele?.state == BikeState.lock;
    if (isLocked) {
      state = state.copyWith(
          message: 'Xe đang KHÓA AN TOÀN — bấm MỞ KHÓA (hoặc quẹt thẻ NFC) trước khi bật xe');
      BleLogger.instance.event('power_blocked', {
        'reason': 'xe đang khóa an toàn (ARM) — phải mở khóa trước',
      });
      throw Exception('Xe đang khóa an toàn — mở khóa trước khi bật');
    }
    await _waitWhileCommandBusy();
    if (_isCommandBusy) {
      throw Exception('Xe đang xử lý lệnh trước đó, vui lòng thử lại sau 1 giây');
    }
    await _throttleCommand();
    _isCommandBusy = true;
    if (tele != null) {
      tele.state = BikeState.parking;
      state = state.copyWith(lastTelemetry: tele, message: 'Đang mở xe…');
    }
    try {
      await _sendPowerCommand('1', 'MỞ XE');
    } catch (e) {
      if (tele != null) {
        tele.state = BikeState.off;
        state = state.copyWith(lastTelemetry: tele);
      }
      rethrow;
    } finally {
      _isCommandBusy = false;
      _lastCommandCompletedAt = DateTime.now();
    }
  }

  /// Lệnh TẮT XE — plain '0' (0x30) + protected '0'.
  Future<void> turnOffBike({bool isAutomation = false}) async {
    _markCommandTimestamp(isAutomation: isAutomation);
    if (!isAutomation) {
      _walkUpConsumed = true;
      _openedByWalkUp = false;
      _walkUpOpenedAt = null;
      _wasBikeOnForKeepAwake = !_manualLockInProgress;
    } else {
      _wasBikeOnForKeepAwake = false;
    }
    await _waitWhileCommandBusy();
    if (_isCommandBusy) {
      throw Exception('Xe đang xử lý lệnh trước đó, vui lòng thử lại sau 1 giây');
    }
    await _throttleCommand();
    _isCommandBusy = true;
    final tele = state.lastTelemetry;
    if (tele != null) {
      tele.state = BikeState.off;
      state = state.copyWith(lastTelemetry: tele, message: 'Đang tắt xe…');
    }
    try {
      await _sendPowerCommand('0', 'TẮT XE');
      unawaited(
        _archiveCurrentTripIfMeaningful(
          endTimeOverride: _bikeOffSince ?? _lastActiveRideAt ?? DateTime.now(),
        ),
      );
      _recordParkingSnapshot();
    } catch (e) {
      if (tele != null) {
        tele.state = BikeState.parking;
        state = state.copyWith(lastTelemetry: tele);
      }
      rethrow;
    } finally {
      _isCommandBusy = false;
      _lastCommandCompletedAt = DateTime.now();
    }
  }

  Future<void> _sendPowerCommand(String value, String label) async {
    if (!state.isAuthorized || (_sessionKey == null && sendPowerTestOverride == null)) {
      state = state.copyWith(
          message: 'Chưa xác thực phiên — xe sẽ bỏ qua lệnh $label');
      BleLogger.instance.event('power_blocked', {
        'reason': 'chưa authenticate — KHÔNG gửi (tránh xe drop link)',
      });
      throw Exception('Chưa xác thực phiên xe (bật/tắt bị chặn)');
    }

    // KHÓA AN TOÀN KHI ĐANG CHẠY:
    // Tuyệt đối không cho tắt nguồn hoặc khóa xe nếu xe đang lăn bánh (> 0.5 km/h)
    final spd = state.lastTelemetry?.speed ?? 0.0;
    if (value == '0' && spd > 0.5) {
      final warn =
          'Không thể tắt/khóa xe khi xe đang di chuyển (${spd.toStringAsFixed(1)} km/h)!';
      state = state.copyWith(message: warn);
      BleLogger.instance.event('power_command_blocked_safety', {
        'speed': spd,
        'val': value,
        'label': label,
      });
      throw Exception(warn);
    }

    if (sendPowerTestOverride != null) {
      await sendPowerTestOverride!(value, label);
      return;
    }

    final pwrChar = _findPowerCmdChar();
    if (pwrChar == null) {
      throw Exception('Không tìm thấy cổng điều khiển nguồn xe (7f13fe5c)');
    }

    Object? lastErr;
    bool success = false;

    // Cơ chế gửi tin cậy với 2 lần thử (retry 1 lần sau 150ms nếu CoreBluetooth trên iOS bị trễ/busy)
    for (int attempt = 1; attempt <= 2; attempt++) {
      try {
        await _enqueueUserCommand(() async {
          final cnt = _writeCounter;
          final frame = BikeSessionCrypto.buildProtectedWrite(
            sessionKey: _sessionKey!,
            counter: cnt,
            characteristicUuid: pwrChar.uuid.str128,
            data: value.codeUnits,
          );
          await _writeCharSmart(pwrChar, frame, timeout: const Duration(milliseconds: 2000));
          _writeCounter++;
          BleLogger.instance.event('power_command', {
            'target': 'powerOnOffChar (7f13fe5c)',
            'uuid': pwrChar.uuid.str128,
            'val': value,
            'attempt': attempt,
            'counter': cnt,
          });
        }, tag: 'PowerCmd', timeout: const Duration(milliseconds: 2500));
        success = true;
        break;
      } catch (e) {
        lastErr = e;
        BleLogger.instance.event('power_command_retry', {
          'attempt': attempt,
          'val': value,
          'error': '$e',
        });
        if (attempt < 2) {
          await Future.delayed(const Duration(milliseconds: 150));
        }
      }
    }

    if (!success) {
      throw Exception(lastErr ?? 'Không thể gửi lệnh $label tới xe');
    }

    // Cập nhật Optimistic UI ngay lập tức để nút Bật/Tắt phản hồi tức thì (<150ms)
    final curTele = state.lastTelemetry;
    if (curTele != null) {
      curTele.state = (value == '1') ? BikeState.parking : BikeState.off;
    }
    state = state.copyWith(
      lastTelemetry: curTele,
      message: 'Đã gửi lệnh $label',
    );

    // Kích hoạt đọc lại Dashboard sau 250ms để đồng bộ trạng thái thật từ MCU
    Future.delayed(const Duration(milliseconds: 250), () {
      if (state.phase == BlePhase.connected) {
        unawaited(_pollDashboard());
      }
    });
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    await _archiveCurrentTripIfMeaningful(
      endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
    );
    _recordParkingSnapshot();
    TripGpsTracker.instance.setBikeConnected(false);
    TripGpsTracker.instance.stopTracking();
    TripGpsTracker.instance.clear();
    _cancelReconnect();
    _findBikeTimeoutTimer?.cancel();
    _findBikeTimeoutTimer = null;
    _findBikePeriodicTimer?.cancel();
    _findBikePeriodicTimer = null;
    _commandQueue.reset();
    _sessionKey = null;
    _lastRawStatusSig = null;
    _walkUpConsumed = false;
    _openedByWalkUp = false;
    _hasEnteredDriveInSession = false;
    _walkUpOpenedAt = null;
    _rearmFarCounter = 0;
    await _connSub?.cancel();
    _connSub = null;
    await _notifySub?.cancel();
    _notifySub = null;
    for (final d in FlutterBluePlus.connectedDevices) {
      try {
        await d.disconnect();
      } catch (_) {}
    }
    // watcher đã bị huỷ ở trên nên close log tại đây (flush toàn bộ buffer)
    await BleLogger.instance.close();
    unawaited(ForegroundService.stop());
    state = state.copyWith(
      phase: BlePhase.disconnected,
      isAuthorized: false,
      isFindingBike: false,
    );
  }

  /// MỞ KHÓA XE AN TOÀN — disarm eec8fd7f '0' (qua BLE khi còn kết nối;
  /// nếu link đã đứt do khóa → quẹt thẻ NFC lên xe rồi kết nối lại).
  Future<String> unlockBike({bool isAutomation = false}) async {
    _markCommandTimestamp(isAutomation: isAutomation);
    final device = _device;
    if ((device == null && writeSettingTestOverride == null) ||
        state.phase != BlePhase.connected) {
      return 'Xe chưa được kết nối Bluetooth!\n→ Xe đang khóa? Quẹt THẺ NFC lên xe rồi thử lại.';
    }
    if (_isCommandBusy) {
      return 'Xe đang bận xử lý lệnh trước, vui lòng đợi giây lát...';
    }
    final teleLock = state.lastTelemetry?.state == BikeState.lock;
    if (!state.isLocked && !teleLock) {
      BleLogger.instance.event('unlock_skipped', {
        'reason': 'xe đã ở trạng thái mở khóa rồi',
      });
      return 'Xe đã ở trạng thái mở khóa sẵn sàng.';
    }
    try {
      return await setImmobilizer(false, isAutomation: isAutomation);
    } catch (e) {
      return 'Lỗi gửi lệnh mở khóa xe: $e';
    }
  }

  /// KHÓA XE AN TOÀN — QUY TRÌNH CHUẨN (24/10): muốn khóa thì xe phải TẮT.
  /// 1. Guard: không khóa khi đang chạy.
  /// 2. Nếu xe đang BẬT → tự TẮT nguồn, chờ BMS ổn định ~2s.
  /// 3. ARM eec8fd7f '1'. Sau khóa: cần QUẸT THẺ NFC (hoặc app, khi còn
  ///    kết nối) để mở. Còi hú khi xe bị động vào (đá chống).
  Future<String> lockBike({bool isAutomation = false}) async {
    _markCommandTimestamp(isAutomation: isAutomation);
    if (!isAutomation) {
      _walkUpConsumed = true;
      _openedByWalkUp = false;
      _walkUpOpenedAt = null;
    }
    if (!state.bikeModel.supportsImmobilizerLock) {
      return 'Dòng xe ${state.bikeModel.displayName} không hỗ trợ khóa chống trộm điện tử.';
    }
    final device = _device;
    if ((device == null && writeSettingTestOverride == null) ||
        state.phase != BlePhase.connected) {
      return 'Xe chưa được kết nối Bluetooth!';
    }
    if (_isCommandBusy) {
      return 'Xe đang bận xử lý lệnh trước, vui lòng đợi giây lát...';
    }
    final teleLock = state.lastTelemetry?.state == BikeState.lock;
    if (state.isLocked && teleLock) {
      BleLogger.instance.event('lock_skipped', {
        'reason': 'xe đã đang khóa an toàn rồi',
      });
      return 'Xe đã đang khóa an toàn.';
    }
    final spd = state.lastTelemetry?.speed ?? 0.0;
    if (spd > 0.5) {
      return '⚠️ Không thể khóa khi xe đang di chuyển (${spd.toStringAsFixed(1)} km/h)!';
    }
    _manualLockInProgress = true;
    _wasBikeOnForKeepAwake = false;
    try {
      // Bước 1: xe đang bật → tắt nguồn trước (khóa chỉ thực hiện khi xe TẮT)
      if (state.lastTelemetry?.isBikeOn == true) {
        BleLogger.instance.event('lock_flow_auto_off', {'speed': spd});
        try {
          await turnOffBike(isAutomation: isAutomation);
        } catch (e) {
          return 'Không tắt được xe để khóa: $e\n→ Hãy tắt xe thủ công rồi bấm khóa lại.';
        }
        await Future.delayed(const Duration(milliseconds: 700));
      }
      // Bước 2: ARM khóa an toàn
      try {
        return await setImmobilizer(true, isAutomation: isAutomation);
      } catch (e) {
        return 'Lỗi gửi lệnh khóa xe: $e';
      }
    } finally {
      _manualLockInProgress = false;
    }
  }

  /// Đồng bộ giờ hệ thống từ điện thoại gửi thẳng vào màn hình LCD Taplo xe.
  /// Characteristic: Gatt.currentTimeChar (44e2bde6-9cd5-4159-9d43-a3e3f4e9c737).
  /// Payload format: Chuỗi ASCII số GIÂY TRONG NGÀY theo GIỜ LOCAL (0..86399)
  /// = (hour*3600 + minute*60 + second). Chuẩn btsnoop: app gốc gửi "58607"
  /// = 16:16:47 giờ local. ✅ LAB 24/10: gửi epoch đầy đủ → taplo hiển thị
  /// UTC+0 (sai) — format giây-trong-ngày local là ĐÚNG.
  /// Ghi dạng protected write nếu đã có session key, hoặc plain write.
  Future<String> syncTimeWithBike([DateTime? customTime]) async {
    final device = _device;
    if (device == null || state.phase != BlePhase.connected) {
      return 'Xe chưa được kết nối Bluetooth!';
    }

    final localTime = customTime ?? DateTime.now();
    // Firmware hiển thị GIỜ ĐỊA PHƯƠNG: capture app gốc ghi '58607' = 16:16:47
    // local (btsnoop 16:16:34). KHÔNG convert UTC — bản cũ gửi UTC khiến đồng
    // hồ xe lệch -7h (UTC+7).
    final totalSecondsLocal =
        (localTime.hour * 3600) + (localTime.minute * 60) + localTime.second;
    final payload = utf8.encode(totalSecondsLocal.toString());

    final timeChar = _findCharacteristic(Gatt.currentTimeChar);
    if (timeChar == null) {
      BleLogger.instance.event('sync_time_err', {'error': 'Characteristic currentTimeChar not found'});
      return 'Không tìm thấy characteristic đồng bộ giờ trên xe!';
    }

    try {
      if (_sessionKey != null) {
        final cnt = _writeCounter;
        final frame = BikeSessionCrypto.buildProtectedWrite(
          sessionKey: _sessionKey!,
          counter: cnt,
          characteristicUuid: Gatt.currentTimeChar,
          data: payload,
        );
        await _enqueueUserCommand(() async {
          await _writeCharSmart(timeChar, frame, timeout: const Duration(milliseconds: 2000));
          _writeCounter++;
        }, tag: 'SyncTime');
        BleLogger.instance.event('sync_time_success', {
          'type': 'protected',
          'secondsLocal': totalSecondsLocal,
          'timeLocal': localTime.toIso8601String(),
          'counter': cnt,
        });
      } else {
        await _enqueueUserCommand(
          () => _writeCharSmart(timeChar, payload, timeout: const Duration(milliseconds: 2000)),
          tag: 'SyncTime',
        );
        BleLogger.instance.event('sync_time_success', {
          'type': 'plain',
          'secondsLocal': totalSecondsLocal,
          'timeLocal': localTime.toIso8601String(),
        });
      }

      state = state.copyWith(lastTimeSynced: localTime);
      final formattedTime = '${localTime.hour.toString().padLeft(2, '0')}:${localTime.minute.toString().padLeft(2, '0')}:${localTime.second.toString().padLeft(2, '0')}';
      return 'Đã đồng bộ giờ $formattedTime vào màn hình xe thành công!';
    } catch (e) {
      BleLogger.instance.event('sync_time_err', {'error': '$e'});
      return 'Lỗi đồng bộ giờ vào xe: $e';
    }
  }


  Timer? _findBikeTimeoutTimer;
  Timer? _findBikePeriodicTimer;

  /// Phát 1 tiếng còi tìm xe duy nhất: ghi plain `'1'` lên `350d9a82` (`BEEP_ACTIVE`).
  /// Chỉ hoạt động khi xe đã kết nối, xác thực, đứng yên và ĐANG TẮT máy.
  Future<String> findBikeBeep() async {
    _commandQueue.markCommandTimestamp(isAutomation: false);
    final device = _device;
    if (device == null || state.phase != BlePhase.connected || !state.isAuthorized) {
      return 'Xe chưa được kết nối Bluetooth hoặc chưa xác thực!';
    }
    final spd = state.lastTelemetry?.speed ?? 0.0;
    if (spd > 0.5) {
      return 'Chức năng tìm xe không khả dụng khi xe đang di chuyển!';
    }
    if (state.lastTelemetry?.isBikeOn == true) {
      return 'Còi tìm xe chỉ hoạt động khi xe đang TẮT máy (theo cơ chế firmware Dat Bike).';
    }
    final ok = await _sendFindBikeHonk();
    return ok
        ? 'Đã phát 1 tiếng còi tìm xe.'
        : 'Không thể phát còi tìm xe (không tìm thấy cổng 350d9a82 hoặc lỗi BLE).';
  }

  /// Bắt đầu phát còi tìm xe lặp lại theo chu kỳ — mỗi nhịp gửi đúng 1 gói plain `'1'` lên `350d9a82`.
  /// Chỉ cho phép khi xe ĐANG TẮT máy.
  Future<String> findBike({Duration timeout = const Duration(seconds: 10)}) async {
    _commandQueue.markCommandTimestamp(isAutomation: false);
    final device = _device;
    if (device == null || state.phase != BlePhase.connected || !state.isAuthorized) {
      return 'Xe chưa được kết nối Bluetooth hoặc chưa xác thực!';
    }
    final spd = state.lastTelemetry?.speed ?? 0.0;
    if (spd > 0.5) {
      return 'Chức năng tìm xe không khả dụng khi xe đang di chuyển!';
    }
    if (state.lastTelemetry?.isBikeOn == true) {
      return 'Còi tìm xe chỉ hoạt động khi xe đang TẮT máy (theo cơ chế firmware Dat Bike)';
    }

    _findBikeTimeoutTimer?.cancel();
    _findBikePeriodicTimer?.cancel();

    state = state.copyWith(isFindingBike: true, message: 'Đang phát còi tìm xe…');
    BleLogger.instance.event('find_bike_start', {
      'timeout_s': timeout.inSeconds,
      'mode': 'honk',
    });

    const intervalMs = 1500;

    await _sendFindBikeHonk();

    _findBikePeriodicTimer = Timer.periodic(const Duration(milliseconds: intervalMs), (timer) async {
      if (!state.isFindingBike || _honkBusy) return;
      _honkBusy = true;
      try {
        await _sendFindBikeHonk();
      } catch (e) {
        BleLogger.instance.event('find_bike_tick_err', {'error': '$e'});
      } finally {
        _honkBusy = false;
      }
    });

    _findBikeTimeoutTimer = Timer(timeout, () {
      stopFindBike();
    });
    return 'Đang phát còi tìm xe trong ${timeout.inSeconds}s.';
  }

  /// Dừng phát tín hiệu tìm xe.
  Future<String> stopFindBike() async {
    _commandQueue.markCommandTimestamp(isAutomation: false);
    _findBikeTimeoutTimer?.cancel();
    _findBikeTimeoutTimer = null;
    _findBikePeriodicTimer?.cancel();
    _findBikePeriodicTimer = null;
    if (state.isFindingBike) {
      state = state.copyWith(isFindingBike: false, message: 'Đã dừng tìm xe');
      BleLogger.instance.event('find_bike_stop', {});
    }
    return 'Đã dừng tìm xe.';
  }

  bool _honkBusy = false;

  /// 1 tiếng còi tìm xe = 1 gói PLAIN `'1'` duy nhất lên `350d9a82` (`BEEP_ACTIVE`).
  Future<bool> _sendFindBikeHonk() async {
    final sw = _findCharacteristic(Gatt.findBikeChar);
    if (sw == null) {
      BleLogger.instance.event('find_bike_honk_err',
          {'target': 'findBikeChar', 'error': 'char not found'});
      return false;
    }
    try {
      await _enqueueUserCommand(
        () => _writeCharSmart(sw, '1'.codeUnits, timeout: const Duration(milliseconds: 1500)),
        tag: 'FindBikeHonk',
        timeout: const Duration(milliseconds: 1800),
      );
      BleLogger.instance.event('find_bike_honk', {
        'target': 'findBikeChar (350d9a82)',
      });
      return true;
    } catch (e) {
      BleLogger.instance.event('find_bike_honk_err',
          {'target': 'findBikeChar', 'error': '$e'});
      return false;
    }
  }

  /// Giải mã & xác thực `versionUUID` (pairingToken) theo thứ tự ưu tiên:
  /// 1. [explicitToken] truyền trực tiếp (nếu có)
  /// 2. [overrideToken] do người dùng cấu hình (cho firmware tương lai 1.16.0+)
  /// 3. Bảng [Gatt.pairingTokenForFirmware] theo [firmwareVersion] đọc từ `d1da175e`
  /// Trả về `null` nếu [firmwareVersion] là phiên bản tương lai chưa biết và không có override.
  @visibleForTesting
  static String? resolvePairingToken({
    String? explicitToken,
    String? overrideToken,
    String? firmwareVersion,
  }) {
    if (explicitToken != null && explicitToken.trim().isNotEmpty) {
      return explicitToken.trim();
    }
    if (overrideToken != null && overrideToken.trim().isNotEmpty) {
      return overrideToken.trim();
    }
    if (firmwareVersion != null && firmwareVersion.trim().isNotEmpty) {
      return Gatt.pairingTokenForFirmware(firmwareVersion);
    }
    return Gatt.defaultPairingToken;
  }

  /// Thực thi xác thực Legacy Auth cho firmware cũ (< SECURE_FW_THRESHOLD) trên `4cb05df8`.
  Future<bool> _executeLegacyHandshake({
    required BluetoothCharacteristic legacyAuthChar,
    required String password,
    BluetoothDevice? targetDevice,
  }) async {
    BleLogger.instance.event('legacy_handshake_start', {
      'has_password': password.isNotEmpty,
      'device': targetDevice?.remoteId.str,
    });

    try {
      // 1. Đọc 16 byte challenge từ LEGACY_APP_AUTH (4cb05df8) qua _commandQueue
      List<int> challenge = Uint8List(0);
      try {
        challenge = await _enqueueGatt(
          () => legacyAuthChar.read().timeout(
            const Duration(milliseconds: 1000),
            onTimeout: () => Uint8List(0),
          ),
          timeout: const Duration(milliseconds: 1500),
        );
      } catch (e) {
        if (_isAuthError(e) && targetDevice != null) {
          await _ensureBonded(targetDevice, reason: 'legacy auth cần link mã hoá');
          try {
            challenge = await _enqueueGatt(
              () => legacyAuthChar.read().timeout(
                const Duration(milliseconds: 1000),
                onTimeout: () => Uint8List(0),
              ),
              timeout: const Duration(milliseconds: 1500),
            );
          } catch (_) {}
        }
      }

      BleLogger.instance.event('legacy_handshake_challenge', {
        'len': challenge.length,
      });

      if (challenge.length < 15) {
        BleLogger.instance.event('legacy_handshake_err', {
          'error': 'Challenge nhận được < 15 byte (${challenge.length})',
        });
        return false;
      }

      final pwToUse = password.isNotEmpty ? password : '0';
      final response16 = BikeSessionCrypto.computeLegacyAuthResponse(
        password: pwToUse,
        challenge16: Uint8List.fromList(challenge),
      );

      // 2. Ghi 16 byte response lên 4cb05df8 qua _commandQueue
      await _enqueueGatt(
        () => legacyAuthChar
            .write(response16, withoutResponse: false)
            .timeout(const Duration(milliseconds: 1000)),
        timeout: const Duration(milliseconds: 1500),
      );

      await Future.delayed(const Duration(milliseconds: 60));

      // 3. Đọc lại để kiểm tra xác thực
      final verify = await _enqueueGatt(
        () => legacyAuthChar.read().timeout(
          const Duration(milliseconds: 1000),
          onTimeout: () => Uint8List(0),
        ),
        timeout: const Duration(milliseconds: 1500),
      );

      final isSuccess = verify.isNotEmpty &&
          (verify.length >= 16 ? verify[15] == Gatt.authStatusOk : verify[0] != 0);

      BleLogger.instance.event('legacy_handshake_verify', {
        'len': verify.length,
        'success': isSuccess,
      });

      if (isSuccess) {
        _sessionKey = null;
        state = state.copyWith(
          phase: BlePhase.connected,
          isAuthorized: true,
          isLegacyAuth: true,
          dashboardEncrypted: false,
          sessionKey: null,
          message: 'Đã xác thực thành công (Legacy Auth)',
        );
        return true;
      }
      return false;
    } catch (e) {
      BleLogger.instance.event('legacy_handshake_failed', {'error': '$e'});
      return false;
    }
  }

  /// Quy trình xác thực 2 yếu tố xác định (100% deterministic) theo đúng `BLEAuth.cpp`
  /// của stock firmware `1.14.0`, `1.14.1`, `1.15.0`:
  ///
  /// - Tạm dừng `_pollTimer` trong suốt phiên auth/resync và tuần tự hóa toàn bộ GATT
  ///   read/write qua `_commandQueue`.
  /// - KHÔNG bỏ qua auth trên kết nối mới (firmware luôn reset `isAuthenticated`,
  ///   `isAppVerified`, `sessionKey`, `writeCounter`, `readCounter` mỗi `onConnect`).
  /// - **Flow A (Reconnect — có mật khẩu đã lưu, KHÔNG cần NFC):**
  ///   1. `READ c8eaf27b` → 4B `u32le`, `challenge = u32le >>> 1`.
  ///   2. `WRITE c8eaf27b` ← 64B lowercase hex `SHA256(decimal(challenge) + pw)`.
  ///   3. `READ c8eaf27b` → xác nhận `(u32le & 1) == 1` (`isAuthenticated == 1`).
  ///   4. `READ 5e9a2c71` → lưu `preWriteNonce15 = bytes[0..14]`.
  ///   5. `WRITE 5e9a2c71` ← 16B `HMAC-SHA256(versionUUID, 'DBauth' || preWriteNonce15)[0..15]`.
  ///   6. Xác nhận `isAppVerified == 1` bằng `READ 91e84eb0 == [0x01]` (KHÔNG ghi đè `preWriteNonce15`!).
  ///   7. Derive `sessionKey = HKDF(versionUUID || pw, salt = preWriteNonce15, info = 'DBsess1')`.
  ///   8. Xác minh nghiêm ngặt gói Dashboard 41B: kiểm tra giới hạn vật lý + `readCounter` đơn điệu
  ///      (KHÔNG ghi đồng hồ `44e2bde6`, KHÔNG dùng oracle `c2 != c1`).
  /// - **Flow B (First-Time Pairing — đăng ký mật khẩu mới ≤20B ASCII trong cửa sổ NFC):**
  ///   1. `READ 5e9a2c71` → `nonce15A`; `WRITE 5e9a2c71` ← HMAC → `isAppVerified = 1`.
  ///   2. `WRITE c8eaf27b` ← `newPw` (≤20B ASCII); `READ c8eaf27b` → xác nhận `isAuthenticated == 1`.
  ///   3. `READ 5e9a2c71` → lưu `nonce15B`; `WRITE 5e9a2c71` ← HMAC → xe derive `sessionKey` với `nonce15B`.
  ///   4. Xác nhận `READ 91e84eb0 == [0x01]`, derive `sessionKey` bằng `nonce15B`, xác minh Dashboard 41B,
  ///      lưu `newPw` vào `FlutterSecureStorage`.
  Future<bool> authenticateSession({
    BluetoothDevice? targetDevice,
    List<BluetoothCharacteristic>? chars,
    String? pairingToken,
    String? password,
    bool forceRegister = false,
  }) async {
    final effectiveChars = (chars != null && chars.isNotEmpty)
        ? chars
        : state.characteristics;

    final dev = targetDevice ?? state.device;

    // Tạm dừng poll timer trong suốt quá trình auth/resync để tránh xung đột GATT
    final hadPollTimer = _pollTimer != null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _authInProgress = true;

    try {
      if (effectiveChars.isEmpty) {
        BleLogger.instance.event('auto_handshake_err', {'error': 'Danh sách characteristics rỗng'});
        return false;
      }

      BluetoothCharacteristic? find(String uuid) {
        final clean = uuid.toLowerCase().replaceAll('-', '');
        for (final c in effectiveChars) {
          if (c.uuid.str128.toLowerCase().replaceAll('-', '') == clean) return c;
        }
        return null;
      }

      Future<List<int>> qRead(
        BluetoothCharacteristic c, {
        int timeoutMs = 1000,
      }) async {
        try {
          return await _enqueueGatt(
            () => c.read().timeout(
              Duration(milliseconds: timeoutMs),
              onTimeout: () => Uint8List(0),
            ),
            timeout: Duration(milliseconds: timeoutMs + 500),
          );
        } catch (e) {
          if (_isAuthError(e) && dev != null) {
            await _ensureBonded(dev, reason: 'auth GATT yêu cầu link mã hoá');
            return await _enqueueGatt(
              () => c.read().timeout(
                Duration(milliseconds: timeoutMs),
                onTimeout: () => Uint8List(0),
              ),
              timeout: Duration(milliseconds: timeoutMs + 500),
            );
          }
          rethrow;
        }
      }

      Future<void> qWrite(
        BluetoothCharacteristic c,
        List<int> data, {
        int timeoutMs = 1000,
      }) async {
        try {
          await _enqueueGatt(
            () => c.write(data, withoutResponse: false).timeout(
              Duration(milliseconds: timeoutMs),
            ),
            timeout: Duration(milliseconds: timeoutMs + 500),
          );
        } catch (e) {
          if (_isAuthError(e) && dev != null) {
            await _ensureBonded(dev, reason: 'auth write yêu cầu link mã hoá');
            await _enqueueGatt(
              () => c.write(data, withoutResponse: false).timeout(
                Duration(milliseconds: timeoutMs),
              ),
              timeout: Duration(milliseconds: timeoutMs + 500),
            );
            return;
          }
          rethrow;
        }
      }

      // Đọc firmware version từ d1da175e nếu chưa có trong state
      var fwVersion = state.firmwareVersion;
      if (fwVersion == null || fwVersion.trim().isEmpty) {
        final fwChar = find(Gatt.firmwareVersion);
        if (fwChar != null) {
          try {
            final fwRaw = await qRead(fwChar, timeoutMs: 1200);
            final parsed = BleLogger.tryUtf8(fwRaw)?.trim();
            if (parsed != null && parsed.isNotEmpty) {
              fwVersion = parsed;
              state = state.copyWith(firmwareVersion: fwVersion);
            }
          } catch (_) {}
        }
      }

      // Tra cứu versionUUID (pairingToken): override > map theo firmwareVersion
      final storedOverride = state.pairingTokenOverride ??
          await VehicleStorageService.instance.getPairingTokenOverride();
      final token = resolvePairingToken(
        explicitToken: pairingToken,
        overrideToken: storedOverride,
        firmwareVersion: fwVersion,
      );

      if (token == null) {
        final errMsg =
            'Firmware xe "$fwVersion" chưa có Pairing Token tương ứng trong app. '
            'Vui lòng nhập Pairing Token tùy chỉnh trong Cài đặt để kết nối firmware mới.';
        BleLogger.instance.event('auto_handshake_unknown_firmware', {
          'firmware_version': fwVersion,
        });
        state = state.copyWith(
          isAuthorized: false,
          sessionKey: null,
          message: errMsg,
        );
        return false;
      }

      // Thu thập mật khẩu ứng viên từ FlutterSecureStorage (KHÔNG đọc plaintext SharedPreferences)
      final candidatePasswords = <String>{};
      if (password != null && password.isNotEmpty) candidatePasswords.add(password);
      if (dev != null) {
        final perBikePw =
            await VehicleStorageService.instance.getBikePassword(dev.remoteId.str);
        if (perBikePw != null && perBikePw.isNotEmpty) {
          candidatePasswords.add(perBikePw);
        }
      }
      final allStoredPws =
          await VehicleStorageService.instance.getAllStoredPasswords();
      candidatePasswords.addAll(allStoredPws);

      final hasStoredPassword = candidatePasswords.isNotEmpty;

      BleLogger.instance.event('auto_handshake_start', {
        'firmware_version': fwVersion ?? 'unknown',
        'has_override_token': storedOverride != null && storedOverride.isNotEmpty,
        'candidates_count': candidatePasswords.length,
        'chars_count': effectiveChars.length,
        'has_stored': hasStoredPassword,
        'force_register': forceRegister,
      });

      final authChar = find(Gatt.authorizationChar);
      final legacyAuthChar = find(Gatt.legacyAppAuthChar);
      final appAuthChar = find(Gatt.appAuthChar);
      final verifiedFlagChar = find(Gatt.authFeatureFlagChar);
      final dashChar = find(Gatt.dashboardCharacteristic);

      // Legacy Auth CHỈ kích hoạt khi hoàn toàn không có 5e9a2c71 mà chỉ có 4cb05df8
      if (authChar == null && legacyAuthChar != null) {
        BleLogger.instance.event('auto_handshake_route', {'engine': 'legacy_auth'});
        final legacyPw = candidatePasswords.isNotEmpty ? candidatePasswords.first : '';
        return await _executeLegacyHandshake(
          legacyAuthChar: legacyAuthChar,
          password: legacyPw,
          targetDevice: dev,
        );
      }

      if (authChar == null || appAuthChar == null) {
        BleLogger.instance.event('auto_handshake_err', {
          'error': 'Thiếu AUTHORIZATION_CHAR (5e9a2c71) hoặc APP_AUTH_CHAR (c8eaf27b)',
        });
        return false;
      }

      /// Helper: đọc `5e9a2c71` lấy `preWriteNonce15`, ghi HMAC(token, 'DBauth' || preWriteNonce15),
      /// và xác nhận `isAppVerified == 1` qua `READ 91e84eb0 == [0x01]` (KHÔNG ghi đè `preWriteNonce15`!).
      Future<Uint8List?> performAppVerifyExchange() async {
        final raw16 = await qRead(authChar, timeoutMs: 1000);
        if (raw16.length != 16) {
          BleLogger.instance.event('auto_handshake_nonce_len_err', {'len': raw16.length});
          return null;
        }
        final preWriteNonce15 = Uint8List.fromList(raw16.sublist(0, 15));
        final resp16 = BikeSessionCrypto.computeAuthResponse(
          pairingToken: token,
          nonce15: preWriteNonce15,
        );
        await qWrite(authChar, resp16, timeoutMs: 1000);
        await Future.delayed(const Duration(milliseconds: 60));

        // Ưu tiên xác nhận qua READ 91e84eb0 == [0x01] để không làm xe xoay lại nonce15
        bool verified = false;
        if (verifiedFlagChar != null) {
          try {
            final flagRaw = await qRead(verifiedFlagChar, timeoutMs: 800);
            verified = flagRaw.isNotEmpty && flagRaw[0] == Gatt.authStatusOk;
            BleLogger.instance.event('auto_handshake_app_verified_flag', {
              'verified': verified,
              'len': flagRaw.length,
            });
          } catch (e) {
            BleLogger.instance.event('auto_handshake_flag_read_err', {'error': '$e'});
          }
        } else {
          // Fallback nếu 91e84eb0 không tồn tại: đọc byte[15] của 5e9a2c71 và BỎ QUA nonce mới!
          final post = await qRead(authChar, timeoutMs: 800);
          verified = post.length == 16 && post[15] == Gatt.authStatusOk;
          BleLogger.instance.event('auto_handshake_app_verified_fallback', {
            'verified': verified,
          });
        }
        return verified ? preWriteNonce15 : null;
      }

      /// Helper: xác minh sessionKey nghiêm ngặt qua 2 lần đọc Dashboard 41B
      /// (KHÔNG ghi `44e2bde6`, KHÔNG chấp nhận chỉ vì `c2 != c1`).
      Future<bool> verifySessionWithDashboard(Uint8List sk) async {
        if (dashChar == null) return false;
        try {
          await Future.delayed(const Duration(milliseconds: 80));
          final r1 = await qRead(dashChar, timeoutMs: 1200);
          final c1 = BikeSessionCrypto.extractReadCounter(r1);
          final v1 = _isValidTelemetry(sk, r1);
          if (!v1) {
            // Thử đọc thêm 1 gói sau 150ms trong trường hợp gói đầu chưa sẵn sàng
            await Future.delayed(const Duration(milliseconds: 150));
            final rRetry = await qRead(dashChar, timeoutMs: 1200);
            final cRetry = BikeSessionCrypto.extractReadCounter(rRetry);
            final vRetry = _isValidTelemetry(
              sk,
              rRetry,
              previousCounter: c1 >= 0 ? c1 : null,
            );
            BleLogger.instance.event('auto_handshake_session_verify', {
              'c1': c1,
              'c2': cRetry,
              'valid': vRetry,
            });
            return vRetry;
          }

          // Đọc gói thứ 2 để xác nhận readCounter tăng đơn điệu + telemetry vẫn hợp lệ
          await Future.delayed(const Duration(milliseconds: 120));
          final r2 = await qRead(dashChar, timeoutMs: 1200);
          final c2 = BikeSessionCrypto.extractReadCounter(r2);
          final v2 = _isValidTelemetry(sk, r2, previousCounter: c1);
          BleLogger.instance.event('auto_handshake_session_verify', {
            'c1': c1,
            'c2': c2,
            'valid': v1 && v2,
          });
          return v1 && v2;
        } catch (e) {
          BleLogger.instance.event('auto_handshake_session_verify_err', {'error': '$e'});
          return false;
        }
      }

      bool live = false;
      String livePw = '';
      Uint8List? liveKey;

      // =========================================================================
      // FLOW A — RECONNECT (đã có mật khẩu lưu, KHÔNG cần NFC)
      // =========================================================================
      if (hasStoredPassword && !forceRegister) {
        BleLogger.instance.event('auto_handshake_flow', {'flow': 'A_reconnect'});
        String? matchedPw;
        var challengeRaw = await qRead(appAuthChar, timeoutMs: 1000);

        if (challengeRaw.length >= 4) {
          for (final candidatePw in candidatePasswords) {
            final hex64 = BikeSessionCrypto.computeAppAuthChallengeResponse(
              challengeRaw: challengeRaw,
              password: candidatePw,
            );
            await qWrite(appAuthChar, ascii.encode(hex64), timeoutMs: 1000);
            await Future.delayed(const Duration(milliseconds: 50));
            final ack = await qRead(appAuthChar, timeoutMs: 1000);
            final isAuth = ack.length >= 4 && (ack[0] & 1) == 1;
            BleLogger.instance.event('auto_handshake_flow_a_auth_check', {
              'authenticated': isAuth,
            });
            if (isAuth) {
              matchedPw = candidatePw;
              break;
            }
            if (ack.length >= 4) {
              challengeRaw = ack;
            }
          }
        }

        if (matchedPw != null) {
          // Bước A4..A7: trao đổi 5e9a2c71 với pre-write nonce15 và xác nhận qua 91e84eb0
          final preWriteNonce15 = await performAppVerifyExchange();
          if (preWriteNonce15 != null) {
            final sk = BikeSessionCrypto.deriveSessionKey(
              pairingToken: token,
              password: matchedPw,
              challenge: preWriteNonce15,
            );
            _writeCounter = 0;
            _dashboardFailStreak = 0;
            live = await verifySessionWithDashboard(sk);
            if (live) {
              livePw = matchedPw;
              liveKey = sk;
            }
          }
        }
      }

      // =========================================================================
      // FLOW B — FIRST-TIME PAIRING (đăng ký mật khẩu mới, cần cửa sổ NFC)
      // =========================================================================
      if (!live && (!hasStoredPassword || forceRegister)) {
        BleLogger.instance.event('auto_handshake_flow', {'flow': 'B_first_pair'});

        // Bước B1: xác minh ứng dụng trước (isAppVerified = 1)
        final nonceA = await performAppVerifyExchange();
        if (nonceA == null) {
          state = state.copyWith(
            isAuthorized: false,
            sessionKey: null,
            message:
                'Xe từ chối xác thực ứng dụng (Pairing Token không khớp với firmware ${fwVersion ?? "hiện tại"}).',
          );
          return false;
        }

        // Bước B2: ghi mật khẩu mới (≤20 ASCII) lên c8eaf27b để xe lưu NVS & bật isAuthenticated = 1
        final rawNewPw = (password != null && password.trim().isNotEmpty)
            ? password.trim()
            : () {
                const chars =
                    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
                final rng = Random.secure();
                return List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join();
              }();
        final newPw =
            rawNewPw.length > 20 ? rawNewPw.substring(0, 20) : rawNewPw;

        await qWrite(appAuthChar, ascii.encode(newPw), timeoutMs: 1000);
        await Future.delayed(const Duration(milliseconds: 80));
        final ack = await qRead(appAuthChar, timeoutMs: 1000);
        final isAuth = ack.length >= 4 && (ack[0] & 1) == 1;
        BleLogger.instance.event('auto_handshake_flow_b_register_check', {
          'authenticated': isAuth,
        });

        if (!isAuth) {
          state = state.copyWith(
            isAuthorized: false,
            sessionKey: null,
            message:
                'Xe chưa mở cửa sổ ghép nối — vui lòng quẹt thẻ NFC / bật xe rồi thử kết nối lại.',
          );
          return false;
        }

        // Bước B3: trao đổi 5e9a2c71 lần 2 -> lúc này cả 2 cờ đều = 1, xe derive sessionKey bằng nonceB!
        await Future.delayed(const Duration(milliseconds: 60));
        final nonceB = await performAppVerifyExchange();
        if (nonceB != null) {
          final sk = BikeSessionCrypto.deriveSessionKey(
            pairingToken: token,
            password: newPw,
            challenge: nonceB,
          );
          _writeCounter = 0;
          _dashboardFailStreak = 0;
          live = await verifySessionWithDashboard(sk);
          if (live) {
            livePw = newPw;
            liveKey = sk;
          }
        }
      }

      if (live && liveKey != null) {
        if (livePw.isNotEmpty && dev != null) {
          await VehicleStorageService.instance
              .setBikePassword(dev.remoteId.str, livePw);
        }
        _sessionKey = liveKey;
        state = state.copyWith(
          phase: BlePhase.connected,
          isAuthorized: true,
          isLegacyAuth: false,
          sessionKey: liveKey,
          message: 'Đã xác thực phiên xe — sẵn sàng điều khiển',
        );
        BleLogger.instance.event('auto_handshake_success', {
          'firmware_version': fwVersion ?? 'unknown',
        });
        return true;
      }

      _sessionKey = null;
      final msg = hasStoredPassword
          ? 'Xác thực phiên thất bại với mật khẩu đã lưu. '
              'Vui lòng quẹt thẻ NFC vào xe hoặc chọn "Quên xe" để ghép nối lại.'
          : 'Không thể hoàn tất xác thực phiên xe — vui lòng quẹt thẻ NFC vào xe và thử lại.';
      state = state.copyWith(
        isAuthorized: false,
        sessionKey: null,
        message: msg,
      );
      BleLogger.instance.event('auto_handshake_failed_not_live', {
        'firmware_version': fwVersion ?? 'unknown',
      });
      return false;
    } catch (e) {
      BleLogger.instance.event('auto_handshake_failed', {'error': '$e'});
      return false;
    } finally {
      _authInProgress = false;
      if (hadPollTimer &&
          !_otaInProgress &&
          _dashChar != null &&
          state.phase == BlePhase.connected &&
          _pollTimer == null) {
        _pollTimer = Timer.periodic(
          Duration(milliseconds: Gatt.dashboardPollMs),
          (_) => _pollDashboard(),
        );
      }
    }
  }

  /// Lỗi "cần mã hoá link": Android code 137 (GATT_ERROR) hoặc ATT 0x05
  /// Insufficient Authentication — app gốc gặp y hệt trong btsnoop trước khi bond.
  bool _isAuthError(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('137') ||
        s.contains('insufficient') ||
        s.contains('gatt_auth') ||
        s.contains('auth_fail');
  }

  /// Bond (ghép nối+mã hoá) với xe — app gốc bond ngay sau discovery
  /// (btsnoop 16:16:15-17, bonding state 11→12). Trả về true nếu đã bond.
  Future<bool> _ensureBonded(BluetoothDevice device, {String reason = ''}) async {
    if (kIsWeb || !Platform.isAndroid) {
      // Trên iOS, CoreBluetooth tự động quản lý ghép đôi/mã hoá link ở cấp OS.
      return true;
    }
    BleLogger.instance.event('bond_start', {'reason': reason});
    try {
      final currentBond = await device.bondState.first.timeout(
        const Duration(milliseconds: 1200),
        onTimeout: () => BluetoothBondState.none,
      );
      if (currentBond == BluetoothBondState.bonded) {
        BleLogger.instance.event('bond_already_bonded', {});
        return true;
      }
      await device.createBond();
      BleLogger.instance.event('bond_created', {});
      return true;
    } catch (e) {
      BleLogger.instance.event('bond_failed', {'error': '$e'});
      return false;
    }
  }


  /// Quên xe đã nhớ (unpair logic) — xoá cả bond hệ thống nếu có và xoá trạng thái.
  Future<void> forgetBike() async {
    _manualDisconnect = true;
    _cancelTripLifecycleTimers();
    await _archiveCurrentTripIfMeaningful(
      endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
    );
    TripGpsTracker.instance.setBikeConnected(false);
    _cancelReconnect();
    _findBikeTimeoutTimer?.cancel();
    _findBikeTimeoutTimer = null;
    _findBikePeriodicTimer?.cancel();
    _findBikePeriodicTimer = null;
    _commandQueue.reset();
    _sessionKey = null;

    final prefs = await _prefs;
    final savedId = prefs.getString(_kLastBikeId);
    final d = _device ?? (savedId != null ? BluetoothDevice.fromId(savedId) : null);
    if (d != null) {
      BleLogger.instance.event('forget_bike', {'device_id': d.remoteId.str});
      try {
        await d.removeBond();
      } catch (_) {}
      try {
        await d.disconnect();
      } catch (_) {}
    }
    for (final dev in FlutterBluePlus.connectedDevices) {
      try {
        await dev.disconnect();
      } catch (_) {}
    }

    await _connSub?.cancel();
    _connSub = null;
    await _notifySub?.cancel();
    _notifySub = null;

    List<SavedBike> remainingBikes = const [];
    if (savedId != null) {
      remainingBikes = await VehicleStorageService.instance.removeBike(savedId);
    }

    await prefs.remove(_kLastBikeId);
    await prefs.remove(_kLastBikeName);

    await BleLogger.instance.close();
    unawaited(ForegroundService.stop());

    String? nextId;
    String? nextName;
    if (remainingBikes.isNotEmpty) {
      final nextBike = remainingBikes.firstWhere((b) => b.isDefault, orElse: () => remainingBikes.first);
      nextId = nextBike.id;
      nextName = nextBike.name;
      await prefs.setString(_kLastBikeId, nextId);
      await prefs.setString(_kLastBikeName, nextName);
    }

    state = BleState(
      phase: BlePhase.idle,
      message: 'Đã xóa thông tin xe',
      device: null,
      bikeName: nextName,
      activeBikeId: nextId,
      savedBikes: remainingBikes,
    );
  }

  // ------------------------------------------------------------------
  // Reconnect
  // ------------------------------------------------------------------

  void _watchConnection(BluetoothDevice device) {
    _connSub?.cancel();
    _connSub = FlutterBluePlus.events.onConnectionStateChanged.listen((e) async {
      if (e.device.remoteId != device.remoteId) return;
      if (e.connectionState == BluetoothConnectionState.disconnected) {
        BleLogger.instance.event('disconnected', {
          'device_id': device.remoteId.str,
          'manual': _manualDisconnect,
        });
        // HỦY NGAY subscription watcher để không bị trigger lặp lại khi các lệnh reconnect thất bại
        _connSub?.cancel();
        _connSub = null;

        _pollTimer?.cancel(); // hết poll spam 'device is not connected'
        _pendingForceRssiRead = false;
        _notifySub?.cancel();
        _notifySub = null;
        _dashChar = null;
        _sessionKey = null;
        _writeCounter = 0;
        _dashboardFailStreak = 0;
        _decodeFailStreak = 0;
        _resetProximitySession();
        _batteryChar = null;
        _batteryPollCounter = 0;
        _handleConnectionLost(manual: _manualDisconnect);
        _recordParkingSnapshot();

        if (_manualDisconnect) {
          // Recovery-disconnect không đóng logger (log giữa chừng phải còn
          // sống để chẩn đoán) — chỉ disconnect chủ động của user mới đóng.
          if (!_recoveryDisconnect) {
            await BleLogger.instance.close();
          }
          return;
        }

        final wasBikeOn = state.lastTelemetry?.isBikeOn == true;
        _reconnectAttempts = 0;
        state = state.copyWith(
          phase: BlePhase.reconnecting,
          reconnectAttempt: 0,
          isAuthorized: false,
          sessionKey: null,
          dashboardEncrypted: false,
          message: (wasBikeOn && state.antiForgetAlert)
              ? '⚠️ CẢNH BÁO AN TOÀN: Xe vẫn đang BẬT nguồn khi ngắt kết nối! Hãy kiểm tra xe ngay.'
              : null,
        );

        _scheduleReconnect(device);
      }
    });
  }

  void _scheduleReconnect(BluetoothDevice device) {
    if (_manualDisconnect) return;
    // Khi Bluetooth đang tắt: dừng hẹn giờ chờ listener _watchAdapterState tự khôi phục khi bật lại
    if (!kIsWeb &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on &&
        FlutterBluePlus.adapterStateNow != BluetoothAdapterState.unknown) {
      BleLogger.instance.event('reconnect_paused_bt_off', {
        'adapter_state': FlutterBluePlus.adapterStateNow.name,
      });
      state = state.copyWith(
        phase: BlePhase.disconnected,
        message: 'Bluetooth đang tắt — sẽ tự kết nối lại ngay khi bạn bật Bluetooth.',
      );
      return;
    }
    // Android/firewall có thể bắn NHIỀU disconnect event cho 1 lần đứt —
    // nếu timer reconnect đang chờ thì bỏ qua event trùng (tránh đếm khống).
    if (_reconnectPending) {
      BleLogger.instance.event('reconnect_debounced', {});
      return;
    }
    if (!state.autoReconnect) {
      BleLogger.instance.event('auto_reconnect_disabled', {});
      state = state.copyWith(
        phase: BlePhase.disconnected,
        message: 'Đã dừng kết nối. Bấm "Kết nối lại" để kết nối với xe.',
      );
      return;
    }
    _reconnectAttempts++;

    final maxAttempts = state.continuousScan ? 999999 : state.reconnectMaxAttempts;
    if (_reconnectAttempts > maxAttempts) {
      _reconnectPending = false;
      _cancelReconnect();
      unawaited(ForegroundService.stop());
      state = state.copyWith(
        phase: BlePhase.disconnected,
        reconnectAttempt: _reconnectAttempts,
        message: 'Đã dừng tìm xe sau $maxAttempts lần thử. Hãy đến gần xe và bấm "Kết nối lại".',
      );
      BleLogger.instance.event('reconnect_limit_reached', {'max': maxAttempts});
      return;
    }

    int delay = state.reconnectIntervalSeconds > 0
        ? state.reconnectIntervalSeconds
        : ((_reconnectAttempts <= _backoff.length) ? _backoff[_reconnectAttempts - 1] : 30);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS && state.autoReconnect) {
      delay = min(delay, 2);
    } else if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android && state.autoReconnect) {
      delay = min(delay, 3);
    }

    _reconnectPending = true;
    final maxLabel = state.continuousScan ? 'liên tục' : 'lần $_reconnectAttempts/$maxAttempts';
    state = state.copyWith(
      phase: BlePhase.reconnecting,
      reconnectAttempt: _reconnectAttempts,
      message: 'Mất kết nối — thử lại sau ${delay}s ($maxLabel)',
    );
    unawaited(ForegroundService.start(
      title: 'Dat Bike: ${state.bikeName ?? device.platformName}',
      text: 'Đang thử kết nối lại ($maxLabel)...',
    ));
    BleLogger.instance
        .event('reconnect_scheduled', {'attempt': _reconnectAttempts, 'delay_s': delay});
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: delay), () async {
      _reconnectPending = false;
      if (_manualDisconnect || (!state.continuousScan && _reconnectAttempts > maxAttempts)) return;
      // Nếu một tiến trình _establish khác đang chạy (vd vừa bật lại Bluetooth), tuyệt đối
      // không đếm lỗi giả hay đốt số lần retry — chờ luồng đang chạy tự xử lý.
      if (_establishBusy) {
        BleLogger.instance.event('reconnect_deferred_busy', {'attempt': _reconnectAttempts});
        return;
      }
      final runGen = _connectGeneration;
      try {
        final ok = await _establish(device, isBackgroundReconnect: true);
        if (runGen != _connectGeneration) return;
        if (ok && state.isAuthorized) {
          BleLogger.instance.event('reconnected', {'attempt': _reconnectAttempts});
          _reconnectAttempts = 0;
          _connectedAt = DateTime.now();
          if (!_openedByWalkUp &&
              (_rssiTracker.smoothedRssi == null ||
                  _rssiTracker.smoothedRssi! < effectiveWalkUpRssiThreshold)) {
            _hasBeenNearBike = false;
          }
          state = state.copyWith(phase: BlePhase.connected, reconnectAttempt: 0, message: null);
          unawaited(ForegroundService.start(
            title: 'Dat Bike: ${state.bikeName ?? device.platformName}',
            text: 'Đã kết nối Bluetooth — Sẵn sàng điều khiển',
          ));
          _failStreak = 0;
          _watchConnection(device); // Chỉ gắn watcher khi ĐÃ KẾT NỐI THÀNH CÔNG!
        } else {
          throw Exception('Bắt tay phiên xe chưa hoàn tất');
        }
      } catch (e) {
        if (runGen != _connectGeneration || _manualDisconnect) return;
        BleLogger.instance.event('reconnect_failed', {'attempt': _reconnectAttempts, 'error': '$e'});
        _failStreak++;
        if (_failStreak == 2) {
          state = state.copyWith(
            message: 'Đang đợi xe giải phóng phiên kết nối cũ (cooldown)… tiếp tục thử lại…',
          );
          BleLogger.instance.event('reconnect_waiting_cooldown', {'device': device.remoteId.str});
        }
        if (!_manualDisconnect) {
          _scheduleReconnect(device);
        }
      }
    });
  }

  void _cancelReconnect() {
    _connectGeneration++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectPending = false;
    _cancelPassiveConnect();
    if (FlutterBluePlus.isScanningNow) {
      try {
        FlutterBluePlus.stopScan();
      } catch (_) {}
    }
  }

  /// Tạm dừng hẹn giờ tự kết nối lại khi người dùng đang mở màn hình Quét thủ công.
  void pauseAutoReconnectForScan() {
    _connectGeneration++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectPending = false;
    _cancelPassiveConnect();
  }

  void _handleConnectionLost({required bool manual, DateTime? now}) {
    final eventTime = now ?? DateTime.now();
    _bikeOffArchiveTimer?.cancel();
    _bikeOffArchiveTimer = null;
    TripGpsTracker.instance.setBikeConnected(false);

    if (!_tripSession.hasActiveRide) {
      _hasPendingDisconnectArchive = false;
      _disconnectGraceTimer?.cancel();
      _disconnectGraceTimer = null;
      _pendingDisconnectGraceDuration = null;
      TripGpsTracker.instance.stopTracking();
      TripGpsTracker.instance.clear();
      return;
    }

    final tele = state.lastTelemetry;
    final alreadyPoweredOff =
        _bikeOffSince != null || (tele != null && !tele.isBikeOn);
    final selectedGrace = TripRecordingPolicy.selectReconnectGrace(tele);

    if (manual ||
        !state.autoReconnect ||
        alreadyPoweredOff ||
        selectedGrace == null) {
      _hasPendingDisconnectArchive = false;
      _disconnectGraceTimer?.cancel();
      _disconnectGraceTimer = null;
      _pendingDisconnectGraceDuration = null;
      unawaited(
        _archiveCurrentTripIfMeaningful(
          endTimeOverride: _bikeOffSince ?? _lastActiveRideAt ?? eventTime,
        ),
      );
      return;
    }

    final bikeId = _device?.remoteId.str ?? state.activeBikeId;
    final snap = _tripSession.toRecoverySnapshot(
      bikeId: bikeId,
      now: _lastActiveRideAt ?? eventTime,
    );
    if (snap != null) {
      unawaited(TripGpsTracker.instance.persistSessionSnapshotImmediately(snap));
    }

    _hasPendingDisconnectArchive = true;
    _pendingDisconnectGraceDuration = selectedGrace;
    _disconnectGraceTimer?.cancel();
    _disconnectGraceTimer = Timer(selectedGrace, () {
      if (!_hasPendingDisconnectArchive || !ref.mounted) return;
      _hasPendingDisconnectArchive = false;
      _disconnectGraceTimer = null;
      _pendingDisconnectGraceDuration = null;
      BleLogger.instance.event('trip_archive_disconnect_grace_expired', {
        'grace_sec': selectedGrace.inSeconds,
      });
      unawaited(
        _archiveCurrentTripIfMeaningful(
          endTimeOverride: _lastActiveRideAt ?? eventTime,
        ),
      );
    });
  }

  void _teardown() {
    _cancelTripLifecycleTimers();
    _adapterResumeTimer?.cancel();
    _adapterResumeTimer = null;
    _adapterStateSub?.cancel();
    _adapterStateSub = null;
    _cancelReconnect();
    _findBikeTimeoutTimer?.cancel();
    _findBikePeriodicTimer?.cancel();
    _pollTimer?.cancel();
    _pollBusy = false;
    _pendingForceRssiRead = false;
    _commandQueue.reset();
    _connSub?.cancel();
    _notifySub?.cancel();
    _telemetry.close();
  }

  Future<String?> lastBikeName() async {
    final prefs = await _prefs;
    return prefs.getString(_kLastBikeName);
  }

  Future<String?> lastBikeId() async {
    final prefs = await _prefs;
    return prefs.getString(_kLastBikeId);
  }

  Future<void> _saveLastBike(BluetoothDevice device, String? name) async {
    final devId = device.remoteId.str;
    final bikeName = name ?? (device.platformName.isNotEmpty ? device.platformName : 'Xe Dat Bike');

    final existingBike = state.savedBikes.where((b) => b.id.toLowerCase() == devId.toLowerCase()).firstOrNull;
    final updatedBike = (existingBike != null)
        ? existingBike.copyWith(
            name: (name != null && name.isNotEmpty) ? name : existingBike.name,
            originalAdvName: device.platformName.isNotEmpty ? device.platformName : existingBike.originalAdvName,
            lastConnectedAt: DateTime.now(),
            lastOdo: state.lastTelemetry?.odo ?? existingBike.lastOdo,
            lastBatteryPercent: state.lastTelemetry?.percent ?? existingBike.lastBatteryPercent,
            frameSerial: state.frameSerial ?? existingBike.frameSerial,
          )
        : SavedBike(
            id: devId,
            name: bikeName,
            originalAdvName: device.platformName,
            model: state.bikeModel.code,
            lastConnectedAt: DateTime.now(),
            lastOdo: state.lastTelemetry?.odo,
            lastBatteryPercent: state.lastTelemetry?.percent,
            frameSerial: state.frameSerial,
            isDefault: state.savedBikes.isEmpty,
          );

    final updatedList = await VehicleStorageService.instance.addOrUpdateBike(updatedBike);

    final prefs = await _prefs;
    await prefs.setString(_kLastBikeId, devId);
    await prefs.setString(_kLastBikeName, updatedBike.name);

    state = state.copyWith(
      savedBikes: updatedList,
      activeBikeId: devId,
      bikeName: updatedBike.name,
    );
  }

  /// Thêm xe mới vào Garage
  Future<void> addBike(SavedBike bike, {bool connectImmediately = false}) async {
    final updatedList = await VehicleStorageService.instance.addOrUpdateBike(bike);
    state = state.copyWith(savedBikes: updatedList);
    BleLogger.instance.event('garage_bike_added', {'id': bike.id, 'name': bike.name});
    if (connectImmediately) {
      await switchBike(bike, autoConnect: true);
    }
  }

  /// Cập nhật thông tin xe trong Garage (Đổi tên, model, biển số, mật khẩu, v.v.)
  Future<void> updateBike(SavedBike bike) async {
    final updatedList = await VehicleStorageService.instance.addOrUpdateBike(bike);
    final isActive = (state.activeBikeId?.toLowerCase() == bike.id.toLowerCase()) ||
                     (state.device?.remoteId.str.toLowerCase() == bike.id.toLowerCase());
    state = state.copyWith(
      savedBikes: updatedList,
      bikeName: isActive ? bike.name : state.bikeName,
    );
    if (isActive) {
      final prefs = await _prefs;
      await prefs.setString(_kLastBikeName, bike.name);
    }
    BleLogger.instance.event('garage_bike_updated', {'id': bike.id, 'name': bike.name});
  }

  /// Xóa xe khỏi Garage
  Future<void> deleteBike(String bikeId) async {
    final prefs = await _prefs;
    final savedId = prefs.getString(_kLastBikeId);
    final isCurrentActive = (state.activeBikeId?.toLowerCase() == bikeId.toLowerCase()) ||
                           (state.device?.remoteId.str.toLowerCase() == bikeId.toLowerCase()) ||
                           (savedId?.toLowerCase() == bikeId.toLowerCase());

    if (isCurrentActive) {
      final d = _device ?? (savedId != null ? BluetoothDevice.fromId(savedId) : null);
      if (d != null) {
        try {
          await d.removeBond();
        } catch (_) {}
        try {
          await d.disconnect();
        } catch (_) {}
      }
      if (state.phase == BlePhase.connected || state.phase == BlePhase.connecting) {
        await disconnect();
      }
    }

    await ParkingStorageService.instance.clearParkedLocation(bikeId: bikeId);

    final updatedList = await VehicleStorageService.instance.removeBike(bikeId);

    String? nextActiveId;
    String? nextBikeName;
    if (updatedList.isNotEmpty) {
      final defaultBike = updatedList.firstWhere((b) => b.isDefault, orElse: () => updatedList.first);
      nextActiveId = defaultBike.id;
      nextBikeName = defaultBike.name;
    }

    if (updatedList.isEmpty) {
      state = state.copyWith(
        savedBikes: const [],
        activeBikeId: null,
        bikeName: null,
        device: null,
        lastTelemetry: null,
        frameSerial: null,
        bikeModelCode: null,
        message: 'Đã xóa xe khỏi danh sách',
      );
      await prefs.remove(_kLastBikeId);
      await prefs.remove(_kLastBikeName);
    } else {
      state = state.copyWith(
        savedBikes: updatedList,
        activeBikeId: isCurrentActive ? nextActiveId : state.activeBikeId,
        bikeName: isCurrentActive ? nextBikeName : state.bikeName,
        message: 'Đã xóa xe khỏi danh sách',
      );
      if (isCurrentActive) {
        if (nextActiveId != null) {
          await prefs.setString(_kLastBikeId, nextActiveId);
          await prefs.setString(_kLastBikeName, nextBikeName ?? 'Xe Dat Bike');
        } else {
          await prefs.remove(_kLastBikeId);
          await prefs.remove(_kLastBikeName);
        }
      }
    }
    BleLogger.instance.event('garage_bike_deleted', {'id': bikeId});
  }

  /// Xóa toàn bộ xe đã lưu trong Garage và đưa app về trạng thái sạch hoàn toàn
  Future<void> deleteAllSavedBikes() async {
    _manualDisconnect = true;
    _cancelTripLifecycleTimers();
    await _archiveCurrentTripIfMeaningful(
      endTimeOverride: _bikeOffSince ?? _lastActiveRideAt,
    );
    TripGpsTracker.instance.setBikeConnected(false);
    _cancelReconnect();
    _findBikeTimeoutTimer?.cancel();
    _findBikeTimeoutTimer = null;
    _findBikePeriodicTimer?.cancel();
    _findBikePeriodicTimer = null;
    _commandQueue.reset();
    _sessionKey = null;

    final prefs = await _prefs;
    final savedId = prefs.getString(_kLastBikeId);
    final d = _device ?? (savedId != null ? BluetoothDevice.fromId(savedId) : null);
    if (d != null) {
      try {
        await d.removeBond();
      } catch (_) {}
      try {
        await d.disconnect();
      } catch (_) {}
    }
    for (final dev in FlutterBluePlus.connectedDevices) {
      try {
        await dev.disconnect();
      } catch (_) {}
    }

    await _connSub?.cancel();
    _connSub = null;
    await _notifySub?.cancel();
    _notifySub = null;

    await VehicleStorageService.instance.clearAllBikes();
    await ParkingStorageService.instance.clearParkedLocation();

    await prefs.remove(_kLastBikeId);
    await prefs.remove(_kLastBikeName);

    await BleLogger.instance.close();
    unawaited(ForegroundService.stop());

    state = BleState(
      phase: BlePhase.idle,
      message: 'Đã xóa toàn bộ xe khỏi danh sách',
      device: null,
      bikeName: null,
      activeBikeId: null,
      savedBikes: const [],
      lastTelemetry: null,
      frameSerial: null,
      bikeModelCode: null,
    );
    BleLogger.instance.event('garage_all_bikes_deleted', {});
  }

  /// Đặt xe làm mặc định (tự kết nối khi mở app)
  Future<void> setDefaultBike(String bikeId) async {
    final updatedList = await VehicleStorageService.instance.setDefaultBike(bikeId);
    state = state.copyWith(savedBikes: updatedList);
    final target = updatedList.firstWhere((b) => b.id.toLowerCase() == bikeId.toLowerCase());
    final prefs = await _prefs;
    await prefs.setString(_kLastBikeId, target.id);
    await prefs.setString(_kLastBikeName, target.name);
    BleLogger.instance.event('garage_bike_set_default', {'id': bikeId});
  }

  /// Chuyển đổi điều khiển sang xe khác (Multi-Bike Control)
  Future<void> switchBike(SavedBike bike, {bool autoConnect = true}) async {
    BleLogger.instance.event('garage_switch_bike', {'target_id': bike.id, 'target_name': bike.name});

    // Nếu xe này đang kết nối rồi -> chỉ cần đồng bộ activeBikeId
    if (state.phase == BlePhase.connected && state.device?.remoteId.str.toLowerCase() == bike.id.toLowerCase()) {
      state = state.copyWith(activeBikeId: bike.id, bikeName: bike.name);
      return;
    }

    // Ngắt kết nối xe hiện tại
    if (state.phase == BlePhase.connected || state.phase == BlePhase.connecting || state.phase == BlePhase.reconnecting) {
      await disconnect();
      await Future.delayed(const Duration(milliseconds: 300));
    }

    // Cập nhật state sang xe mới
    state = state.copyWith(
      activeBikeId: bike.id,
      bikeName: bike.name,
      phase: BlePhase.disconnected,
      device: null,
      message: 'Đã chuyển điều khiển sang ${bike.name}',
    );

    final prefs = await _prefs;
    await prefs.setString(_kLastBikeId, bike.id);
    await prefs.setString(_kLastBikeName, bike.name);

    if (autoConnect) {
      final dev = BluetoothDevice.fromId(bike.id);
      unawaited(connect(dev, name: bike.name));
    }
  }

  // ==================== BLE FAST OTA TRANSPORT HOOKS ====================

  /// Phiên hiện tại đã có session key hợp lệ cho Protected Read/Write hay chưa.
  bool get hasActiveSessionKey => _sessionKey != null;

  /// Các getter công khai phục vụ [BleControllerOtaTransport] (tránh đọc `state` `@protected` từ bên ngoài).
  bool get isBleConnected => state.phase == BlePhase.connected;
  bool get isOtaAuthenticated => state.isAuthorized && _sessionKey != null;
  BikeModel get currentBikeModel => state.bikeModel;
  String? get currentFirmwareVersion => state.firmwareVersion;
  double get currentSpeedKmh => state.lastTelemetry?.speed ?? 0.0;
  int? get currentBatterySocPct => state.lastTelemetry?.percent;

  /// Xe có đang cắm sạc / nhận dòng sạc hay không (chặn OTA an toàn).
  /// Kiểm tra cả `ChargerLogMsg.stage != 0` (Era PCU) và dòng điện dương > 0.5A khi đứng yên.
  bool get isBikeCharging {
    final tele = state.lastTelemetry;
    if (tele?.charging != null && tele!.charging!.stage != 0) {
      return true;
    }
    final speed = tele?.speed ?? 0.0;
    if (speed < 0.5) {
      if ((tele?.phase ?? 0.0) > 0.5) return true;
      if ((state.lastBattery?.current ?? 0.0) > 0.5) return true;
    }
    return false;
  }

  /// Tạo adapter [OtaBleTransport] gắn trực tiếp vào controller hiện tại.
  OtaBleTransport createOtaTransport() => BleControllerOtaTransport(this);

  /// Tạm dừng toàn bộ poll nền trong lúc nạp Fast OTA để dành trọn băng thông BLE.
  Future<void> pausePollingForOta() async {
    _otaInProgress = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    BleLogger.instance.event('ota_polling_paused', {});
  }

  /// Khôi phục poll dashboard sau khi kết thúc (hoặc lỗi) phiên Fast OTA.
  Future<void> resumePollingAfterOta() async {
    _otaInProgress = false;
    if (state.phase == BlePhase.connected &&
        _dashChar != null &&
        _pollTimer == null) {
      _pollTimer = Timer.periodic(
        Duration(milliseconds: Gatt.dashboardPollMs),
        (_) => _pollDashboard(),
      );
    }
    BleLogger.instance.event('ota_polling_resumed', {});
  }

  /// Yêu cầu mức ưu tiên kết nối BLE (`High` khi truyền OTA, `Balanced` khi kết thúc).
  /// An toàn trên iOS / nền tảng không hỗ trợ (tự động bỏ qua không báo lỗi).
  Future<void> requestOtaConnectionPriority(bool high) async {
    final dev = _device;
    if (dev == null || !dev.isConnected) return;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _enqueueGatt(
        () => dev.requestConnectionPriority(
          connectionPriorityRequest: high
              ? ConnectionPriority.high
              : ConnectionPriority.balanced,
        ),
        timeout: const Duration(seconds: 4),
      );
      BleLogger.instance.event('ota_conn_priority', {'high': high});
    } catch (e) {
      BleLogger.instance.event('ota_conn_priority_skip', {
        'high': high,
        'error': '$e',
      });
    }
  }

  /// Đọc thông số bộ nhớ heap ECU từ `2c73e84e` (`MEMORY_INFO_UUID`, Protected Read 16B = 4×u32le).
  Future<BikeMemoryInfo?> readMemoryInfo() async {
    if (state.phase != BlePhase.connected || _sessionKey == null) return null;
    final c = _findCharacteristic(Gatt.logBufferStatsChar);
    if (c == null) return null;
    try {
      final raw = await _enqueueGatt(
        () => c.read().timeout(const Duration(seconds: 4)),
        timeout: const Duration(seconds: 5),
      );
      if (raw.length < 4 || _sessionKey == null) return null;
      final dec = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: _sessionKey!,
        characteristicUuid: Gatt.logBufferStatsChar,
        response: raw,
        expectedLength: 16,
      );
      final info = OtaCodec.parseMemoryInfo(dec);
      BleLogger.instance.event('ota_memory_info', {
        'total': info?.totalBytes,
        'free': info?.freeBytes,
        'min_free': info?.minFreeBytes,
        'largest': info?.largestFreeBlockBytes,
      });
      return info;
    } catch (e) {
      BleLogger.instance.event('ota_memory_info_err', {'error': '$e'});
      return null;
    }
  }

  /// Đọc cờ stack BLE `e0b2b4b4` (`OTA_BLE_STACK_IS_NIMBLE`): plain Read -> `int32LE >= 1`.
  Future<bool> readOtaStackIsNimble() async {
    if (state.phase != BlePhase.connected) return false;
    final c = _findCharacteristic(Gatt.otaStackNimbleChar);
    if (c == null) return false;
    try {
      final raw = await _enqueueGatt(
        () => c.read().timeout(const Duration(seconds: 4)),
        timeout: const Duration(seconds: 5),
      );
      final isNimble = OtaCodec.parseStackIsNimbleBytes(raw);
      BleLogger.instance.event('ota_stack_nimble', {
        'is_nimble': isNimble,
        'raw_hex': BleLogger.hex(raw, maxBytes: 8),
      });
      return isNimble;
    } catch (e) {
      BleLogger.instance.event('ota_stack_nimble_err', {'error': '$e'});
      return false;
    }
  }

  /// Đọc trạng thái `BLEOta->otaStatus` (plain Read -> `int32LE`, trả `0` nếu rỗng).
  /// Timeout 25 giây để chịu được quá trình xóa flash VESC (tối đa 20s) hoặc CAN2 ACK (12s).
  Future<int> readOtaStatus(String charUuid) async {
    final c = _findCharacteristic(charUuid);
    if (c == null) {
      throw OtaException('Không tìm thấy characteristic OTA $charUuid trên xe.');
    }
    final raw = await _enqueueGatt(
      () => c.read().timeout(const Duration(seconds: 25)),
      timeout: const Duration(seconds: 26),
    );
    return OtaCodec.parseOtaStatusBytes(raw);
  }

  /// Ghi lệnh `START_OTA` dưới dạng **17-byte Protected Write**
  /// `[u32le(writeCounter)]['START_OTA'][HMAC4]` qua `withoutResponse: true`, tăng `_writeCounter`.
  Future<void> writeOtaStart(String charUuid) async {
    final c = _findCharacteristic(charUuid);
    if (c == null) {
      throw OtaException('Không tìm thấy characteristic OTA $charUuid trên xe.');
    }
    final sk = _sessionKey;
    if (sk == null) {
      throw const OtaException(
        'Chưa có khóa phiên BLE — không thể gửi lệnh START_OTA được bảo vệ.',
      );
    }
    await _enqueueGatt(() async {
      final cnt = _writeCounter;
      final frame = BikeSessionCrypto.buildProtectedWrite(
        sessionKey: sk,
        counter: cnt,
        characteristicUuid: charUuid,
        data: utf8.encode(OtaCodec.startOtaCommand),
      );
      await c
          .write(frame, withoutResponse: true)
          .timeout(const Duration(seconds: 10));
      _writeCounter++;
      BleLogger.instance.event('ota_start_write', {
        'char': charUuid,
        'counter': cnt,
        'len': frame.length,
      });
    }, timeout: const Duration(seconds: 12));
  }

  /// Ghi gói dữ liệu OTA thuần (`header 6B`, chunk DEFLATE `244B`, hoặc `'END_OTA'`) qua `withoutResponse: true`.
  Future<void> writeOtaRawChunk(String charUuid, Uint8List data) async {
    final c = _findCharacteristic(charUuid);
    if (c == null) {
      throw OtaException('Không tìm thấy characteristic OTA $charUuid trên xe.');
    }
    await _enqueueGatt(() async {
      await c
          .write(data, withoutResponse: true)
          .timeout(const Duration(seconds: 10));
    }, timeout: const Duration(seconds: 12));
  }

  /// Đọc bảng hash các bo mạch đang cài trên xe từ `73d50009` (Protected Read -> slots `0..3`).
  Future<Map<int, String>> readBoardHashSlots() async {
    if (state.phase != BlePhase.connected || _sessionKey == null) {
      return OtaCodec.parseBoardManifest(state.boardManifest);
    }
    final c = _findCharacteristic(Gatt.boardManifestChar);
    if (c == null) {
      return OtaCodec.parseBoardManifest(state.boardManifest);
    }
    final raw = await _enqueueGatt(
      () => c.read().timeout(const Duration(seconds: 4)),
      timeout: const Duration(seconds: 5),
    );
    if (raw.length < 4 || _sessionKey == null) {
      return OtaCodec.parseBoardManifest(state.boardManifest);
    }
    final dec = BikeSessionCrypto.decryptProtectedRead(
      sessionKey: _sessionKey!,
      characteristicUuid: Gatt.boardManifestChar,
      response: raw,
    );
    final manifestStr = utf8
        .decode(dec, allowMalformed: true)
        .replaceAll('\x00', '')
        .trim();
    if (manifestStr.isNotEmpty) {
      state = state.copyWith(boardManifest: manifestStr);
    }
    return OtaCodec.parseBoardManifest(manifestStr);
  }

  /// Đảm bảo kết nối BLE vẫn đang sống và đã xác thực (tối đa [maxAttempts] lần, cách nhau 1 giây).
  Future<bool> ensureOtaAuthenticated({int maxAttempts = 40}) async {
    if (state.phase == BlePhase.connected &&
        state.isAuthorized &&
        _sessionKey != null &&
        (_device?.isConnected ?? false)) {
      return true;
    }
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (state.phase == BlePhase.connected &&
          state.isAuthorized &&
          _sessionKey != null &&
          (_device?.isConnected ?? false)) {
        return true;
      }
      try {
        final dev = _device;
        if (dev != null && !dev.isConnected) {
          await _establish(dev, isBackgroundReconnect: true);
        } else if (dev == null) {
          await tryRestoreLastBike();
        } else if (!state.isAuthorized || _sessionKey == null) {
          await authenticateSession(
            targetDevice: dev,
            chars: state.characteristics,
          );
        }
      } catch (e) {
        BleLogger.instance.event('ota_reauth_retry', {
          'attempt': attempt + 1,
          'error': '$e',
        });
      }
      if (state.phase == BlePhase.connected &&
          state.isAuthorized &&
          _sessionKey != null &&
          (_device?.isConnected ?? false)) {
        return true;
      }
      if (attempt + 1 < maxAttempts) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    return false;
  }
}

final bleProvider = NotifierProvider<BleController, BleState>(BleController.new);
