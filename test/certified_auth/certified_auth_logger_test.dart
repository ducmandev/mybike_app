import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_logger.dart';

void main() {
  group('CertifiedAuthLogger', () {
    test('enforces ring buffer maxEntries capacity', () {
      final logger = CertifiedAuthLogger(
        maxEntries: 3,
        enableFilePersistence: false,
      );
      addTearDown(logger.dispose);

      for (var i = 1; i <= 5; i++) {
        logger.info(
          CertifiedLogCategory.vms,
          'step_$i',
          'Message $i',
          durationMs: i * 10,
        );
      }

      expect(logger.entries.length, 3);
      expect(logger.entries.map((e) => e.step).toList(), [
        'step_3',
        'step_4',
        'step_5',
      ]);
    });

    test('emits updates on both Stream and ChangeNotifier', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);

      var notifiedCount = 0;
      logger.addListener(() => notifiedCount++);

      final streamed = <int>[];
      final sub = logger.stream.listen((list) => streamed.add(list.length));
      addTearDown(sub.cancel);

      logger.info(CertifiedLogCategory.keystore, 'gen', 'Generated key');
      logger.warn(CertifiedLogCategory.ble, 'read', 'Slow read');
      await Future<void>.delayed(Duration.zero);

      expect(notifiedCount, 2);
      expect(streamed, [1, 2]);
      expect(logger.entriesForCategory(CertifiedLogCategory.keystore).length, 1);
      expect(logger.entriesForCategory(CertifiedLogCategory.ble).length, 1);
      expect(logger.entriesForCategory(null).length, 2);

      logger.clear();
      expect(logger.entries, isEmpty);
      expect(notifiedCount, 3);
    });

    test('redacts Bearer, X-Google-ID-Token, and password on export while keeping prefix/length for tokens', () {
      final logger = CertifiedAuthLogger(
        enableFilePersistence: false,
        clock: () => DateTime.utc(2026, 12, 31, 12, 0, 0),
      );
      addTearDown(logger.dispose);

      const bearerSecret = 'eyJhbGciOiJFUzI1NiJ9.payload.signature12345';
      const googleSecret = 'googIdToken_9876543210_secret_value';
      const ownerPwd = 'superSecretOwnerPwd99';

      logger.info(
        CertifiedLogCategory.vms,
        'firmware_list',
        'Calling VMS with Bearer $bearerSecret and X-Google-ID-Token: $googleSecret',
        data: <String, dynamic>{
          'headers': <String, dynamic>{
            'Authorization': 'Bearer $bearerSecret',
            'X-Google-ID-Token': googleSecret,
            'Cache-Control': 'no-cache',
          },
          'ownerPassword': ownerPwd,
          'status': 200,
        },
      );

      final redactedText = logger.exportAsText(redactSecrets: true);
      expect(redactedText, isNot(contains(bearerSecret)));
      expect(redactedText, isNot(contains(googleSecret)));
      expect(redactedText, isNot(contains(ownerPwd)));
      // Prefix and length remain visible for tokens.
      expect(redactedText, contains('Bearer eyJhbG…[REDACTED len=${bearerSecret.length}]'));
      expect(redactedText, contains('googId…[REDACTED len=${googleSecret.length}]'));
      // Password does NOT reveal prefix.
      expect(redactedText, contains('[REDACTED len=${ownerPwd.length}]'));
      expect(redactedText, isNot(contains('superS')));
      // Non-sensitive fields preserved.
      expect(redactedText, contains('no-cache'));

      final rawText = logger.exportAsText(redactSecrets: false);
      expect(rawText, contains(bearerSecret));
      expect(rawText, contains(googleSecret));
      expect(rawText, contains(ownerPwd));
    });

    test('persists daily JSONL file with redaction enabled by default', () async {
      final tempDir = await Directory.systemTemp.createTemp('cert_auth_log_test_');
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final logger = CertifiedAuthLogger(
        enableFilePersistence: true,
        redactPersistedLogs: true,
        logDirectoryProvider: () async => tempDir,
        clock: () => DateTime.utc(2026, 12, 31, 8, 30, 0),
      );
      addTearDown(logger.dispose);

      const secret = 'eyJhbGciOiJFUzI1NiIsInR5cCI6IkpXVCJ9.body.sig';
      logger.info(
        CertifiedLogCategory.vms,
        'attest_register',
        'Testing persistence',
        data: {'Authorization': 'Bearer $secret'},
      );
      await logger.flush();

      final logPath = await logger.getLogFilePath();
      expect(logPath, isNotNull);
      expect(logPath!, endsWith('certified_auth_2026-12-31.jsonl'));

      final lines = await File(logPath).readAsLines();
      expect(lines.length, 1);
      final decoded = jsonDecode(lines.first) as Map<String, dynamic>;
      expect(decoded['step'], 'attest_register');
      expect(decoded['category'], 'vms');
      expect(decoded['data']['Authorization'], 'Bearer eyJhbG…[REDACTED len=${secret.length}]');
      expect(lines.first, isNot(contains(secret)));

      final snapshotFile = await logger.writeExportSnapshotFile(redactSecrets: true);
      expect(snapshotFile, isNotNull);
      expect(snapshotFile!.existsSync(), isTrue);
    });

    test('formatHex formats bytes and truncates long payloads cleanly', () {
      expect(CertifiedAuthLogger.formatHex([0x00, 0x0a, 0xff]), '00 0a ff');
      expect(
        CertifiedAuthLogger.formatHex([1, 2, 3, 4, 5], maxBytes: 3),
        '01 02 03 …(+2B)',
      );
    });
  });
}
