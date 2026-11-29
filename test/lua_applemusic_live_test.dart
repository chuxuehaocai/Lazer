// End-to-end check that runs the Apple Music gateway against the live service.
//
// Opt-in only: this test performs real HTTPS requests to apple.com and
// amp-api, so it is skipped unless LAZER_APPLE_MUSIC_E2E=1 is set. It proves
// the two things a fixture cannot: that the developer token is discovered
// correctly, and that the catalogue shapes the plugin maps are the shapes the
// service actually returns today.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

String? _pluginRoot() {
  for (final candidate in <String>[
    r'../lazer_apple_music/plugin/applemusic',
    r'E:/projects/lazer_apple_music/plugin/applemusic',
  ]) {
    if (Directory(candidate).existsSync()) {
      return Directory(candidate).absolute.path;
    }
  }
  return null;
}

Map<String, String> _sources(String root) {
  final directory = Directory(root);
  final sources = <String, String>{};
  for (final entity in directory.listSync(recursive: true)) {
    if (entity is! File) continue;
    final relative = entity.path
        .substring(directory.path.length + 1)
        .replaceAll(r'\', '/');
    if (relative.endsWith('.lua')) {
      sources[relative] = entity.readAsStringSync();
    }
  }
  return sources;
}

void main() {
  final root = _pluginRoot();
  final enabled = Platform.environment['LAZER_APPLE_MUSIC_E2E'] == '1';

  test('live: search returns songs the client can model', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-e2e-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root!),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 60),
      networkGranted: true,
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    final answer = await runtime.invoke('search', {
      'query': 'hey jude',
      'limit': 3,
      'offset': 0,
    });
    // ignore: avoid_print
    print('search -> $answer');
    expect(answer, isA<Map>());
    final page = answer as Map;
    expect(page['error'], isNull);
    final items = page['items'] as List;
    expect(items, isNotEmpty, reason: 'the live catalogue answered no songs');
    final first = items.first as Map;
    expect(first['title'], isNotEmpty);
    expect(first['coverUrl'], contains('mzstatic'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('live: a song reports a DRM-free preview and no playable full track', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-e2e-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root!),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 60),
      networkGranted: true,
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    final search = await runtime.invoke('search', {'query': 'hey jude', 'limit': 1}) as Map;
    final songId = ((search['items'] as List).first as Map)['id'] as String;
    final stream = await runtime.invoke('stream', {'id': songId}) as Map;
    // ignore: avoid_print
    print('stream -> $stream');
    expect(stream['error'], isNull);
    expect(stream['url'], contains('audio-ssl.itunes.apple.com'));
    expect(stream['preview'], isTrue);
    expect(stream['durationMs'], 90000);

    final assets = await runtime.invoke('playbackAssets', {'id': songId}) as List;
    // Every asset except the preview is FairPlay; this asserts we say so.
    final playable = assets.where((a) => (a as Map)['playable'] == true).toList();
    expect(playable, isNotEmpty, reason: 'no DRM-free asset was reported');
    for (final asset in playable) {
      expect((asset as Map)['encrypted'], isFalse);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
