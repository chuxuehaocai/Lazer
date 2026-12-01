import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../utils/system_http.dart';

/// A release download that could not be completed or verified.
class UpdateDownloadException implements Exception {
  const UpdateDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How far a release download has progressed.
class UpdateDownloadProgress {
  const UpdateDownloadProgress({required this.received, required this.total});

  final int received;

  /// The expected size, or 0 when the server did not say.
  final int total;

  /// 0..1, or null when the total is unknown (an indeterminate spinner).
  double? get fraction => total > 0 ? (received / total).clamp(0.0, 1.0) : null;
}

/// Downloads a release asset into a temporary file, verifying its checksum.
///
/// The archive is written to `<destination>.part` and only renamed once the
/// size and SHA-256 agree with the release, so an interrupted or tampered
/// download can never be offered to the installer as a finished package.
class UpdateDownloader {
  UpdateDownloader({
    Future<http.Client> Function()? openClient,
    this.timeout = const Duration(seconds: 30),
  }) : _openClient = openClient ?? _systemProxyClient;

  final Future<http.Client> Function() _openClient;

  /// Applies to the response headers, not the whole body: a slow but alive
  /// download continues while a dead connection fails in half a minute.
  final Duration timeout;

  /// Downloads [url] to [destination] and returns the verified file.
  ///
  /// [expectedSha256] wins when it is set (GitHub reports `digest` for newer
  /// uploads). Otherwise [checksumUrl] is fetched and its first 64-hex token
  /// compared, because the release publishes a `<asset>.sha256` sidecar for
  /// every archive. When neither exists the package is accepted but
  /// [UpdateDownloadResult.verified] is false.
  Future<UpdateDownloadResult> download({
    required Uri url,
    required File destination,
    String? expectedSha256,
    Uri? checksumUrl,
    int expectedSize = 0,
    void Function(UpdateDownloadProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final Directory parent = destination.parent;
    if (!parent.existsSync()) await parent.create(recursive: true);
    final File part = File('${destination.path}.part');
    if (part.existsSync()) await part.delete();

    final http.Client client = await _openClient();
    try {
      final http.Request request = http.Request('GET', url)
        ..headers['User-Agent'] = 'Lazer-Updater'
        ..followRedirects = true;
      final http.StreamedResponse response = await client
          .send(request)
          .timeout(timeout);
      if (response.statusCode != 200) {
        throw UpdateDownloadException('下载失败：HTTP ${response.statusCode}');
      }
      final int total = response.contentLength ?? expectedSize;
      final _DigestCollector collector = _DigestCollector();
      final ByteConversionSink hasher = sha256.startChunkedConversion(collector);
      final IOSink sink = part.openWrite();
      int received = 0;
      int lastReport = 0;
      try {
        await for (final List<int> chunk in response.stream) {
          if (isCancelled?.call() ?? false) {
            throw const UpdateDownloadException('已取消下载');
          }
          sink.add(chunk);
          hasher.add(chunk);
          received += chunk.length;
          // A progress notification per network chunk would rebuild the dialog
          // thousands of times for a large archive.
          if (received - lastReport >= 256 * 1024) {
            lastReport = received;
            onProgress?.call(
              UpdateDownloadProgress(received: received, total: total),
            );
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      hasher.close();
      onProgress?.call(
        UpdateDownloadProgress(received: received, total: total),
      );
      if (expectedSize > 0 && received != expectedSize) {
        throw UpdateDownloadException(
          '下载不完整：得到 $received 字节，应为 $expectedSize 字节',
        );
      }
      final String actual = collector.value?.toString() ?? '';
      String? wanted = expectedSha256?.toLowerCase();
      if (wanted == null && checksumUrl != null) {
        wanted = await _fetchChecksum(client, checksumUrl);
      }
      if (wanted != null && wanted != actual) {
        throw const UpdateDownloadException('校验失败：文件与发布页记录不一致');
      }
      await part.rename(destination.path);
      return UpdateDownloadResult(
        file: destination,
        bytes: received,
        sha256: actual,
        verified: wanted != null,
      );
    } on UpdateDownloadException {
      await _deleteQuietly(part);
      rethrow;
    } on TimeoutException {
      await _deleteQuietly(part);
      throw const UpdateDownloadException('下载超时，请检查网络或代理设置');
    } catch (error) {
      await _deleteQuietly(part);
      throw UpdateDownloadException('下载失败：$error');
    } finally {
      client.close();
    }
  }

  /// Reads the `<asset>.sha256` sidecar the release workflow writes next to
  /// every archive; the format is `hash  filename`.
  Future<String?> _fetchChecksum(http.Client client, Uri url) async {
    try {
      final http.Response response = await client
          .get(url, headers: const <String, String>{'User-Agent': 'Lazer-Updater'})
          .timeout(timeout);
      if (response.statusCode != 200) return null;
      final RegExpMatch? match = RegExp(
        r'[a-fA-F0-9]{64}',
      ).firstMatch(utf8.decode(response.bodyBytes, allowMalformed: true));
      return match?.group(0)?.toLowerCase();
    } catch (_) {
      // A missing sidecar must not fail a download that the API digest already
      // vouched for.
      return null;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (file.existsSync()) await file.delete();
    } catch (_) {}
  }

  /// The production transport, routed through the same system proxy as the
  /// release check. Without that hop the mirror is unreachable on exactly the
  /// networks this feature exists for.
  static Future<http.Client> _systemProxyClient() async {
    final SystemHttpProxy? proxy = await SystemHttpProxy.resolve();
    return openExternalClient(
      proxy: proxy,
      connectionTimeout: const Duration(seconds: 20),
    );
  }
}

/// A finished download.
class UpdateDownloadResult {
  const UpdateDownloadResult({
    required this.file,
    required this.bytes,
    required this.sha256,
    required this.verified,
  });

  final File file;
  final int bytes;
  final String sha256;

  /// Whether a published checksum was compared.
  final bool verified;
}

class _DigestCollector implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
