import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lazer_nextgen/updates/update_download.dart';

/// A client that answers with [body] in fixed-size chunks.
class _FakeClient extends http.BaseClient {
  _FakeClient(this.body, {this.status = 200, this.declaredLength, this.chunk});

  final List<int> body;
  final int status;
  final int? declaredLength;
  final int? chunk;
  int requests = 0;
  Uri? lastUrl;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    lastUrl = request.url;
    final int size = chunk ?? body.length;
    final List<List<int>> parts = <List<int>>[
      for (int index = 0; index < body.length; index += size)
        body.sublist(index, (index + size).clamp(0, body.length)),
    ];
    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(parts),
      status,
      contentLength: declaredLength ?? body.length,
    );
  }
}

/// A client that answers per path, for a package plus its `.sha256` sidecar.
class _RoutedClient extends http.BaseClient {
  _RoutedClient(this.routes);

  final Map<String, List<int>> routes;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final List<int>? body = routes[request.url.path];
    if (body == null) {
      return http.StreamedResponse(const Stream<List<int>>.empty(), 404,
          contentLength: 0);
    }
    return http.StreamedResponse(
      Stream<List<int>>.value(body),
      200,
      contentLength: body.length,
    );
  }
}

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('lazer-update-download-');
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('downloads, hashes and renames the finished package', () async {
    final Uint8List payload = Uint8List.fromList(
      List<int>.generate(4096, (int index) => index % 251),
    );
    final String digest = sha256.convert(payload).toString();
    final File target = File('${root.path}/pak.zip');
    final List<UpdateDownloadProgress> progress = <UpdateDownloadProgress>[];
    final _FakeClient client = _FakeClient(payload, chunk: 512);

    final UpdateDownloadResult result = await UpdateDownloader(
      openClient: () async => client,
    ).download(
      url: Uri.parse('https://example.com/pak.zip'),
      destination: target,
      expectedSha256: digest,
      expectedSize: payload.length,
      onProgress: progress.add,
    );

    expect(result.file.path, target.path);
    expect(target.existsSync(), isTrue);
    expect(target.readAsBytesSync(), payload);
    expect(result.bytes, payload.length);
    expect(result.verified, isTrue);
    expect(File('${target.path}.part').existsSync(), isFalse);
    expect(progress, isNotEmpty);
    expect(progress.last.received, payload.length);
    expect(progress.last.fraction, 1.0);
  });

  test('a checksum mismatch fails and leaves no partial file', () async {
    final File target = File('${root.path}/pak.zip');
    final _FakeClient client = _FakeClient(utf8.encode('not the release'));

    await expectLater(
      UpdateDownloader(openClient: () async => client).download(
        url: Uri.parse('https://example.com/pak.zip'),
        destination: target,
        expectedSha256: 'f' * 64,
      ),
      throwsA(
        isA<UpdateDownloadException>().having(
          (UpdateDownloadException error) => error.message,
          'message',
          contains('校验失败'),
        ),
      ),
    );
    expect(target.existsSync(), isFalse);
    expect(File('${target.path}.part').existsSync(), isFalse);
  });

  test('a short body is rejected against the declared size', () async {
    final File target = File('${root.path}/pak.zip');
    final _FakeClient client = _FakeClient(
      utf8.encode('short'),
      declaredLength: 9999,
    );
    await expectLater(
      UpdateDownloader(openClient: () async => client).download(
        url: Uri.parse('https://example.com/pak.zip'),
        destination: target,
        expectedSize: 9999,
      ),
      throwsA(isA<UpdateDownloadException>()),
    );
    expect(target.existsSync(), isFalse);
  });

  test('an HTTP error is reported, not written', () async {
    final File target = File('${root.path}/pak.zip');
    await expectLater(
      UpdateDownloader(
        openClient: () async => _FakeClient(utf8.encode('nope'), status: 404),
      ).download(
        url: Uri.parse('https://example.com/pak.zip'),
        destination: target,
      ),
      throwsA(
        isA<UpdateDownloadException>().having(
          (UpdateDownloadException error) => error.message,
          'message',
          contains('404'),
        ),
      ),
    );
    expect(target.existsSync(), isFalse);
  });

  test('the sidecar checksum is used when the API has no digest', () async {
    final Uint8List payload = Uint8List.fromList(utf8.encode('mirror payload'));
    final String digest = sha256.convert(payload).toString();
    final File target = File('${root.path}/pak.zip');

    final UpdateDownloadResult result = await UpdateDownloader(
      openClient: () async => _RoutedClient(<String, List<int>>{
        '/pak.zip': payload,
        '/pak.zip.sha256': utf8.encode('$digest  pak.zip'),
      }),
    ).download(
      url: Uri.parse('https://example.com/pak.zip'),
      destination: target,
      checksumUrl: Uri.parse('https://example.com/pak.zip.sha256'),
    );

    expect(result.verified, isTrue);
    expect(target.readAsBytesSync(), payload);
  });

  test('cancelling stops the transfer and removes the partial file', () async {
    final File target = File('${root.path}/pak.zip');
    final _FakeClient client = _FakeClient(
      Uint8List(1024 * 1024),
      chunk: 64 * 1024,
    );
    bool cancelled = false;
    await expectLater(
      UpdateDownloader(openClient: () async => client).download(
        url: Uri.parse('https://example.com/pak.zip'),
        destination: target,
        isCancelled: () {
          final bool was = cancelled;
          cancelled = true;
          return was;
        },
      ),
      throwsA(isA<UpdateDownloadException>()),
    );
    expect(target.existsSync(), isFalse);
    expect(File('${target.path}.part').existsSync(), isFalse);
  });
}
