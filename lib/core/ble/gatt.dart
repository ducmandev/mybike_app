// Dat Bike GATT profile — UUID & Handler đã xác minh trực tiếp từ binary
// stock firmware prod-1.14.0, beta-1.14.1, và prod-1.15.0 (`vcu` & `mainPcb`).

class Gatt {
  Gatt._();

  // ==================== SERVICES ====================

  /// Service dashboard — telemetry 41B float/u8 (Protected Read poll, không notify).
  static const dashboardService = 'cf6900a7-4520-4a4c-977c-82979e8baccf';

  /// Service xác thực — challenge/nonce auth + appAuth + NFC add-card (ADVERTISED).
  static const authService = '10cb0217-ff02-4474-a1ef-6fd88b5bdaea';

  /// Service thông tin & điều khiển xe (BLEInfo.cpp, ADVERTISED).
  static const infoService = 'd4905f67-8931-4faa-8c61-86ec7490f3c5';

  /// Service OTA — FAST_OTA_SERVICE (5b6d1069, giao thức Fast OTA chính thức Dat Bike).
  static const otaService = '5b6d1069-a0bc-4875-ba5b-fdc94647d918';

  /// Service cấu hình vận hành (BLEBikeMasterConfig.cpp — ECE, SpeedLimit, Grab).
  static const programmingService = 'f7e2c8a1-3d5b-4906-9e1f-8c0a2b4d6e8f';

  /// Service cấu hình sạc (Charging Profile — phần cứng ChargerOp chỉ trên dòng Era E1/E2).
  static const chargingService = '8a2b0d00-9c52-4f5a-9d3e-1f7a0c4b6e21';

  /// Danh sách Service UUID duy nhất mà xe Dat Bike thực sự quảng bá (BLEManager.cpp).
  static const Set<String> advertisedServiceUuids = {
    authService,
    infoService,
  };

  // ==================== CHARACTERISTICS (Auth Service) ====================

  /// AUTHENTICATION / APP_AUTH_CHAR (c8eaf27b):
  /// - Plain Read: 4B u32le = `(challenge << 1) | isAuthenticated`.
  /// - Plain Write: 64B lowercase hex SHA256(decimal(challenge) + password) để xác thực lại,
  ///   HOẶC ≤20B ASCII mật khẩu mới khi ghép nối lần đầu (cần isAppVerified == 1 & cửa sổ NFC).
  static const appAuthChar = 'c8eaf27b-9fb7-4bc3-b11a-bf68c97b1b1f';

  /// APP_AUTH / AUTHORIZATION_CHAR (5e9a2c71):
  /// - Plain Read: 16B = 15B `nonce15` (tái tạo mới mỗi lần đọc!) + 1B `isAppVerified`.
  /// - Plain Write: 16B `HMAC-SHA256(utf8(versionUUID), 'DBauth' || nonce15)[0:16]`.
  static const authorizationChar = '5e9a2c71-0b3d-4f86-a1c2-7d4e8f0b9a63';

  /// LEGACY_APP_AUTH (4cb05df8) — Tách biệt hoàn toàn với ADD_CARD (c75ebe03).
  /// Trên firmware 1.14/1.15 là stub read-only trả 16 byte 0x00.
  static const legacyAppAuthChar = '4cb05df8-9c3a-4d7e-9b2f-8e1a3c6d5b41';

  /// APP_VERIFIED_STATUS (91e84eb0) — Plain Read trả 1 byte (0x00 / 0x01).
  /// Dùng để xác nhận `isAppVerified == 1` mà KHÔNG làm ghi đè `nonce15`.
  static const authFeatureFlagChar = '91e84eb0-dea0-436f-a157-f21d89443b32';

  /// Đăng ký thẻ NFC mới (c75ebe03 — RfidCardManager):
  /// Protected Read (2B `[isAddingCard, 0]`) / Protected Write (`'1'`).
  static const addCardChar = 'c75ebe03-ea2f-4c0e-a720-1e7112a72d81';

