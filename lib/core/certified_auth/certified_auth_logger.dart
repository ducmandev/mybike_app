// Standalone diagnostic logger for Dat Bike v1.15.1 Certified Auth Lab.
// Completely isolated from BleLogger — maintains an in-memory ring buffer,
// broadcast Stream + ChangeNotifier for live UI updates, persistent JSONL file
// logging under <appDocuments>/certified_auth_logs/, and secret-redacted export.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Diagnostic categories for Certified Auth Lab events.
enum CertifiedLogCategory {
  keystore,
  vms,
  ble,
  protocol,
  error,
}

/// Severity levels for Certified Auth Lab log entries.
enum CertifiedLogLevel {
  debug,
  info,
  warn,
  error,
}

/// Structured diagnostic log entry emitted by [CertifiedAuthLogger].
class CertifiedLogEntry {
  const CertifiedLogEntry({
    required this.timestamp,
    required this.level,
    required this.category,
    required this.step,
    required this.message,
    this.data,
    this.durationMs,
  });

  final DateTime timestamp;
  final CertifiedLogLevel level;
  final CertifiedLogCategory category;
  final String step;
  final String message;
  final Map<String, dynamic>? data;
  final int? durationMs;

  Map<String, dynamic> toJson({bool redactSecrets = false}) {
    final safeMessage = redactSecrets
        ? CertifiedAuthLogger.redactInlineSecrets(message)
        : message;
    final safeData = data == null
        ? null
        : (redactSecrets ? CertifiedAuthLogger.redactMap(data!) : data);
    return <String, dynamic>{
      'timestamp': timestamp.toUtc().toIso8601String(),
      'level': level.name,
      'category': category.name,
      'step': step,
      'message': safeMessage,
      'data': ?safeData,
      'durationMs': ?durationMs,
    };
  }

  factory CertifiedLogEntry.fromJson(Map<String, dynamic> json) {
    final rawLevel = (json['level'] ?? 'info').toString().toLowerCase();
    final rawCategory = (json['category'] ?? 'protocol').toString().toLowerCase();
    return CertifiedLogEntry(
      timestamp: DateTime.tryParse((json['timestamp'] ?? '').toString()) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      level: CertifiedLogLevel.values.firstWhere(
        (e) => e.name == rawLevel,
        orElse: () => CertifiedLogLevel.info,
      ),
      category: CertifiedLogCategory.values.firstWhere(
        (e) => e.name == rawCategory,
        orElse: () => CertifiedLogCategory.protocol,
      ),
      step: (json['step'] ?? '').toString(),
      message: (json['message'] ?? '').toString(),
      data: json['data'] is Map
          ? Map<String, dynamic>.from(json['data'] as Map)
          : null,
      durationMs: json['durationMs'] is num
          ? (json['durationMs'] as num).toInt()
          : null,
    );
  }

  /// Formats this entry as a human-readable single/multi-line diagnostic block.
  String toFormattedText({bool redactSecrets = true}) {
    final ts = timestamp.toUtc().toIso8601String();
    final lvl = level.name.toUpperCase().padRight(5);
    final cat = category.name.toUpperCase().padRight(8);
    final dur = durationMs != null ? ' (${durationMs}ms)' : '';
    final msg = redactSecrets
        ? CertifiedAuthLogger.redactInlineSecrets(message)
        : message;
    final buf = StringBuffer('[$ts] [$lvl] [$cat] [$step]$dur $msg');
    if (data != null && data!.isNotEmpty) {
      final safeData =
          redactSecrets ? CertifiedAuthLogger.redactMap(data!) : data!;
      final encoded = const JsonEncoder.withIndent('  ').convert(safeData);
      buf
        ..writeln()
        ..write(encoded);
    }
    return buf.toString();
  }
}

/// Callback returning the directory where JSONL logs should be stored.
typedef CertifiedLogDirectoryProvider = Future<Directory> Function();

/// Standalone ring-buffered + JSONL persistent logger for the Certified Auth Lab.
class CertifiedAuthLogger extends ChangeNotifier {
  CertifiedAuthLogger({
    this.maxEntries = 500,
    this.enableFilePersistence = true,
    this.redactPersistedLogs = true,
    CertifiedLogDirectoryProvider? logDirectoryProvider,
    DateTime Function()? clock,
  })  : assert(maxEntries > 0, 'maxEntries must be positive'),
        _clock = clock ?? DateTime.now {
    _logDirectoryProvider = logDirectoryProvider;
  }

  /// Maximum entries retained in the in-memory ring buffer.
  final int maxEntries;

