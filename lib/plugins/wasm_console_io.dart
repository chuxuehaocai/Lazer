import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'wasm_console.dart';

Future<WasmConsoleSession> prepareWasmConsole(
  String id,
  WasmConsoleSpec spec,
  String language,
  Uint8List image,
  bool Function() active,
) async {
  validateConsoleImage(image);
  final html = await rootBundle.loadString('assets/wasm_console/index.html');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final random = Random.secure();
  final token = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
  final uri = Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: server.port,
    path: '/$token',
    fragment: spec.fragment(id, language),
  );
  server.listen((request) async {
    final response = request.response;
    if (!active() ||
        request.method != 'GET' ||
        request.headers.value(HttpHeaders.hostHeader) != uri.authority ||
        request.uri.path != uri.path) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    try {
      response.headers
        ..contentType = ContentType.html
        ..set('Cache-Control', 'no-store')
        ..set('Referrer-Policy', 'no-referrer')
        ..set('Cross-Origin-Opener-Policy', 'same-origin')
        ..set('Cross-Origin-Embedder-Policy', 'require-corp')
        ..set('X-Content-Type-Options', 'nosniff');
      const marker =
          '<script id="machine-image" type="application/octet-stream">';
      final split = html.indexOf(marker) + marker.length;
      response.write(html.substring(0, split));
      response.write(base64Encode(image));
      response.write(html.substring(split));
      await response.close();
    } on IOException {
      // The browser closed while receiving the document.
    }
  });
  Future<void> close() async {
    await server.close(force: true);
  }

  if (!active()) {
    await close();
    throw StateError('Console is inactive');
  }
  return WasmConsoleSession(uri, close: close);
}
