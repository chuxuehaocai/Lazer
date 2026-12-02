// i18n:data — user-facing errors are translated when displayed.
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

typedef Json = Map<String, dynamic>;

enum RitsuProtocol { openAI, anthropic }

class RitsuConfig {
  const RitsuConfig({
    this.endpoint = '',
    this.model = '',
    this.protocol = RitsuProtocol.openAI,
    this.window = 16384,
  });
  final String endpoint;
  final String model;
  final RitsuProtocol protocol;
  final int window;
  bool get ready => uri != null && model.trim().isNotEmpty;
  Uri? get uri {
    final value = Uri.tryParse(endpoint.trim());
    if (value == null ||
        !['http', 'https'].contains(value.scheme) ||
        value.host.isEmpty ||
        value.userInfo.isNotEmpty ||
        value.hasFragment) {
      return null;
    }
    final path = value.path.replaceFirst(RegExp(r'/+$'), '');
    final resource = protocol == RitsuProtocol.openAI
        ? '/chat/completions'
        : '/messages';
    if (path.endsWith(resource)) return value.replace(path: path);
    if (path.isEmpty) return value.replace(path: '/v1$resource');
    // A version root or a trailing slash denotes a base URL. All other paths
    // can be literal custom routes, including gateways with query parameters.
    if (value.path.endsWith('/') ||
        RegExp(r'/v\d+(?:beta\d*)?$').hasMatch(path)) {
      return value.replace(path: '$path$resource');
    }
    return value;
  }

  String get credentialId => '${protocol.name}:${uri.toString()}';
  Json toJson() => {
    'endpoint': endpoint,
    'model': model,
    'protocol': protocol.name,
    'window': window,
  };
  factory RitsuConfig.restore(String? raw) {
    if (raw != null) {
      try {
        final j = jsonDecode(raw);
        return RitsuConfig(
          endpoint: j['endpoint'],
          model: j['model'],
          protocol: RitsuProtocol.values.byName(j['protocol']),
          window: (j['window'] as int).clamp(4096, 2000000),
        );
      } catch (_) {}
    }
    return const RitsuConfig();
  }
}

class RitsuFailure implements Exception {
  const RitsuFailure(this.message, [this.detail = '']);
  final String message;
  final String detail;
}

String excerpt(String s, int length) => s.length <= length
    ? s
    : '${String.fromCharCodes(s.runes.take(length - 1))}…';

class RitsuAttachment {
  const RitsuAttachment(this.name, this.mime, this.content);
  final String name, mime, content;
  bool get text => mime == 'text/plain';
  static Future<RitsuAttachment> read(XFile file) async {
    final ext = file.name.split('.').last.toLowerCase();
    final mime = switch (ext) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'pdf' => 'application/pdf',
      'txt' ||
      'md' ||
      'csv' ||
      'tsv' ||
      'json' ||
      'lrc' ||
      'srt' ||
      'vtt' ||
      'log' ||
      'yaml' ||
      'xml' => 'text/plain',
      _ => throw const RitsuFailure('不支持此文件格式。'),
    };
    final limit = mime == 'text/plain' ? 128 * 1024 : 3 * 1024 * 1024;
    if (await file.length() > limit) {
      throw const RitsuFailure('附件过大。文本上限为 128 KB，图片和 PDF 为 3 MB。');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length > limit) {
      throw const RitsuFailure('附件过大。文本上限为 128 KB，图片和 PDF 为 3 MB。');
    }
    try {
      return RitsuAttachment(
        file.name,
        mime,
        mime == 'text/plain' ? utf8.decode(bytes) : base64Encode(bytes),
      );
    } on FormatException {
      throw const RitsuFailure('请使用 UTF-8 编码的文本文件。');
    }
  }
}

class ModelMessage {
  const ModelMessage(this.role, this.text, [this.file]);
  final String role, text;
  final RitsuAttachment? file;
  int get estimatedTokens {
    final attachment = file;
    return 6 +
        estimateTokens(text) +
        (attachment == null
            ? 0
            : attachment.text
            ? estimateTokens(attachment.content)
            : 2048);
  }