  // ==================== CHARACTERISTICS (Dashboard Service) ====================

  /// DASHBOARD_CHAR (6d2eb205) — Poll đọc telemetry ~700ms/lần (không notify).
  /// Protected Read trả 45B = 4B Counter LE + 41B Ciphertext.
  static const dashboardCharacteristic = '6d2eb205-6f9b-4ecf-bb1b-a5fad127c66c';

  /// BIKE_LOG_CHAR (018e6a6f) — Protected Read (4B counter + Nanopb BikeLogMsg).
  static const bikeLogCharacteristic = '018e6a6f-4bda-7b07-8586-1298248a8d5c';

  /// BATTERY_LOG_CHAR (84c7be0b) — Protected Read (4B counter + Nanopb BatteryLogMsg).
  static const batteryLogCharacteristic = '84c7be0b-7619-45c1-a503-95f4ff8736ed';

  // ==================== CHARACTERISTICS (Info Service — BLEInfo.cpp) ====================

  /// FIRMWARE_VERSION (d1da175e) — Plain Read trả semver thuần ("1.14.0", "1.14.1", "1.15.0").
  static const firmwareVersion = 'd1da175e-b1b5-4248-8f36-98c9482b8d24';

  /// CURRENT_TIME / TIME_SYNC (44e2bde6) — Protected Write-Only:
  /// chuỗi ASCII số giây trong ngày theo giờ địa phương ("0".."86399").
  static const currentTimeChar = '44e2bde6-9cd5-4159-9d43-a3e3f4e9c737';
  static const timeSyncChar = '44e2bde6-9cd5-4159-9d43-a3e3f4e9c737';

  /// FRAME / VIN thật của xe (041d5a06) — Protected Read trả chuỗi ASCII 17 ký tự.
  /// KHÔNG ghi từ app người dùng.
  static const deviceSerialChar = '041d5a06-e35f-42d3-92c8-0d421186d2f3';

  /// BEEP_SCAN_UUID (87efab0d) — Plain Read/Write stub (NVS `ble-info/beep`).
  /// Không phải auth/session và KHÔNG phát còi.
  static const sessionUuid = '87efab0d-9e32-4ab8-8916-ed7cb72d819a';

  /// BEEP_ACTIVE / FIND_BIKE (350d9a82) — Plain Write-Only:
  /// ghi đúng 1B ASCII `'1'` khi xe đang TẮT máy sẽ phát 1 tiếng còi tìm xe (`'0'` = no-op).
  /// KHÔNG dùng để bật/tắt nguồn xe.
  static const powerSwitchChar = '350d9a82-b3f3-4213-bdda-6403be495f53';
  static const findBikeChar = '350d9a82-b3f3-4213-bdda-6403be495f53';

  /// LOCK_BIKE / IMMOBILIZER (eec8fd7f) — Protected Read (2B uint16) / Protected Write:
  /// Handler firmware là PURE TOGGLE (`toggleLockState()`, bỏ qua payload!).
  /// Chỉ hỗ trợ Quantum / Quantum-S / Era (bị chặn trên Weaver).
  static const powerProtectedChar = 'eec8fd7f-4709-441a-a838-b9eb3066ede4';

  // ==================== CHARACTERISTICS (OTA Service 5b6d1069) ====================

  /// OTA_BLE_STACK_IS_NIMBLE (e0b2b4b4) — Plain Read trả 4B int32 LE:
  /// `>= 1` = NimBLE stack (batchSize 50 chunks), ngược lại Bluedroid (batchSize 5 chunks).
  static const otaStackNimbleChar = 'e0b2b4b4-4b1e-4f3e-8f1e-6b3e4b4b4b4b';

