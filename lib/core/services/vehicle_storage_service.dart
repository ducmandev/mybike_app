import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/saved_bike.dart';
import 'json_prefs_store.dart';

/// Dịch vụ quản lý lưu trữ danh sách xe (Garage) và thông tin mật BLE
/// (mật khẩu từng xe + pairingTokenOverride) trong `FlutterSecureStorage`.
///
/// - Tự động migrate 1 lần từ các key plaintext cũ trong `SharedPreferences`
///   (`bike_password`, `bike_pwd_*`, trường `password` trong JSON garage) sang
///   Secure Storage và xóa sạch bản plaintext khỏi `SharedPreferences`.
/// - Có bộ đệm in-memory an toàn khi platform channel ném `MissingPluginException`
///   trong môi trường Flutter unit test.
class VehicleStorageService extends JsonPrefsStore<SavedBike> {
  VehicleStorageService._();
  static final VehicleStorageService instance = VehicleStorageService._();

  static const String _kSavedBikesKey = 'saved_bikes_garage_v1';
  static const String _kLegacyLastBikeId = 'last_bike_id';
  static const String _kLegacyLastBikeName = 'last_bike_name';
  static const String _kLegacyPassword = 'bike_password';
  static const String _kPerBikePasswordPrefix = 'bike_pwd_';

  static const String _kSecurePasswordPrefix = 'secure_bike_pwd_';
  static const String _kSecureFallbackPassword = 'secure_bike_password_fallback';
  static const String _kSecurePairingTokenOverride =
      'secure_pairing_token_override';

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  /// Fallback in-memory khi chạy unit test (không có native secure storage channel).
  final Map<String, String> _memorySecureStore = <String, String>{};
  bool _useMemoryFallback = false;

  @visibleForTesting
  void resetSecureStorageFallbackForTest() {
    _memorySecureStore.clear();
    _useMemoryFallback = false;
  }

  Future<String?> _secureRead(String key) async {
    if (_useMemoryFallback) return _memorySecureStore[key];
    try {
      return await _secureStorage.read(key: key);
    } on MissingPluginException {
      _useMemoryFallback = true;
      return _memorySecureStore[key];
    } on PlatformException {
      _useMemoryFallback = true;
      return _memorySecureStore[key];
    } catch (_) {
      _useMemoryFallback = true;
      return _memorySecureStore[key];
    }
  }

  Future<void> _secureWrite(String key, String value) async {
    _memorySecureStore[key] = value;
    if (_useMemoryFallback) return;
    try {
      await _secureStorage.write(key: key, value: value);
    } on MissingPluginException {
      _useMemoryFallback = true;
    } on PlatformException {
      _useMemoryFallback = true;
    } catch (_) {
      _useMemoryFallback = true;
    }
  }

  Future<void> _secureDelete(String key) async {
    _memorySecureStore.remove(key);
    if (_useMemoryFallback) return;
    try {
      await _secureStorage.delete(key: key);
    } on MissingPluginException {
      _useMemoryFallback = true;
    } on PlatformException {
      _useMemoryFallback = true;
    } catch (_) {
      _useMemoryFallback = true;
    }
  }

  Future<Map<String, String>> _secureReadAll() async {
    if (_useMemoryFallback) return Map<String, String>.from(_memorySecureStore);
    try {
      return await _secureStorage.readAll();
    } on MissingPluginException {
      _useMemoryFallback = true;
      return Map<String, String>.from(_memorySecureStore);
    } on PlatformException {
      _useMemoryFallback = true;
      return Map<String, String>.from(_memorySecureStore);
    } catch (_) {
      _useMemoryFallback = true;
      return Map<String, String>.from(_memorySecureStore);
    }
  }

  static String _secureKeyForBike(String bikeId) =>
      '$_kSecurePasswordPrefix${bikeId.replaceAll(":", "_")}';

  /// Di chuyển toàn bộ mật khẩu plaintext cũ trong `SharedPreferences`
  /// (`bike_password` và `bike_pwd_*`) sang Secure Storage rồi xóa khóa plaintext.
  Future<void> migrateLegacyPasswordsIfNeeded() async {
    try {
      final store = await prefs;
      final legacyKeysToRemove = <String>[];

      final legacyDefaultPw = store.getString(_kLegacyPassword);
      if (legacyDefaultPw != null) {
        if (legacyDefaultPw.isNotEmpty) {
          final existing = await _secureRead(_kSecureFallbackPassword);
          if (existing == null || existing.isEmpty) {
            await _secureWrite(_kSecureFallbackPassword, legacyDefaultPw);
          }
        }
        legacyKeysToRemove.add(_kLegacyPassword);
      }

      for (final key in store.getKeys()) {
        if (!key.startsWith(_kPerBikePasswordPrefix)) continue;
        final pw = store.getString(key);
        if (pw != null && pw.isNotEmpty) {
          final sanitizedId = key.substring(_kPerBikePasswordPrefix.length);
          final secureKey = '$_kSecurePasswordPrefix$sanitizedId';
          final existing = await _secureRead(secureKey);
          if (existing == null || existing.isEmpty) {
            await _secureWrite(secureKey, pw);
          }
        }
        legacyKeysToRemove.add(key);
      }

      if (legacyKeysToRemove.isNotEmpty) {
        await removeKeys(legacyKeysToRemove);
      }
    } catch (_) {}
  }