  /// Whether each log entry is also appended to a daily JSONL file.
  final bool enableFilePersistence;

  /// Whether sensitive tokens/passwords are redacted before writing to JSONL on disk.
  final bool redactPersistedLogs;

  late final CertifiedLogDirectoryProvider? _logDirectoryProvider;
  final DateTime Function() _clock;

  final ListQueue<CertifiedLogEntry> _buffer = ListQueue<CertifiedLogEntry>();
  final StreamController<List<CertifiedLogEntry>> _controller =
      StreamController<List<CertifiedLogEntry>>.broadcast();

  File? _currentLogFile;
  String? _currentDateTag;
  Future<void> _writeChain = Future<void>.value();
  bool _disposed = false;

  /// Keys whose values are always redacted as secrets (prefix + length kept for tokens).
  static const Set<String> _tokenLikeKeys = <String>{
    'authorization',
    'x-google-id-token',
    'googleidtoken',
    'google_id_token',
    'bearertoken',
    'bearer_token',
    'accesstoken',
    'access_token',
    'idtoken',
    'id_token',
    'refreshtoken',
    'refresh_token',
    'integritytoken',
    'integrity_token',
    'sessiontoken',
    'session_token',
    'token',
    'jwt',
  };

  /// Keys whose values must be redacted WITHOUT revealing any prefix characters.
  static const Set<String> _strictSecretKeys = <String>{
    'password',
    'ownerpassword',
    'owner_password',
    'passwd',
    'pwd',
    'pin',
    'passcode',
    'secret',
    'privatekey',
    'private_key',
    'pairingtoken',
    'pairing_token',
  };

  static final RegExp _bearerInlineRegex = RegExp(
    r'(Bearer\s+)([A-Za-z0-9\-._~+/=]{6,})',
    caseSensitive: false,
  );

  static final RegExp _googleTokenInlineRegex = RegExp(
    r'(X-Google-ID-Token\s*[:=]\s*)([^\s,;"]+)',
    caseSensitive: false,
  );

  /// Immutable snapshot of all buffered entries in chronological order.
  List<CertifiedLogEntry> get entries =>
      List<CertifiedLogEntry>.unmodifiable(_buffer);

  /// Broadcast stream emitting updated entry snapshots after each change.
  Stream<List<CertifiedLogEntry>> get stream => _controller.stream;

  /// Path of the currently active JSONL log file, if one has been initialized.
  String? get currentLogFilePath => _currentLogFile?.path;

  /// Returns entries optionally filtered by [category] (null returns all).
  List<CertifiedLogEntry> entriesForCategory(CertifiedLogCategory? category) {
    if (category == null) return entries;
    return List<CertifiedLogEntry>.unmodifiable(
      _buffer.where((e) => e.category == category),
    );
  }

  /// Appends a structured [CertifiedLogEntry] to the ring buffer, notifies UI
  /// listeners/stream subscribers, and queues persistent JSONL append.
  void log({
    required CertifiedLogLevel level,
    required CertifiedLogCategory category,
    required String step,
    required String message,
    Map<String, dynamic>? data,
    int? durationMs,
  }) {
    final entry = CertifiedLogEntry(
      timestamp: _clock().toUtc(),
      level: level,
      category: category,
      step: step,
      message: message,
      data: data == null ? null : Map<String, dynamic>.from(data),
      durationMs: durationMs,
    );

    if (_buffer.length >= maxEntries) {
      _buffer.removeFirst();
    }
    _buffer.addLast(entry);

    _emitUpdate();

    if (enableFilePersistence) {
      _enqueuePersist(entry);
    }
  }

  void debug(
    CertifiedLogCategory category,
    String step,
    String message, {
    Map<String, dynamic>? data,
    int? durationMs,
  }) {
    log(
      level: CertifiedLogLevel.debug,
      category: category,
      step: step,
      message: message,
      data: data,
      durationMs: durationMs,
    );
  }

  void info(
    CertifiedLogCategory category,
    String step,
    String message, {
    Map<String, dynamic>? data,
    int? durationMs,
  }) {
    log(
      level: CertifiedLogLevel.info,
      category: category,
      step: step,
      message: message,
      data: data,
      durationMs: durationMs,
    );
  }

  void warn(
    CertifiedLogCategory category,
    String step,
    String message, {
    Map<String, dynamic>? data,
    int? durationMs,
  }) {
    log(
      level: CertifiedLogLevel.warn,
      category: category,
      step: step,
      message: message,
      data: data,
      durationMs: durationMs,
    );
  }

