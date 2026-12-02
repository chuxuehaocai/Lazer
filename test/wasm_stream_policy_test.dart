import 'package:flutter_test/flutter_test.dart';

import 'package:lazer_nextgen/gateway/lua_music_gateway.dart';
import 'package:lazer_nextgen/gateway/music_gateway.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/plugins/plugin_runtime.dart';

class _StreamRuntime implements PluginRuntime {
  _StreamRuntime(this.url);
  final String url;

  @override
  Future<void> start() async {}

  @override
  Future<Object?> invoke(
    String operation, [
    Map<String, dynamic> args = const {},
    Duration? budget,
  ]) async => <String, Object?>{
    'url': url,
    'suffix': 'wav',
    'contentType': 'audio/wav',
  };

  @override
  void close() {}

  @override
  Future<void> shutdown() async {}

  @override
  Future<void> get settled => Future<void>.value();
}

LuaMusicGateway _gateway(String url, {required bool restrict}) =>
    LuaMusicGateway(
      runtime: _StreamRuntime(url),
      provider: const MusicProvider(id: 'wasmdemo', name: 'Wasm fixture'),
      connectionId: 'wasm.fixture',
      restrictStreamToWebUrls: restrict,
    );

void main() {
  test('a Wasm plugin may stream HTTP(S) and audio data URIs', () async {
    for (final url in <String>[
      'https://cdn.example.com/a.wav',
      'http://127.0.0.1:8080/a.wav',
      'data:audio/wav;base64,UklGRg==',
    ]) {
      final stream = await _gateway(
        url,
        restrict: true,
      ).stream(MusicId.tryParse('wasmdemo:wasm.fixture:song:1')!);
      expect(stream.uri.toString(), url);
    }
  });

  test('a Wasm plugin cannot point the player at host files', () async {
    for (final url in <String>[
      'file:///C:/Windows/win.ini',
      '/etc/passwd',
      'C:\\Users\\public\\secret.mp3',
      'data:text/html;base64,PGgxPg==',
      'https://user:secret@cdn.example.com/a.wav',
    ]) {
      await expectLater(
        _gateway(
          url,
          restrict: true,
        ).stream(MusicId.tryParse('wasmdemo:wasm.fixture:song:1')!),
        throwsA(
          isA<PluginException>().having(
            (error) => error.message,
            'message',
            '插件返回了不允许的音源地址。',
          ),
        ),
        reason: url,
      );
    }
  });

  test('legacy Lua embeds keep their existing file behaviour', () async {
    final stream = await _gateway(
      'file:///C:/Music/local.wav',
      restrict: false,
    ).stream(MusicId.tryParse('wasmdemo:wasm.fixture:song:1')!);
    expect(stream.uri.scheme, 'file');
  });
}