  /// Tải danh sách tất cả các xe trong nhà xe (Garage).
  Future<List<SavedBike>> loadSavedBikes() async {
    try {
      await migrateLegacyPasswordsIfNeeded();

      final bikes = await readList(
        _kSavedBikesKey,
        SavedBike.fromJson,
        where: (b) => b.id.trim().isNotEmpty,
      );
      if (bikes != null) {
        // Nếu bản lưu cũ còn chứa trường `password` plaintext trong JSON → migrate sang
        // secure storage và ghi đè lại JSON sạch không còn mật khẩu.
        var hadPlaintextPasswordInJson = false;
        final hydrated = <SavedBike>[];
        for (final b in bikes) {
          String? pw = b.password;
          if (pw != null && pw.isNotEmpty) {
            hadPlaintextPasswordInJson = true;
            await _secureWrite(_secureKeyForBike(b.id), pw);
            final existingFallback = await _secureRead(_kSecureFallbackPassword);
            if (existingFallback == null || existingFallback.isEmpty) {
              await _secureWrite(_kSecureFallbackPassword, pw);
            }
          } else {
            pw = await _secureRead(_secureKeyForBike(b.id));
          }
          hydrated.add(b.copyWith(password: pw));
        }
        if (hadPlaintextPasswordInJson) {
          await saveBikes(hydrated);
        }
        return hydrated;
      }

      // Chuyển đổi 1 lần từ dữ liệu legacy nếu chưa từng có key _kSavedBikesKey
      final store = await prefs;
      final legacyId = store.getString(_kLegacyLastBikeId);
      if (legacyId != null && legacyId.trim().isNotEmpty) {
        final legacyName = store.getString(_kLegacyLastBikeName) ?? 'Xe Dat Bike';
        final legacyPw = await getBikePassword(legacyId.trim());
        final initialBike = SavedBike(
          id: legacyId.trim(),
          name: legacyName.trim(),
          originalAdvName: legacyName.trim(),
          password: legacyPw,
          isDefault: true,
          lastConnectedAt: DateTime.now(),
        );
        final list = [initialBike];
        await saveBikes(list);
        if (legacyPw != null && legacyPw.isNotEmpty) {
          await setBikePassword(legacyId.trim(), legacyPw);
        }
        return list;
      }
    } catch (_) {}
    return <SavedBike>[];
  }

  /// Lưu toàn bộ danh sách xe vào `SharedPreferences` (TUYỆT ĐỐI không ghi `password` plaintext).
  Future<void> saveBikes(List<SavedBike> bikes) async {
    try {
      await writeList(_kSavedBikesKey, bikes, (b) {
        final map = b.toJson();
        map.remove('password');
        return map;
      });

      if (bikes.isEmpty) {
        await removeKeys(const [
          _kLegacyLastBikeId,
          _kLegacyLastBikeName,
          _kLegacyPassword,
        ]);
      } else {
        final defaultBike =
            bikes.firstWhere((b) => b.isDefault, orElse: () => bikes.first);
        if (defaultBike.id.isNotEmpty) {
          final store = await prefs;
          await store.setString(_kLegacyLastBikeId, defaultBike.id);
          await store.setString(_kLegacyLastBikeName, defaultBike.name);
        }
      }
    } catch (_) {}
  }

  /// Xóa toàn bộ dữ liệu xe và mật khẩu trong cả SharedPreferences & Secure Storage.
  Future<void> clearAllBikes() async {
    try {
      final store = await prefs;
      final passwordKeys = store
          .getKeys()
          .where((key) => key.startsWith(_kPerBikePasswordPrefix))
          .toList();
      await removeKeys([
        _kLegacyLastBikeId,
        _kLegacyLastBikeName,
        _kLegacyPassword,
        ...passwordKeys,
      ]);
      await writeList(_kSavedBikesKey, const [], (b) => b.toJson());

      final allSecure = await _secureReadAll();
      for (final k in allSecure.keys) {
        if (k.startsWith(_kSecurePasswordPrefix) ||
            k == _kSecureFallbackPassword) {
          await _secureDelete(k);
        }
      }
    } catch (_) {}
  }