  void error(
    String step,
    String message, {
    CertifiedLogCategory category = CertifiedLogCategory.error,
    Map<String, dynamic>? data,
    int? durationMs,
    Object? err,
    StackTrace? stackTrace,
  }) {
    final mergedData = <String, dynamic>{
      ...?data,
      if (err != null) 'error': err.toString(),
      if (stackTrace != null)
        'stackTrace': stackTrace.toString().split('\n').take(12).join('\n'),
    };
    log(
      level: CertifiedLogLevel.error,
      category: category,
      step: step,
      message: message,
      data: mergedData.isEmpty ? null : mergedData,
      durationMs: durationMs,
    );
  }

  /// Clears the in-memory ring buffer and notifies listeners.
  void clear() {
    _buffer.clear();
    _emitUpdate();
  }

  /// Exports all buffered log entries as human-readable text.
  ///
  /// When [redactSecrets] is `true` (default), `Bearer`, `X-Google-ID-Token`,
  /// and other sensitive fields are redacted while keeping a short prefix and
  /// length for tokens so diagnostics remain useful.
  String exportAsText({
    bool redactSecrets = true,
    CertifiedLogCategory? category,
  }) {
    final list = entriesForCategory(category);
    final header = StringBuffer()
      ..writeln('# Dat Bike v1.15.1 Certified Auth Lab Diagnostic Log')
      ..writeln('# Exported: ${_clock().toUtc().toIso8601String()}')
      ..writeln('# Entries: ${list.length} (redactSecrets=$redactSecrets)')
      ..writeln('# ------------------------------------------------------------');
    for (final entry in list) {
      header
        ..writeln(entry.toFormattedText(redactSecrets: redactSecrets))
        ..writeln();
    }
    return header.toString().trimRight();
  }

  /// Exports all buffered entries as JSONL lines.
  String exportAsJsonl({
    bool redactSecrets = true,
    CertifiedLogCategory? category,
  }) {
    final list = entriesForCategory(category);
    return list
        .map((e) => jsonEncode(e.toJson(redactSecrets: redactSecrets)))
        .join('\n');
  }

  /// Ensures the daily JSONL log file exists and returns its [File] (useful for
  /// `share_plus` sharing). Returns `null` if file storage is unavailable.
  Future<File?> ensureLogFile() async {
    if (!enableFilePersistence) return null;
    try {
      await flush();
      final file = await _resolveDailyFile();
      if (!file.existsSync()) {
        await file.create(recursive: true);
      }
      return file;
    } catch (_) {
      return null;
    }
  }

  /// Returns the current daily JSONL file path (creating the directory/file if
  /// needed), or `null` if persistence is disabled/unavailable.
  Future<String?> getLogFilePath() async {
    final file = await ensureLogFile();
    return file?.path;
  }

  /// Writes a fresh export snapshot (redacted by default) to a `.jsonl` file in
  /// the log directory and returns it for sharing via `share_plus`.
  Future<File?> writeExportSnapshotFile({bool redactSecrets = true}) async {
    try {
      final dir = await _resolveLogDirectory();
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      final ts = _clock()
          .toUtc()
          .toIso8601String()
          .replaceAll(':', '')
          .replaceAll('-', '')
          .split('.')
          .first;
      final file = File('${dir.path}/certified_auth_export_$ts.jsonl');
      final content = exportAsJsonl(redactSecrets: redactSecrets);
      await file.writeAsString(content.isEmpty ? '' : '$content\n');
      return file;
    } catch (_) {
      return null;
    }
  }

  /// Waits for all queued JSONL disk writes to complete.
  Future<void> flush() => _writeChain;

  @override
  void dispose() {
    _disposed = true;
    unawaited(_controller.close());
    super.dispose();
  }

  void _emitUpdate() {
    if (_disposed) return;
    final snapshot = entries;
    if (!_controller.isClosed) {
      _controller.add(snapshot);
    }
    notifyListeners();
  }

  void _enqueuePersist(CertifiedLogEntry entry) {
    final line = jsonEncode(entry.toJson(redactSecrets: redactPersistedLogs));
    _writeChain = _writeChain.then((_) async {
      try {
        final file = await _resolveDailyFile();
        await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
      } catch (_) {
        // Swallow IO / MissingPluginException so logging never breaks app/tests.
      }
    });
  }

