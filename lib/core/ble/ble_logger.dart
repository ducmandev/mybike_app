// BLE logger — ghi toàn bộ giao tiếp app↔xe ra file JSONL theo session.
// Tự động che (redact) mọi trường nhạy cảm: password, PIN, pairing token, session key (sk).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Bump mỗi lần build release — để đối chiếu log với code chính xác.
const appBuild = '20261227a';

class BleLogger {
  BleLogger._();
  static final BleLogger instance = BleLogger._();

  static const String redactedValue = '[REDACTED]';

  static const Set<String> _exactSensitiveKeys = {
    'sk',
    'pin',
    'pw',
    'pwd',
    'key',
    'key8',
    'ikm',
    'prk',
    'token',
    'secret',
    'passcode',
    'versionuuid',
    'version_uuid',
  };

  static const List<String> _sensitiveKeySubstrings = [
    'password',
    'passwd',
    'pairing_token',
    'pairingtoken',
    'session_key',
    'sessionkey',
    'candidate_pw',
    'new_password',
    'auth_secret',
    'auth_key',
  ];

  IOSink? _sink;
  File? _file;
  int _eventCount = 0;
  bool _isFlushing = false;
  final List<String> _pendingLines = [];

  bool get active => _sink != null;
  File? get file => _file;
  int get eventCount => _eventCount;

  /// Kiểm tra xem tên trường có chứa thông tin nhạy cảm cần che giấu hay không.
  static bool isSensitiveKey(String key) {
    final lower = key.trim().toLowerCase();
    if (_exactSensitiveKeys.contains(lower)) return true;
    for (final sub in _sensitiveKeySubstrings) {
      if (lower.contains(sub)) return true;
    }
    return false;
  }

  /// Che toàn bộ giá trị của các trường nhạy cảm (đệ quy trên Map & List).
  static Map<String, Object?> redactMap(Map<String, Object?> data) {
    final out = <String, Object?>{};
    for (final entry in data.entries) {
      if (isSensitiveKey(entry.key)) {
        out[entry.key] = entry.value == null ? null : redactedValue;
      } else {
        out[entry.key] = _redactValue(entry.value);
      }
    }
    return out;
  }

  static Object? _redactValue(Object? value) {
    if (value is Map) {
      final typed = <String, Object?>{};
      for (final e in value.entries) {
        typed[e.key.toString()] = e.value;
      }
      return redactMap(typed);
    }
    if (value is List) {
      return value.map(_redactValue).toList(growable: false);
    }
    return value;
  }

  void _safeFlush() {
    final sink = _sink;
    if (sink == null || _isFlushing) return;
    _isFlushing = true;
    sink.flush().catchError((_) {}).whenComplete(() {
      _isFlushing = false;
      if (_pendingLines.isNotEmpty && _sink != null) {
        for (final l in _pendingLines) {
          _sink!.writeln(l);
        }
        _pendingLines.clear();
        _safeFlush();
      }
    });
  }

  Future<File?> startSession() async {
    try {
      await close();
      _pendingLines.clear();
      final dir = await _logDir();
      final ts = DateTime.now()
          .toIso8601String()
          .substring(0, 19)
          .replaceAll(':', '')
          .replaceAll('-', '');
      _file = File('${dir.path}/session_$ts.jsonl');
      _sink = _file!.openWrite(mode: FileMode.append);
      _eventCount = 0;
      event('session_start', {
        'app': 'datbike_flutter',
        'platform': Platform.operatingSystem,
        'build': appBuild,
      });
      return _file;
    } catch (_) {
      return null;
    }
  }

  Future<void> close() async {
    final sink = _sink;
    _sink = null;
    try {
      if (!_isFlushing && _pendingLines.isNotEmpty && sink != null) {
        for (final l in _pendingLines) {
          sink.writeln(l);
        }
        _pendingLines.clear();
      }
      await sink?.flush();
      await sink?.close();
    } catch (_) {}
  }

  /// Ghi lỗi app (crash / exception chưa được bắt) ra app_errors.jsonl.
  static Future<void> logAppError(String kind, Object error,
      [StackTrace? stackTrace]) async {
    try {
      final dir = await _logDir();
      final sink =
          File('${dir.path}/app_errors.jsonl').openWrite(mode: FileMode.append);
      sink.writeln(jsonEncode({
        'ts': DateTime.now().toIso8601String(),
        'build': appBuild,
        'kind': kind,
        'error': error.toString(),
        if (stackTrace != null)
          'stack': stackTrace.toString().split('\n').take(40).join('\n'),
      }));
      unawaited(() async {
        try {
          await sink.flush();
          await sink.close();
        } catch (_) {}
      }());
    } catch (_) {}
  }

  /// Ghi 1 event (đã tự động redact dữ liệu nhạy cảm) — không bao giờ throw.
  void event(String type, [Map<String, Object?> data = const {}]) {
    final sink = _sink;
    if (sink == null) return;
    try {
      final sanitized = data.isEmpty ? const <String, Object?>{} : redactMap(data);
      final line = jsonEncode({
        'ts': DateTime.now().toIso8601String(),
        'type': type,
        ...sanitized,
      });
      _eventCount++;
      if (_isFlushing) {
        _pendingLines.add(line);
      } else {
        sink.writeln(line);
        _safeFlush();
      }
    } catch (_) {
      try {
        final errLine = jsonEncode({
          'ts': DateTime.now().toIso8601String(),
          'type': type,
          'log_err': 'encode_failed',
        });
        if (_isFlushing) {
          _pendingLines.add(errLine);
        } else {
          sink.writeln(errLine);
          _safeFlush();
        }
      } catch (_) {}
    }
  }

  /// Hex dump gọn cho payload nhị phân.
  static String hex(List<int> bytes, {int maxBytes = 256}) {
    final show = bytes.length > maxBytes ? bytes.sublist(0, maxBytes) : bytes;
    final hex = show.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    return bytes.length > maxBytes ? '$hex …(+${bytes.length - maxBytes}B)' : hex;
  }

  /// Thử decode bytes thành chuỗi in được (để đọc giá trị characteristic).
  static String? tryUtf8(List<int> bytes) {
    try {
      final s = utf8.decode(bytes, allowMalformed: false);
      return s.codeUnits.every((c) => c >= 32 && c <= 126) ? s : null;
    } catch (_) {
      return null;
    }
  }

  static Future<Directory> _logDir() async {
    Directory? ext;
    if (Platform.isAndroid) {
      try {
        ext = await getExternalStorageDirectory();
      } catch (_) {}
    }
    final base = ext?.path ?? (await getApplicationDocumentsDirectory()).path;
    final dir = Directory('$base/ble_logs');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  static Future<List<FileSystemEntity>> listSessions() async {
    try {
      final dir = await _logDir();
      final files = dir.existsSync()
          ? dir.listSync().whereType<File>().toList()
          : <File>[];
      files.sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
      return files;
    } catch (_) {
      return <File>[];
    }
  }

  /// Đường dẫn thư mục log để hiển thị cho user.
  static Future<String> dirPath() async {
    try {
      return (await _logDir()).path;
    } catch (_) {
      return '';
    }
  }

  static Future<void> deleteAll() async {
    try {
      final dir = await _logDir();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}