  /// MAINPCB / VCU FIRMWARE (68311857, boardId=1) — Local ESP32/ESP32-S3 (`mainPcb` & `vcu`).
  /// Protected Write 17B cho `START_OTA`, plain `writeWithoutResponse` cho header/deflate/`END_OTA`,
  /// plain Read trả 4B int32 LE `otaStatus` (`0=IDLE, 1=IN_PROGRESS, 2=START_FAIL, 3=END_FAIL, 4=WRITE_FAIL`).
  static const otaMainFirmwareChar = '68311857-4f93-4060-a42d-16da35a5843c';

  /// FRONT / LCD FIRMWARE (46a7b351, boardId=3) — Màn hình FrontPCB (LCD) qua CAN2.
  static const otaFrontFirmwareChar = '46a7b351-9343-4774-a306-6b533899344a';

  /// BMS FIRMWARE (07765f94, boardId=2) — Bo quản lý pin (BMS) qua CAN2.
  static const otaBmsFirmwareChar = '07765f94-d850-4e87-a2cf-6bae5d9a0b67';

  /// CONTROLLER / PCU FIRMWARE (4244dedb, boardId=4) — VESC Controller / PCU (heatshrink `.zip` gửi nguyên bản).
  static const otaControllerFirmwareChar = '4244dedb-7b6b-4774-9525-d37fde1c67da';

  // Legacy aliases giữ tương thích ngược với code/test cũ.
  static const otaChar1 = otaMainFirmwareChar;
  static const otaChar2 = otaBmsFirmwareChar;
  static const otaChar3 = otaControllerFirmwareChar;

  // ==================== MASTER_CONFIG & BLE_INFO SETTINGS ====================

  /// Giới hạn tốc độ (0a19a49a — MasterConfig): Protected Read (1B u8) / Protected Write ('1'/'0').
  static const speedLimitChar = '0a19a49a-23bc-45ab-b2e9-4bf31665c76b';

  /// Chế độ ECE (3b56ac38 — MasterConfig): Protected Read (1B u8) / Protected Write ('1'/'0').
  static const eceModeChar = '3b56ac38-60fb-40f8-a42c-fa09e0714e44';

  /// Chế độ Grab (a1d8e7c4 — MasterConfig): Protected Read (1B u8) / Protected Write ('1'/'0').
  static const grabModeChar = 'a1d8e7c4-5b3f-4902-8a6e-9c0d2f1e3b4a';

  /// Tự tắt xe khi đỗ (69c79762 — BLEInfo): Protected Read (1B u8) / Protected Write ('1'/'0').
  static const idlingTurnOffChar = '69c79762-9dd3-413e-9aaf-bdd147563c93';

  /// Khoảng cách BLE (5d681587 — BLEInfo): Protected Read (2B uint16 LE, mét).
  static const distanceChar = '5d681587-c268-4bd3-9560-66ec79dbfdc8';

  /// ON_OFF_BIKE (7f13fe5c — BLEInfo): Protected Write-Only:
  /// exact 1B ASCII `'1'` = Bật nguồn, `'0'` = Tắt nguồn (debounce 2000ms).
  static const powerOnOffChar = '7f13fe5c-1971-4fec-97fd-f90e16cf8c28';

  /// VESC_PROGRAMMING (b0ca953d — BLEInfo) — CHỈ ĐỌC TRONG APP (1B u8: 0/1).
  /// Write handler là PURE TOGGLE (XOR 1) tắt VESC poll + CAN watchdog — NGUY HIỂM, KHÔNG ghi!
  static const vescProgrammingChar = 'b0ca953d-46db-4451-b457-b81696d4e3ae';

  /// TURN_OFF_BMS (1f4108ad — BLEInfo): Protected Write-Only (`'1'`, chỉ khi đứng yên).
  static const turnOffBmsChar = '1f4108ad-8a70-4165-87d0-88e16f433758';

  /// RESET BLE (a23df519 — BLEInfo): Protected Write-Only (factory reset NVS BLE).
  static const resetBleChar = 'a23df519-5279-4fdc-87ef-9b9e65b4a31f';

  /// FULL_NAME (460a5bc5 — BLEInfo): Protected Read-Only.
  static const bikeNameChar = '460a5bc5-a5f5-4968-b548-dc218935245e';

