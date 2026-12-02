import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'plugin_manifest.dart';

/// A native connection to a user-approved origin. Grants and the HTTP client
/// belong to a single plugin instance, including teardown during a prompt.
class PluginEndpoint {
  PluginEndpoint(this.requestPermission);
  final Future<bool> Function(String) requestPermission;
  final _origins = <String>{};
  final _decisions = <String, Future<bool>>{};
  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  bool _closed = false;
  Future<bool>? _artworkGrant;

  Future<Map<String, dynamic>> send(Map<String, dynamic> spec) async {
    final uri = Uri.tryParse(spec['url'] as String? ?? '');
    if (_closed ||
        uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw const PluginException('服务器地址需使用 HTTP 或 HTTPS。');
    }
    final method = spec['method'] ?? 'GET';
    if (method != 'GET' && method != 'POST') {
      throw const PluginException('Invalid method');
    }
    final raw = spec['body'] as String?;
    final binary = spec['encoding'] == 'base64';
    if (raw != null && raw.length > 262144) {
      throw const PluginException('Request too large');
    }
    final bytes = raw == null
        ? null
        : binary
        ? base64Decode(raw)
        : utf8.encode(raw);
    if (!_origins.contains(uri.origin)) {
      if (_decisions.length >= 8 && !_decisions.containsKey(uri.origin)) {
        throw const PluginException('Too many server origins');
      }
      final decision = _decisions.putIfAbsent(
        uri.origin,
        () => requestPermission('endpoint:${uri.origin}'),
      );
      if (!await decision || _closed) {
        throw const PluginException('服务器访问未获授权。');
      }
      _origins.add(uri.origin);
    }
    return _exchange(uri, method as String, spec['headers'], bytes, binary);
  }

  Future<Uint8List?> thumbnail(PluginManifest manifest, Uri uri) async {
    if (_closed || !manifest.permits(uri)) return null;
    if (!await (_artworkGrant ??= requestPermission('network')) || _closed) {
      return null;
    }
    final response = await _exchange(uri, 'GET', null, null, true);
    return response['status'] == 200
        ? base64Decode(response['body'] as String)
        : null;
  }

  Future<Map<String, dynamic>> _exchange(
    Uri uri,
    String method,
    Object? headers,
    List<int>? bytes,
    bool binary,
  ) async {
    HttpClientRequest? pending;
    var expired = false;
    Future<Map<String, dynamic>> exchange() async {
      final request = pending = await _client.openUrl(method, uri);
      if (expired || _closed) {
        request.abort();
        throw const PluginException('Request cancelled');
      }
      request.followRedirects = false;
      if (headers is Map) {
        for (final entry in headers.entries) {
          final name = entry.key.toString().toLowerCase();
          if (const {
            'host',
            'content-length',
            'transfer-encoding',
            'connection',
            'upgrade',
            'proxy-authorization',
          }.contains(name)) {
            continue;
          }
          request.headers.set(name, entry.value as String);
        }
      }
      if (bytes != null) request.add(bytes);
      final response = await request.close();
      final out = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (out.length + chunk.length > 256 * 1024) {
          throw const PluginException('Response too large');
        }
        out.add(chunk);
      }
      return {
        'status': response.statusCode,
        'headers': {
          for (final name in ['set-cookie', 'content-type'])
            if (response.headers[name] != null)
              name: response.headers[name]!.join('\n'),
        },
        'body': binary
            ? base64Encode(out.takeBytes())
            : utf8.decode(out.takeBytes()),
      };
    }

    return exchange().timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        expired = true;
        pending?.abort();
        throw const PluginException('服务器请求超时。');
      },
    );
  }

  void close() {
    _closed = true;
    _origins.clear();
    _decisions.clear();
    _client.close(force: true);
  }
}