  /// Thêm hoặc cập nhật một xe trong danh sách.
  Future<List<SavedBike>> addOrUpdateBike(SavedBike bike) async {
    final list = await loadSavedBikes();
    final idx =
        list.indexWhere((b) => b.id.toLowerCase() == bike.id.toLowerCase());

    final shouldBeDefault = bike.isDefault || list.isEmpty;
    List<SavedBike> updated;

    if (idx >= 0) {
      final existing = list[idx];
      final merged = existing.copyWith(
        name: bike.name.isNotEmpty ? bike.name : existing.name,
        originalAdvName: bike.originalAdvName ?? existing.originalAdvName,
        model: bike.model ?? existing.model,
        licensePlate: bike.licensePlate ?? existing.licensePlate,
        frameSerial: bike.frameSerial ?? existing.frameSerial,
        color: bike.color ?? existing.color,
        note: bike.note ?? existing.note,
        password: bike.password ?? existing.password,
        lastConnectedAt: bike.lastConnectedAt ?? existing.lastConnectedAt,
        lastOdo: bike.lastOdo ?? existing.lastOdo,
        lastBatteryPercent:
            bike.lastBatteryPercent ?? existing.lastBatteryPercent,
        isDefault: shouldBeDefault,
      );
      updated = List<SavedBike>.from(list);
      updated[idx] = merged;
    } else {
      updated = List<SavedBike>.from(list)
        ..add(bike.copyWith(isDefault: shouldBeDefault));
    }

    if (shouldBeDefault) {
      updated = updated.map((b) {
        if (b.id.toLowerCase() == bike.id.toLowerCase()) {
          return b.copyWith(isDefault: true);
        } else {
          return b.copyWith(isDefault: false);
        }
      }).toList();
    }

    await saveBikes(updated);

    if (bike.password != null && bike.password!.isNotEmpty) {
      await setBikePassword(bike.id, bike.password!);
    }

    return updated;
  }

  /// Xóa một xe khỏi danh sách theo ID.
  Future<List<SavedBike>> removeBike(String bikeId) async {
    final list = await loadSavedBikes();
    final updated =
        list.where((b) => b.id.toLowerCase() != bikeId.toLowerCase()).toList();

    if (updated.isNotEmpty && !updated.any((b) => b.isDefault)) {
      updated[0] = updated[0].copyWith(isDefault: true);
    }

    await saveBikes(updated);
    await removeBikePassword(bikeId);
    return updated;
  }

  /// Đặt xe làm mặc định (ưu tiên tự kết nối khi mở app).
  Future<List<SavedBike>> setDefaultBike(String bikeId) async {
    final list = await loadSavedBikes();
    final updated = list.map((b) {
      return b.copyWith(isDefault: b.id.toLowerCase() == bikeId.toLowerCase());
    }).toList();
    await saveBikes(updated);
    return updated;
  }

  /// Lấy mật khẩu Bluetooth của từng xe từ Secure Storage (tự migrate legacy nếu cần).
  Future<String?> getBikePassword(String bikeId) async {
    try {
      await migrateLegacyPasswordsIfNeeded();
      final pwd = await _secureRead(_secureKeyForBike(bikeId));
      if (pwd != null && pwd.isNotEmpty) return pwd;

      final fallback = await _secureRead(_kSecureFallbackPassword);
      if (fallback != null && fallback.isNotEmpty) return fallback;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Lấy toàn bộ mật khẩu đã lưu trong Secure Storage (hữu ích trên iOS khi NSUUID đổi).
  Future<List<String>> getAllStoredPasswords() async {
    try {
      await migrateLegacyPasswordsIfNeeded();
      final all = await _secureReadAll();
      final out = <String>{};
      for (final entry in all.entries) {
        if ((entry.key.startsWith(_kSecurePasswordPrefix) ||
                entry.key == _kSecureFallbackPassword) &&
            entry.value.isNotEmpty) {
          out.add(entry.value);
        }
      }
      return out.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  /// Lưu mật khẩu Bluetooth cho từng xe vào Secure Storage (và xóa bản plaintext legacy nếu còn).
  Future<void> setBikePassword(String bikeId, String password) async {
    try {
      await _secureWrite(_secureKeyForBike(bikeId), password);
      await _secureWrite(_kSecureFallbackPassword, password);
      await removeKeys([
        '$_kPerBikePasswordPrefix${bikeId.replaceAll(":", "_")}',
        _kLegacyPassword,
      ]);
    } catch (_) {}
  }

  /// Xóa mật khẩu của xe khỏi Secure Storage (và legacy prefs nếu còn).
  Future<void> removeBikePassword(String bikeId) async {
    try {
      await _secureDelete(_secureKeyForBike(bikeId));
      await removeKeys([
        '$_kPerBikePasswordPrefix${bikeId.replaceAll(":", "_")}',
      ]);
    } catch (_) {}
  }

  /// Đọc pairingToken tùy chỉnh (dành cho firmware tương lai 1.16.0+) từ Secure Storage.
  Future<String?> getPairingTokenOverride() async {
    try {
      final token = await _secureRead(_kSecurePairingTokenOverride);
      if (token == null || token.trim().isEmpty) return null;
      return token.trim();
    } catch (_) {
      return null;
    }
  }

  /// Lưu hoặc xóa pairingToken tùy chỉnh trong Secure Storage.
  Future<void> setPairingTokenOverride(String? token) async {
    try {
      final trimmed = token?.trim() ?? '';
      if (trimmed.isEmpty) {
        await _secureDelete(_kSecurePairingTokenOverride);
      } else {
        await _secureWrite(_kSecurePairingTokenOverride, trimmed);
      }
    } catch (_) {}
  }
}