  Json encode(bool claude) {
    final f = file;
    if (f == null) return {'role': role, 'content': text};
    if (f.text) {
      return {'role': role, 'content': '$text\n[${f.name}]\n${f.content}'};
    }
    final pdf = f.mime == 'application/pdf';
    final data = 'data:${f.mime};base64,${f.content}';
    return {
      'role': role,
      'content': [
        {'type': 'text', 'text': text},
        if (claude)
          {
            'type': pdf ? 'document' : 'image',
            'source': {
              'type': 'base64',
              'media_type': f.mime,
              'data': f.content,
            },
          }
        else if (pdf)
          {
            'type': 'file',
            'file': {'filename': f.name, 'file_data': data},
          }
        else
          {
            'type': 'image_url',
            'image_url': {'url': data},
          },
      ],
    };
  }
}

int estimateTokens(String value) {
  var ascii = 0, other = 0;
  for (final rune in value.runes) {
    if (rune < 128) {
      ascii++;
    } else {
      other++;
    }
  }
  return (ascii / 3 + other * 1.6).ceil();
}

/// Counts are nullable because compatible endpoints may omit any usage field.
class ModelUsage {
  const ModelUsage(this.input, this.output, this.cached);
  final int? input, output, cached;
  Json toJson() => {'input': input, 'output': output, 'cached': cached};
  factory ModelUsage.restore(Json j) =>
      ModelUsage(j['input'], j['output'], j['cached']);
  factory ModelUsage.parse(Json j, bool claude) {
    if (!claude) {
      return ModelUsage(
        j['prompt_tokens'],
        j['completion_tokens'],
        j['prompt_tokens_details']?['cached_tokens'] ??
            j['prompt_cache_hit_tokens'],
      );
    }
    final input = j['input_tokens'] as int?;
    final cached = j['cache_read_input_tokens'] as int?;
    return ModelUsage(
      input == null
          ? null
          : input +
                (cached ?? 0) +
                (j['cache_creation_input_tokens'] as int? ?? 0),
      j['output_tokens'],
      cached,
    );
  }
}

class RitsuClient {
  RitsuClient(this.config, this.key, this.httpClient);
  final RitsuConfig config;
  final String key;
  final http.Client httpClient;
  static const outputLimit = 1024;
  Future<(String, ModelUsage)> complete(
    String instruction,
    List<ModelMessage> messages, {
    int maxOutput = outputLimit,
  }) async {
    final claude = config.protocol == RitsuProtocol.anthropic;
    final uri = config.uri!;
    final headers = <String, String>{
      'content-type': 'application/json',
      if (claude) 'anthropic-version': '2023-06-01',
      if (claude && kIsWeb) 'anthropic-dangerous-direct-browser-access': 'true',
      if (key.isNotEmpty)
        (claude ? 'x-api-key' : 'Authorization'): claude ? key : 'Bearer $key',
    };
    final body = <String, dynamic>{
      'model': config.model,
      if (claude) 'system': instruction,
      if (claude && messages.length > 1) 'cache_control': {'type': 'ephemeral'},
      (claude ? 'max_tokens' : 'max_completion_tokens'): maxOutput,
      'messages': [
        if (!claude) {'role': 'system', 'content': instruction},
        for (final message in messages) message.encode(claude),
      ],
    };
    Future<http.Response> post() async {
      final request = http.Request('POST', uri)
        ..followRedirects = false
        ..headers.addAll(headers)
        ..bodyBytes = utf8.encode(jsonEncode(body));
      return http.Response.fromStream(await httpClient.send(request));
    }

    var response = await post();
    // Some compatible servers only accept the older completion limit.
    // Retry only an explicit parameter rejection, before inference starts.
    if (!claude &&
        (response.statusCode == 400 || response.statusCode == 422) &&
        response.body.contains('max_completion_tokens') &&
        RegExp(
          r'unsupported|unknown|unrecognized|not permitted|not allowed|extra_forbidden',
          caseSensitive: false,
        ).hasMatch(response.body)) {
      body.remove('max_completion_tokens');
      body['max_tokens'] = maxOutput;
      response = await post();
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw RitsuFailure(
        '模型请求失败，请检查配置、上下文长度及附件支持。',
        'HTTP ${response.statusCode}',
      );
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes)) as Json;
    final String? reply = claude
        ? (data['content'] as List)
              .where((b) => b['type'] == 'text')
              .map((b) => b['text'])
              .join('\n')
        : data['choices']?[0]?['message']?['content'];
    if (reply == null || reply.trim().isEmpty) {
      throw const RitsuFailure('模型没有返回可显示的内容。');
    }
    return (reply.trim(), ModelUsage.parse(data['usage'] ?? {}, claude));
  }
}
