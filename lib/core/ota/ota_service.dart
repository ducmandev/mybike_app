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
  ///
  /// Khi máy chủ `vms.dat.bike` yêu cầu phiên đăng nhập (`HTTP 401/403`) và
  /// [allowS3CatalogFallback] bật (mặc định), tự động dùng danh mục bản phát hành
  /// chính hãng đã xác minh (tải trực tiếp tệp gốc từ AWS S3 `datbike.s3.ap-southeast-1.amazonaws.com`
  /// kèm kiểm tra SHA-256 ESP-IDF đầy đủ).
  Future<FirmwareRelease> fetchLatest({
    bool beta = false,
    bool dev = false,
    String? sessionToken,
    bool allowS3CatalogFallback = true,
  }) async {
    final uri = Uri.parse(
      '$baseUrl?beta=${beta ? 1 : 0}&dev=${dev ? 'true' : 'false'}',
    );
    final headers = <String, String>{
      'Accept': 'application/json',
    };
    final token = sessionToken?.trim();
    if (token != null && token.isNotEmpty) {
      headers['Cookie'] = 'SESSION_TOKEN=$token';
    }
    final client = _clientFactory();
    try {
      final response = await client
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 20));
      if ((response.statusCode == 401 || response.statusCode == 403) &&
          allowS3CatalogFallback) {
        return officialS3FallbackRelease(
          beta: beta,
          dev: dev,
          httpStatus: response.statusCode,
        );
      }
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
      return FirmwareRelease.fromJson(
        decoded,
        isBeta: beta,
        isDev: dev,
        source: FirmwareCatalogSource.vmsApi,
      );
    } on OtaException {
      rethrow;
    } catch (e) {
      throw OtaException('Không thể kiểm tra bản cập nhật firmware: $e');
    } finally {
      client.close();
    }
  }

  /// Danh mục bản phát hành chính hãng tải trực tiếp từ AWS S3 của Dat Bike
  /// (`datbike.s3.ap-southeast-1.amazonaws.com`, công khai đọc HTTP 200) dùng khi
  /// API metadata `vms.dat.bike/api/v1/firmware` trả `HTTP 401/403`.
  static FirmwareRelease officialS3FallbackRelease({
    bool beta = false,
    bool dev = false,
    int httpStatus = 401,
  }) {
    final notice =
        'API metadata vms.dat.bike đang yêu cầu đăng nhập (HTTP $httpStatus). '
        'Ứng dụng đã tự chuyển sang danh mục firmware chính hãng tải trực tiếp từ máy chủ AWS S3 Dat Bike (kiểm tra đủ SHA-256).';

    if (dev) {
      return FirmwareRelease(
        version: '1.14.0',
        releaseNote: 'Bản Dev v1.14.0 (rev e99f466) tải trực tiếp từ S3 Dat Bike.',
        isBeta: beta,
        isDev: true,
        source: FirmwareCatalogSource.officialS3Catalog,
        sourceNotice: notice,
        firmwares: const {
          'vcu': BoardFirmware(
            board: 'vcu',
            target: OtaBoardTarget.vcu,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/vcu-1.14.0-e99f466.bin',
            revision: 'e99f466',
            hash: 'e38b0fc0eb93b1c004d159316da1255edab4174b1be16205240b7e0a0af19605',
          ),
          'mainPcb': BoardFirmware(
            board: 'mainPcb',
            target: OtaBoardTarget.mainPcb,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/mainPcb-1.14.0-e99f466.bin',
            revision: 'e99f466',
            hash: 'a6f4c296076135aae9e00478290481c7516807d909d921724c9c5f9ba2a7207f',
          ),
          'lcd': BoardFirmware(
            board: 'lcd',
            target: OtaBoardTarget.frontPcb,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/lcd-1.14.0-e99f466.bin',
            revision: 'e99f466',
            hash: '57b115d7cdfb028f7d3b545d1e99abc6345da73630e274f8443f5cca87ca4061',
          ),
          'bms': BoardFirmware(
            board: 'bms',
            target: OtaBoardTarget.bms,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/bms-1.14.0-e99f466.bin',
            revision: 'e99f466',
            hash: '8c02b0735b0358e708fb51418a0f4a442ee904df8126a2ffce511eac700735d7',
          ),
          'controller': BoardFirmware(
            board: 'controller',
            target: OtaBoardTarget.controller,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/controller-1.14.0-e99f466.zip',
            revision: 'e99f466',
            hash: '896e9a7',
          ),
          'pcu': BoardFirmware(
            board: 'pcu',
            target: OtaBoardTarget.pcu,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Dev/pcu-1.14.0-e99f466.zip',
            revision: 'e99f466',
            hash: '5670122',
          ),
        },
      );
    }

    if (beta) {
      return FirmwareRelease(
        version: '1.14.1',
        releaseNote: 'Sửa một lỗi khiến xe Era không thể chạy sau khi vừa khởi động',
        isBeta: true,
        isDev: false,
        source: FirmwareCatalogSource.officialS3Catalog,
        sourceNotice: notice,
        firmwares: const {
          'vcu': BoardFirmware(
            board: 'vcu',
            target: OtaBoardTarget.vcu,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/vcu-1.14.1-c928cad.bin',
            revision: 'c928cad',
            hash: 'a565fe136271524f03891c586215ccd20916c4d0bd369a37a5fe1b1ed06e0890',
          ),
          'mainPcb': BoardFirmware(
            board: 'mainPcb',
            target: OtaBoardTarget.mainPcb,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/mainPcb-1.14.1-c928cad.bin',
            revision: 'c928cad',
            hash: '2425768650218eff33d9c700b2bd5b0ea43cd261c759b67ed39916ed774fb019',
          ),
          'lcd': BoardFirmware(
            board: 'lcd',
            target: OtaBoardTarget.frontPcb,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/lcd-1.14.1-c928cad.bin',
            revision: 'c928cad',
            hash: '57b115d7cdfb028f7d3b545d1e99abc6345da73630e274f8443f5cca87ca4061',
          ),
          'bms': BoardFirmware(
            board: 'bms',
            target: OtaBoardTarget.bms,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/bms-1.14.1-c928cad.bin',
            revision: 'c928cad',
            hash: '8c02b0735b0358e708fb51418a0f4a442ee904df8126a2ffce511eac700735d7',
          ),
          'controller': BoardFirmware(
            board: 'controller',
            target: OtaBoardTarget.controller,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/controller-1.14.1-c928cad.zip',
            revision: 'c928cad',
            hash: '896e9a7',
          ),
          'pcu': BoardFirmware(
            board: 'pcu',
            target: OtaBoardTarget.pcu,
            location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/pcu-1.14.1-c928cad.zip',
            revision: 'c928cad',
            hash: '5670122',
          ),
        },
      );
    }

    // Prod mặc định: v1.15.0 (rev 0305204) — bản chính thức mới nhất trên S3 Dat Bike.
    return FirmwareRelease(
      version: '1.15.0',
      releaseNote:
          '- Nhiều cải tiến cho việc sạc và sử dụng xe ổn định hơn.\n'
          '- Màn hình LCD hiển thị thêm thanh vị trí tay ga, giúp nhận diện phanh động cơ và mức ga dễ dàng hơn.',
      isBeta: false,
      isDev: false,
      source: FirmwareCatalogSource.officialS3Catalog,
      sourceNotice: notice,
      firmwares: const {
        'vcu': BoardFirmware(
          board: 'vcu',
          target: OtaBoardTarget.vcu,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/vcu-1.15.0-0305204.bin',
          revision: '0305204',
          hash: '6f443d8d6d0eb6cd5dc33812dd88c68118e1d04434e37f402762f2b82e07f4bc',
        ),
        'mainPcb': BoardFirmware(
          board: 'mainPcb',
          target: OtaBoardTarget.mainPcb,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/mainPcb-1.15.0-0305204.bin',
          revision: '0305204',
          hash: '9c0f81a7d853d2bcecd0685a4dd4309a8fc2feef88b9206aae9ea3b230f75ea5',
        ),
        'lcd': BoardFirmware(
          board: 'lcd',
          target: OtaBoardTarget.frontPcb,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/lcd-1.15.0-0305204.bin',
          revision: '0305204',
          hash: '0d8a2ef5cfd7b9d56b4f4d2f7b08b93928f5c3bdba6f9ef968f00d007e50a800',
        ),
        'bms': BoardFirmware(
          board: 'bms',
          target: OtaBoardTarget.bms,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/bms-1.15.0-0305204.bin',
          revision: '0305204',
          hash: 'e701bbe98043976857bd0b5b6570b23322320d5fc3a8a952e549ad6999bccddb',
        ),
        'controller': BoardFirmware(
          board: 'controller',
          target: OtaBoardTarget.controller,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/controller-1.15.0-0305204.zip',
          revision: '0305204',
          hash: '47ec39c',
        ),
        'pcu': BoardFirmware(
          board: 'pcu',
          target: OtaBoardTarget.pcu,
          location: 'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/pcu-1.15.0-0305204.zip',
          revision: '0305204',
          hash: '4833945',
        ),
      },
    );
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