  Future<Directory> _resolveLogDirectory() async {
    if (_logDirectoryProvider != null) {
      return _logDirectoryProvider();
    }
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}/certified_auth_logs');
  }

  Future<File> _resolveDailyFile() async {
    final now = _clock().toUtc();
    final dateTag =
        '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
    if (_currentLogFile != null && _currentDateTag == dateTag) {
      return _currentLogFile!;
    }
    final dir = await _resolveLogDirectory();
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    _currentDateTag = dateTag;
    _currentLogFile = File('${dir.path}/certified_auth_$dateTag.jsonl');
    return _currentLogFile!;
  }

  // ==================== REDACTION & HEX HELPERS ====================

  /// Formats binary bytes as lowercase hex (`aa bb cc ...`), truncating safely.
  static String formatHex(List<int> bytes, {int maxBytes = 256}) {
    if (bytes.isEmpty) return '';
    final slice = bytes.length > maxBytes ? bytes.sublist(0, maxBytes) : bytes;
    final hex = slice.map((b) => (b & 0xFF).toRadixString(16).padLeft(2, '0')).join(' ');
    if (bytes.length > maxBytes) {
      return '$hex …(+${bytes.length - maxBytes}B)';
    }
    return hex;
  }

  /// Redacts a secret string while optionally preserving a short prefix and
  /// total length for debugging (e.g. `Bearer eyJhbG…[REDACTED len=128]`).
  static String redactSecretValue(String raw, {bool revealPrefix = true}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';

    final lower = trimmed.toLowerCase();
    if (lower.startsWith('bearer ')) {
      final tokenPart = trimmed.substring(7).trim();
      final redactedToken = _redactTokenPart(tokenPart, revealPrefix: revealPrefix);
      return 'Bearer $redactedToken';
    }

    return _redactTokenPart(trimmed, revealPrefix: revealPrefix);
  }

  static String _redactTokenPart(String token, {required bool revealPrefix}) {
    final len = token.length;
    if (!revealPrefix || len <= 10) {
      return '[REDACTED len=$len]';
    }
    final prefix = token.substring(0, 6);
    return '$prefix…[REDACTED len=$len]';
  }

  /// Redacts inline `Bearer <token>` and `X-Google-ID-Token: <token>` sequences
  /// inside free-form log messages.
  static String redactInlineSecrets(String input) {
    var out = input.replaceAllMapped(_bearerInlineRegex, (m) {
      final prefix = m.group(1) ?? 'Bearer ';
      final token = m.group(2) ?? '';
      return '$prefix${_redactTokenPart(token, revealPrefix: true)}';
    });
    out = out.replaceAllMapped(_googleTokenInlineRegex, (m) {
      final prefix = m.group(1) ?? 'X-Google-ID-Token: ';
      final token = m.group(2) ?? '';
      return '$prefix${_redactTokenPart(token, revealPrefix: true)}';
    });
    return out;
  }

  /// Recursively redacts sensitive keys and inline bearer tokens inside [data].
  static Map<String, dynamic> redactMap(Map<String, dynamic> data) {
    final out = <String, dynamic>{};
    for (final entry in data.entries) {
      final key = entry.key;
      final normalizedKey = key.trim().toLowerCase();
      final value = entry.value;

      if (_isStrictSecretKey(normalizedKey)) {
        out[key] = _redactSecretField(value, revealPrefix: false);
      } else if (_isTokenLikeKey(normalizedKey)) {
        out[key] = _redactSecretField(value, revealPrefix: true);
      } else {
        out[key] = _redactArbitraryValue(value);
      }
    }
    return out;
  }

  static bool _isStrictSecretKey(String lowerKey) {
    if (_strictSecretKeys.contains(lowerKey)) return true;
    return lowerKey.contains('password') ||
        lowerKey.contains('passwd') ||
        lowerKey.contains('private_key') ||
        lowerKey.contains('privatekey');
  }

  static bool _isTokenLikeKey(String lowerKey) {
    if (_tokenLikeKeys.contains(lowerKey)) return true;
    return lowerKey.contains('authorization') ||
        lowerKey.contains('id-token') ||
        lowerKey.contains('id_token') ||
        lowerKey.contains('bearer') ||
        lowerKey.contains('integrity_token') ||
        lowerKey.contains('integritytoken');
  }

  static dynamic _redactSecretField(dynamic value, {required bool revealPrefix}) {
    if (value == null) return null;
    if (value is String) {
      return redactSecretValue(value, revealPrefix: revealPrefix);
    }
    return '[REDACTED]';
  }

  static dynamic _redactArbitraryValue(dynamic value) {
    if (value is Map) {
      final typed = <String, dynamic>{};
      for (final e in value.entries) {
        typed[e.key.toString()] = e.value;
      }
      return redactMap(typed);
    }
    if (value is List) {
      return value.map(_redactArbitraryValue).toList(growable: false);
    }
    if (value is String) {
      return redactInlineSecrets(value);
    }
    return value;
  }
}
