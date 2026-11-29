// Contract check for the out-of-tree Apple Music gateway plugin.
//
// The plugin lives beside this repository (`../lazer_apple_music/plugin/applemusic`)
// and is published separately, so this test skips itself when that checkout is
// not present instead of failing a clean CI job.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

String? _pluginRoot() {
  for (final candidate in <String>[
    r'../lazer_apple_music/plugin/applemusic',
    r'E:/projects/lazer_apple_music/plugin/applemusic',
  ]) {
    final directory = Directory(candidate);
    if (directory.existsSync()) return directory.absolute.path;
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

  test('the gateway loads every module and answers describe', () async {
    if (root == null) {
      markTestSkipped('apple music plugin checkout not present');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 30),
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    final described = await runtime.invoke('describe', {});
    expect(described, isA<Map>());
    final providers = (described as Map)['providers'];
    expect(providers, isA<List>());
    final provider = (providers as List).first as Map;
    expect(provider['id'], 'applemusic');
    final capabilities = provider['capabilities'] as List;
    expect(capabilities, contains('search'));
    expect(capabilities, contains('lyrics'));
    expect(described['media'], isA<List>());
    expect(manifest.version, matches(RegExp(r'^\d+\.\d+\.\d+$')));

    // `describe` alone does not prove the newer modules parse: `require` runs
    // lazily, so a syntax error in `am/cenc.lua` would only surface on first
    // use. Calling an operation that pulls it in forces the load.
    final protection = await runtime.invoke('protection', {'id': ''});
    expect(protection, isNotNull);
  });

  test('an unknown operation is rejected without touching the network', () async {
    if (root == null) {
      markTestSkipped('apple music plugin checkout not present');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 30),
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    final answer = await runtime.invoke('notARealOperation', {});
    expect(answer, isA<Map>());
    expect((answer as Map)['error'], isA<Map>());
  });

  test('a lyrics request for an unknown song degrades without raising', () async {
    if (root == null) {
      markTestSkipped('apple music plugin checkout not present');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 30),
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    // An empty id short-circuits before any HTTP call. The bridge turns an
    // empty Lua table into an empty Map, which the gateway treats as "no
    // lyrics" - so the only requirement is that it is not an error document.
    final answer = await runtime.invoke('lyrics', {'id': ''});
    expect(answer, isNotNull);
    expect(
      answer,
      isNot(
        isA<Map<String, Object?>>().having(
          (m) => m['error'],
          'error',
          isNotNull,
        ),
      ),
    );
  });

  test('a protection request for an empty id is rejected locally', () async {
    if (root == null) {
      markTestSkipped('apple music plugin checkout not present');
      return;
    }
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-applemusic-');
    final runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 30),
    );
    addTearDown(() async {
      runtime.close();
      await directory.delete(recursive: true);
    });
    await runtime.start();

    // No id means no request; the dispatcher must answer an error document
    // rather than attempt a network call with an empty path segment.
    final answer = await runtime.invoke('protection', {'id': ''});
    expect(answer, isA<Map>());
    expect((answer as Map)['error'], isNotNull);
  });
}
