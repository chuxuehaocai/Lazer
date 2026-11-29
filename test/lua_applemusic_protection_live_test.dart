// Live check that the plugin classifies each track's DRM correctly.
//
// The point of this test is the claim the notes make: Widevine is a property of
// the *track*, not of the account. A modern release advertises Widevine PSSH
// (so a content key could decrypt it), while an older master advertises only
// FairPlay. Getting this wrong in either direction is what sent the earlier
// investigation down the wrong path twice.
//
// Opt-in: LAZER_APPLE_MUSIC_E2E=1
import 'dart:convert';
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

  late LuaPluginRuntime runtime;

  setUpAll(() async {
    if (!enabled || root == null) return;
    final manifest = PluginManifest.decode(
      File('$root/manifest.json').readAsStringSync(),
    );
    final directory = await Directory.systemTemp.createTemp('lua-am-protection-');
    runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 60),
      networkGranted: true,
    );
    await runtime.start();
  });

  tearDownAll(() async {
    if (!enabled || root == null) return;
    runtime.close();
  });

  test('a modern track reports a Widevine PSSH', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    // Patient Zero (2025). Its manifest carried four key slots, all three
    // KEYFORMATs each.
    final answer = await runtime.invoke('protection', {'id': '6814997425'}) as Map;
    // ignore: avoid_print
    print('modern -> $answer');
    expect(answer['error'], isNull, reason: 'protection failed: ${answer['error']}');
    final protection = answer['protection'] as Map;
    expect(protection['widevine'], isTrue);
    expect(answer['playable'], isTrue);
    final pssh = answer['pssh'] as String?;
    expect(pssh, isNotNull);
    // A Widevine PSSH box starts with its 4 byte size then the 'pssh' fourcc.
    // The exact base64 prefix depends on how many key ids the box carries, so
    // the stable statement is "decodes to a pssh box", which the next test
    // checks byte for byte.
    expect(pssh, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('an older master reports FairPlay only, and says why', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    // Hey Jude (1968 master): only `com.apple.streamingkeydelivery`.
    final answer = await runtime.invoke('protection', {'id': '1441133277'}) as Map;
    // ignore: avoid_print
    print('legacy -> $answer');
    expect(answer['error'], isNull);
    final protection = answer['protection'] as Map;
    expect(protection['fairplay'], isTrue);
    // The claim under test: this track has no Widevine, so it is not playable
    // through the CDM path. If Apple ever backfills it, this assertion is the
    // signal that the notes are stale.
    expect(protection['widevine'], isFalse);
    expect(answer['playable'], isFalse);
    expect(answer['pssh'], isNull);
    expect(answer['reason'], contains('FairPlay'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a Widevine PSSH survives the host base64 round trip', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final answer = await runtime.invoke('protection', {'id': '6814997425'}) as Map;
    final pssh = answer['pssh'] as String?;
    if (pssh == null) {
      markTestSkipped('track no longer carries Widevine');
      return;
    }
    // Decoding proves the payload the plugin hands out is valid base64 of a
    // real box, not a truncated string.
    final bytes = base64Decode(pssh);
    expect(bytes.length, greaterThan(32));
    // bytes 4..8 must spell 'pssh'.
    expect(String.fromCharCodes(bytes.sublist(4, 8)), 'pssh');
    // the 16 byte system id must be the Widevine UUID.
    final systemId = bytes
        .sublist(12, 28)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    expect(systemId, 'edef8ba979d64acea3c827dcd51d21ed');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
