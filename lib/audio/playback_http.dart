import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../utils/system_http.dart';

/// just_audio starts its per-player HTTP header relay when it sets up a source.
/// Its server listener inherits this zone, including for later range requests.
/// Scope the client to that relay, not other requests in the application.
T withPlaybackHttp<T>(T Function() load) {
  if (kIsWeb) return load();
  final parent = Zone.current;
  return HttpOverrides.runZoned(
    load,
    createHttpClient: (context) => parent.run(() => HttpClient(context: context))
      // just_audio 0.9 overwrites the source's UA with client.userAgent when
      // non-null. Leave it unset so each source supplies its own header.
      ..userAgent = null
      ..findProxy = SystemHttpProxy.currentFindProxyRule,
  );
}

/// Probe expiring HTTP links at cold resume, and the replacement returned for
/// a known-bad link. Files and ordinary opens don't need an extra round trip.
Uri? startupProbeUri(String url, {required bool replacement}) {
  if (kIsWeb) return null;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !uri.hasAuthority ||
      (uri.scheme != 'https' && uri.scheme != 'http')) {
    return null;
  }
  if (replacement) return uri;
  if (!uri.hasQuery) return null;
  try {
    final query = uri.queryParameters;
    final expiry = query['expire'] ?? query['expires'];
    return expiry != null && int.tryParse(expiry) != null ? uri : null;
  } on FormatException {
    return null; // Leave opaque, non-UTF-8 query strings untouched.
  }
}

/// Returns a definitive origin rejection, not a transport guess. Some CDNs
/// reject HEAD but serve GET. Request one byte and close at the headers even
/// when a server ignores Range and would otherwise send the whole track.
Future<int?> playbackRejection(Uri uri, Map<String, String> headers) async {
  const deadline = Duration(seconds: 5);
  final client = HttpClient()
    ..connectionTimeout = deadline
    ..findProxy = SystemHttpProxy.currentFindProxyRule;
  try {
    final response = await (() async {
      await SystemHttpProxy.resolve();
      final request = await client.getUrl(uri);
      headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      return request.close();
    })().timeout(deadline);
    return switch (response.statusCode) {
      HttpStatus.unauthorized ||
      HttpStatus.forbidden ||
      HttpStatus.notFound ||
      HttpStatus.gone => response.statusCode,
      _ => null,
    };
  } on IOException {
    return null;
  } on TimeoutException {
    return null;
  } finally {
    client.close(force: true);
  }
}
