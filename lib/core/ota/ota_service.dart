// Dịch vụ tải thông tin và tệp firmware chính thức từ `vms.dat.bike`.
// - Quản lý vòng đời `http.Client` an toàn (luôn đóng trong `try/finally`).
// - Giữ nguyên phần mở rộng `.bin` / `.zip` theo URL.
// - Kiểm tra SHA-256 gắn đuôi 32 byte ESP-IDF cho `.bin`; KHÔNG giải nén và KHÔNG kiểm tra SHA-256 cho `.zip` heatshrink.

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'ota_codec.dart';
import 'ota_models.dart';

class OtaService {
  static const String baseUrl = 'https://vms.dat.bike/api/v1/firmware';
  static const String _cacheSubdir = 'ota_firmware';

  final http.Client Function() _clientFactory;
  final Future<Directory> Function() _cacheDirProvider;

  OtaService({
    http.Client Function()? clientFactory,
    Future<Directory> Function()? cacheDirProvider,
  })  : _clientFactory = clientFactory ?? http.Client.new,
        _cacheDirProvider = cacheDirProvider ?? getTemporaryDirectory;

  /// Truy vấn bản phát hành firmware mới nhất từ máy chủ Dat Bike VMS.
  Future<FirmwareRelease> fetchLatest({
    bool beta = false,
    bool dev = false,
  }) async {
    final uri = Uri.parse(
      '$baseUrl?beta=${beta ? 1 : 0}&dev=${dev ? 'true' : 'false'}',
    );
    final client = _clientFactory();
    try {
      final response = await client.get(uri).timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != 200) {
        throw OtaException(
          'Máy chủ firmware trả mã lỗi HTTP ${response.statusCode}.',
          statusCode: response.statusCode,
        );
      }
      final bodyText = utf8.decode(response.bodyBytes);
      final decoded = jsonDecode(bodyText);
      if (decoded is! Map<String, dynamic>) {
        throw const OtaException('Phản hồi API firmware không đúng định dạng JSON.');
      }
      return FirmwareRelease.fromJson(decoded, isBeta: beta, isDev: dev);
    } on OtaException {
      rethrow;
    } catch (e) {
      throw OtaException('Không thể kiểm tra bản cập nhật firmware: $e');
    } finally {
      client.close();
    }
  }

  /// Tải tệp firmware của một bo mạch về bộ nhớ đệm cục bộ.
  /// - Giữ nguyên đuôi `.bin` / `.zip` từ URL tải về.
  /// - Với `.bin` có `fw.hash` 64 ký tự hex: xác minh ESP-IDF SHA-256 (`sha256(bin[:-32]) == bin[-32:] == fw.hash`),
  ///   tự động xóa tệp hỏng và ném [OtaException] nếu sai lệch.
  /// - Với `.zip` (`controller` / `pcu` heatshrink): giữ nguyên vẹn dữ liệu nhị phân, KHÔNG giải nén.
  Future<File> downloadBoard(
    BoardFirmware fw, {
    void Function(int received, int total)? onProgress,
  }) async {
    final uri = Uri.tryParse(fw.location.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw OtaException(
        'Đường dẫn tải firmware của ${fw.board} không hợp lệ.',
        board: fw.target,
      );
    }

    final cacheDir = await _ensureCacheDir();
    final ext = fw.fileExtension;
    final filename = _buildCacheFilename(fw, uri, ext);
    final targetFile = File('${cacheDir.path}${Platform.pathSeparator}$filename');
    final partFile = File('${targetFile.path}.part');

    final client = _clientFactory();
    IOSink? sink;
    try {
      final request = http.Request('GET', uri);
      final streamed = await client.send(request).timeout(
        const Duration(seconds: 30),
      );
      if (streamed.statusCode != 200) {
        throw OtaException(
          'Tải firmware ${fw.board} thất bại (HTTP ${streamed.statusCode}).',
          statusCode: streamed.statusCode,
          board: fw.target,
        );
      }

      final total = streamed.contentLength ?? -1;
      var received = 0;

      if (await partFile.exists()) {
        await partFile.delete();
      }
      sink = partFile.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;

      final bytes = await partFile.readAsBytes();
      if (bytes.isEmpty) {
        await _safeDelete(partFile);
        throw OtaException(
          'Tệp firmware ${fw.board} tải về bị rỗng.',
          board: fw.target,
        );
      }

      final isZip =
          ext.toLowerCase() == '.zip' || fw.target?.isHeatshrinkZip == true;
      if (!isZip && OtaCodec.isSha256Hex64(fw.hash)) {
        final valid = OtaCodec.verifyEspIdfBinHash(bytes, fw.hash!);
        if (!valid) {
          await _safeDelete(partFile);
          await _safeDelete(targetFile);
          throw OtaException(
            'Tệp firmware ${fw.board} không khớp mã kiểm tra SHA-256 ESP-IDF. '
            'Đã xóa tệp hỏng để đảm bảo an toàn.',
            board: fw.target,
          );
        }
      }

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      return await partFile.rename(targetFile.path);
    } on OtaException {
      await _closeSink(sink);
      await _safeDelete(partFile);
      rethrow;
    } catch (e) {
      await _closeSink(sink);
      await _safeDelete(partFile);
      throw OtaException(
        'Lỗi tải firmware ${fw.board}: $e',
        board: fw.target,
      );
    } finally {
      await _closeSink(sink);
      client.close();
    }
  }

  /// Liệt kê các tệp firmware đã tải sẵn trong bộ nhớ đệm (khóa = tên tệp).
  Future<Map<String, File>> listCachedFiles() async {
    final cacheDir = await _getCacheDir();
    if (!await cacheDir.exists()) return const {};
    final result = <String, File>{};
    await for (final entity in cacheDir.list(followLinks: false)) {
      if (entity is File) {
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (name.endsWith('.part')) continue;
        result[name] = entity;
      }
    }
    return result;
  }

  /// Xóa toàn bộ tệp firmware trong bộ nhớ đệm.
  Future<void> clearCache() async {
    final cacheDir = await _getCacheDir();
    if (await cacheDir.exists()) {
      await cacheDir.delete(recursive: true);
    }
  }

  Future<Directory> _getCacheDir() async {
    final base = await _cacheDirProvider();
    return Directory('${base.path}${Platform.pathSeparator}$_cacheSubdir');
  }

  Future<Directory> _ensureCacheDir() async {
    final dir = await _getCacheDir();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _buildCacheFilename(BoardFirmware fw, Uri uri, String ext) {
    final urlBase = uri.pathSegments.isNotEmpty
        ? uri.pathSegments.last.trim()
        : '';
    if (urlBase.isNotEmpty &&
        (urlBase.toLowerCase().endsWith('.bin') ||
            urlBase.toLowerCase().endsWith('.zip'))) {
      return urlBase.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    }
    final safeBoard = fw.board.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final safeRev = (fw.revision ?? fw.shortHash7)
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final suffix = safeRev.isNotEmpty ? '_$safeRev' : '';
    return '$safeBoard$suffix$ext';
  }

  Future<void> _closeSink(IOSink? sink) async {
    if (sink == null) return;
    try {
      await sink.close();
    } catch (_) {}
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
