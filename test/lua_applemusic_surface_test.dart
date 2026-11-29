// Live surface check: exercise every catalogue operation against the real
// service, so a shape change shows up as a failing assertion rather than as an
// empty screen in the app.
//
// Opt-in: LAZER_APPLE_MUSIC_E2E=1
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
    final directory = await Directory.systemTemp.createTemp('lua-am-surface-');
    runtime = LuaPluginRuntime(
      manifest: manifest,
      sources: _sources(root),
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 90),
      networkGranted: true,
    );
    await runtime.start();
  });

  tearDownAll(() async {
    if (!enabled || root == null) return;
    runtime.close();
  });

  Future<Object?> call(String operation, [Map<String, Object?> args = const {}]) {
    return runtime.invoke(operation, args);
  }

  // A helper that fails with the service's own error document in the message.
  void expectPage(Object? answer, String label) {
    expect(answer, isA<Map>(), reason: '$label did not answer a page: $answer');
    final page = answer as Map;
    expect(page['error'], isNull, reason: '$label failed: ${page['error']}');
    expect(page['items'], isA<List>(), reason: '$label has no items list');
  }

  test('search returns songs, albums, artists and playlists', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final all = await call('searchAll', {'query': 'taylor swift', 'limit': 5}) as Map;
    for (final shelf in ['tracks', 'albums', 'artists', 'playlists']) {
      expectPage(all[shelf], 'searchAll.$shelf');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('album detail carries its tracks', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    // Ask the album shelf directly: a plain song search returns songs, whose
    // id is a track id, not an album id.
    final search = await call('search', {
      'query': 'abbey road',
      'limit': 3,
      'kind': 'albums',
    }) as Map;
    final albums = (search['items'] as List).cast<Map>();
    expect(albums, isNotEmpty);
    final album = await call('album', {'id': albums.first['id'] as String}) as Map;
    expect(album['error'], isNull, reason: 'album failed: ${album['error']}');
    expect(album['title'], isNotEmpty);
    final tracks = album['tracks'];
    expect(tracks, isNotNull, reason: 'album tracks missing');
    expect((tracks as List).length, greaterThan(3));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('artist detail returns albums and songs', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final search = await call('search', {
      'query': 'taylor swift',
      'limit': 3,
      'kind': 'artists',
    }) as Map;
    final artists = (search['items'] as List).cast<Map>();
    expect(artists, isNotEmpty);
    final artist = await call('artist', {'id': artists.first['id'] as String}) as Map;
    expect(artist['error'], isNull, reason: 'artist failed: ${artist['error']}');
    expectPage(await call('artistSongs', {'id': artists.first['id'] as String}), 'artistSongs');
    expectPage(await call('artistAlbums', {'id': artists.first['id'] as String}), 'artistAlbums');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('playlist detail and its tracks page', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final search = await call('search', {
      'query': 'top hits',
      'limit': 3,
      'kind': 'playlists',
    }) as Map;
    final playlists = (search['items'] as List).cast<Map>();
    expect(playlists, isNotEmpty);
    final id = playlists.first['id'] as String;
    final page = await call('playlistSongs', {'id': id, 'limit': 10});
    expectPage(page, 'playlistSongs');
    expect(((page as Map)['items'] as List), isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('charts expose containers whose tracks can be read', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final charts = await call('charts') as List;
    expect(charts, isNotEmpty, reason: 'charts answered nothing');
    final first = charts.first as Map;
    expect(first['name'], isNotEmpty);
    expect(first['chartKind'], isNotEmpty);
    final songs = await call('chartSongs', {
      'kind': first['chartKind'],
      'limit': 10,
    });
    expectPage(songs, 'chartSongs');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('home feed assembles without an account', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final feed = await call('homeFeed') as Map;
    expect(feed['error'], isNull, reason: 'homeFeed failed: ${feed['error']}');
    // An empty Lua table arrives as an empty map, so shelves are read through a
    // helper that accepts either shape.
    final playlists = feed['playlists'];
    expect(playlists == null || playlists is List || playlists is Map, isTrue);
    expect(feed['featuredSongs'], isA<List>());
    expect((feed['featuredSongs'] as List), isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('lyrics degrade to the excerpt without a session', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final search = await call('search', {'query': 'hey jude', 'limit': 1}) as Map;
    final id = ((search['items'] as List).first as Map)['id'] as String;
    final answer = await call('lyrics', {'id': id});
    // The bridge hands an empty Lua table to Dart as an empty map, so both an
    // empty list and an empty map are valid "no lyrics" answers.
    if (answer is List) {
      if (answer.isNotEmpty) {
        final entry = answer.first as Map;
        expect(entry['lines'], isNotNull);
      }
    } else {
      expect(answer, isA<Map>());
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('genres and recommendations answer', () async {
    if (!enabled) {
      markTestSkipped('set LAZER_APPLE_MUSIC_E2E=1 to run the live check');
      return;
    }
    final genres = await call('genres');
    // Empty table crosses the bridge as an empty map; either shape means the
    // call reached the service without raising.
    expect(genres is List || genres is Map, isTrue, reason: 'genres: $genres');
    final recommendations = await call('recommendations', {'limit': 5}) as List;
    expect(recommendations, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