  /// MODEL (4aae98e9 — BLEInfo): Protected Read-Only trả mã model ("QT_S1", "ERA_E1", ...).
  static const bikeModelChar = '4aae98e9-90b5-492f-8180-9538fa2c843d';

  /// NAME (88c30d2c — BLEInfo): Protected Read / Protected Write UTF-8 ≤20B (NVS `ble-info/name`).
  static const fwNameChar = '88c30d2c-f80f-43f8-b0cb-fc1e4ae49be9';

  /// VESC_SNAPSHOT (35a9b4f6 — BLEInfo): Protected Read-Only 12B = 3×float32 LE [I, V, duty].
  static const vescSnapshotChar = '35a9b4f6-e5f5-405b-9b08-ada85d78cc12';

  /// BOARDS_HASH_MANIFEST (73d50009 — BLEInfo): Protected Read-Only chuỗi hash các bo mạch.
  static const boardManifestChar = '73d50009-ed01-4bb1-bdc2-e89b725a91db';

  /// MEMORY_INFO_UUID / LOG_BUFFER_STATS (2c73e84e — BLEInfo):
  /// Protected Read-Only 16B = 4×uint32 LE `[total, free, minFree, largestBlock]`.
  static const logBufferStatsChar = '2c73e84e-0150-4be2-928c-dee3e8e21b52';
  static const memoryInfoChar = logBufferStatsChar;

  /// CHARGING_PROFILE (8a2b0d10 — Charging Service, Era E1/E2):
  /// Protected Read / Protected Write 1B RAW (0x00=Standard, 0x01=Fast, 0x02=Boost).
  static const chargingProfileChar = '8a2b0d10-9c52-4f5a-9d3e-1f7a0c4b6e21';

  // ==================== OPERATING CONSTANTS ====================

  /// Tên BLE xe quảng bá mặc định.
  static const bikeName = 'dat.bik3';

  /// MTU tối đa Android.
  static const androidMtu = 517;

  /// Chu kỳ poll dashboard (ms).
  static const dashboardPollMs = 700;

  /// HMAC tag length (bytes) — 4 bytes = 32 bits.
  static const hmacTagLen = 4;

  /// Status byte xác thực hợp lệ trên 5e9a2c71 / 91e84eb0.
  static const authStatusOk = 0x01;

  /// Bảng `versionUUID` (`pairingToken`) đã giải mã & xác minh trực tiếp từ binary
  /// stock firmware (khớp 100% giữa `vcu` và `mainPcb`).
  static const Map<String, String> pairingTokensByFirmware = {
    '1.14.0': 'c97eb99d-c695-4b5f-8a99-7b24ff2a7980',
    '1.14.1': '0ba9c491-8f80-4f8b-b6ba-9b7b98dedd13',
    '1.15.0': 'a31a8671-0f23-4d54-9f7c-cc57a94bbff2',
  };

  /// Pairing token mặc định (firmware mới nhất đã xác minh: 1.15.0).
  static const String defaultPairingToken =
      'a31a8671-0f23-4d54-9f7c-cc57a94bbff2';

  /// Tra cứu `versionUUID` theo chuỗi firmware đọc từ `d1da175e`.
  /// Khớp chính xác chuỗi semver đã trim hoặc tiền tố `major.minor.patch`;
  /// trả về `null` nếu là firmware tương lai chưa biết (cần override từ người dùng).
  static String? pairingTokenForFirmware(String? fwVersion) {
    if (fwVersion == null) return null;
    final trimmed = fwVersion.trim();
    if (trimmed.isEmpty) return null;
    final exact = pairingTokensByFirmware[trimmed];
    if (exact != null) return exact;
    final match = RegExp(r'^(\d+\.\d+\.\d+)').firstMatch(trimmed);
    if (match != null) {
      return pairingTokensByFirmware[match.group(1)!];
    }
    return null;
  }
}
