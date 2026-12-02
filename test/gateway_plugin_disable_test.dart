import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/state/app_state.dart';

import 'support/music_gateway.dart';

/// A gateway a plugin contributes, with an account, a feed and a stream.
class _PluginGateway extends TestMusicGateway {
  bool signedIn = true;
  int homeReads = 0;
  int streamReads = 0;

  _PluginGateway([this.connectionId = 'plugin']);

  @override
  final String connectionId;

  @override
  MusicUser? get user => signedIn
      ? MusicUser(id: id(MusicEntityKind.user, '7'), name: 'Listener')
      : null;

  @override
  void clearSession() => signedIn = false;

  @override
  Set<MusicCapability> get capabilities => const {
    MusicCapability.homeFeed,
    MusicCapability.favorites,
    MusicCapability.playlists,
  };

  MusicSong _song(String value) => MusicSong(
    id: id(MusicEntityKind.song, value),
    title: value,
    artists: const [],
    duration: const Duration(minutes: 3),
  );

  MusicPlaylist _playlist(String value) => MusicPlaylist(
    id: id(MusicEntityKind.playlist, value),
    name: value,
    writable: true,
  );

  @override
  Future<MusicHome> homeFeed() async {
    homeReads++;
    return MusicHome(
      quick: [_song('plugin-quick-$homeReads')],
      recommended: [_playlist('plugin-recommended')],
    );
  }

  @override
  Future<MusicPage<MusicSong>> favorites({
    int limit = 100,
    int offset = 0,
  }) async => MusicPage([_song('plugin-liked')], offset: offset, hasMore: false);

  @override
  Future<MusicPage<MusicPlaylist>> playlists({
    int limit = 50,
    int offset = 0,
  }) async => MusicPage(
    [_playlist('plugin-created')],
    offset: offset,
    hasMore: false,
  );

  @override
  Future<MusicStream> stream(
    MusicId song, {
    MusicStreamQuality quality = MusicStreamQuality.original,
  }) async {
    streamReads++;
    return MusicStream(uri: Uri.https('cdn.test', '/$connectionId/${song.value}.mp3'));
  }
}

/// Only the provider list and the two lifecycle hooks matter to the state.
class _PluginManager extends PluginManager {
  final List<MusicGateway> provided = <MusicGateway>[];

  @override
  List<MusicGateway> get gateways => List<MusicGateway>.unmodifiable(provided);

  /// What `setEnabled(id, false)` does to the manager: detach the gateway, then
  /// let the app synchronize with the connections that are left.
  Future<void> disable() async {
    await beforeChange?.call('fixture-plugin');
    provided.clear();
    await afterChange?.call();
  }

  /// What `setEnabled(id, true)` does after the VM started again.
  Future<void> enable(MusicGateway gateway) async {
    provided.add(gateway);
    await afterChange?.call();
  }
}

/// The catalogue every test uses: real home/collections, but a stream address
/// that cannot reach the disk cache or the network.
class _Catalog extends Catalog {
  @override
  Future<AudioSource?> audioSourceFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool useCache = true,
    bool Function()? isCancelled,
  }) => super.audioSourceFor(
    track,
    quality: quality,
    useCache: false,
    isCancelled: isCancelled,
  );
}

class _Library extends LocalLibrary {
  @override
  Future<String?> playbackUrl(Track track, {AudioQuality? quality}) async =>
      track.localPath == null ? null : 'file:///${track.localPath}';
}

class _Engine implements AudioEngine {
  int stops = 0;
  bool running = false;
  final loads = <String>[];

  @override
  bool get active => running;
  @override
  Duration position = Duration.zero;
  @override
  Duration? get duration => const Duration(minutes: 3);
  @override
  Stream<void> get completed => const Stream.empty();

  @override
  Future<void> setUrl(String url) async {
    loads.add(url);
    running = true;
  }

  @override
  Future<void> play() async => running = true;
  @override
  Future<void> pause() async {}
  @override
  Future<void> seek(Duration value) async => position = value;
  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> stop() async {
    stops++;
    running = false;
  }

  @override
  void dispose() {}
}

Track _track(String id, {bool local = false}) => Track(
  id: id,
  title: id,
  artist: '',
  album: '',
  coverSeed: 0,
  duration: const Duration(minutes: 3),
  localPath: local ? '$id.mp3' : null,
);

final String _localKey = GatewayRegistry.keyOf(LocalMusicGateway());

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('disabling a playing gateway plugin retires everything it owned', (
    tester,
  ) async {
    final gateway = _PluginGateway();
    final manager = _PluginManager();
    final engine = _Engine();
    final library = _Library();
    final catalog = _Catalog();
    final state = AppState(
      catalog: catalog,
      audioEngine: engine,
      localLibrary: library,
      pluginManager: manager,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
    });
    final pluginKey = GatewayRegistry.keyOf(gateway);

    manager.provided.add(gateway);
    await tester.runAsync(() => manager.afterChange!.call());
    await tester.pump();
    expect(state.activeConnectionKey, pluginKey);
    expect(state.musicConnections, hasLength(2));

    await tester.runAsync(() async {
      await state.refreshHome();
      await state.refreshCollections();
    });
    await tester.pump();
    expect(state.home?.quick.single.title, startsWith('plugin-quick-'));
    expect(state.musicAccounts.keys, contains(pluginKey));
    expect(state.collections.liked, isNotNull);

    final track = _track(gateway.id(MusicEntityKind.song, 'a').cacheKey);
    state.playQueue([track]);
    await tester.pump();

    expect(engine.loads.last, contains('cdn.test'));
    expect(state.playing, isTrue);

    await tester.runAsync(() => manager.disable());
    await tester.pump();

    expect(
      state.musicConnections.map(GatewayRegistry.keyOf),
      <String>[_localKey],
      reason: 'a connection the manager no longer provides must be dropped',
    );
    expect(state.activeConnectionKey, _localKey);
    expect(state.isLocalPlayback, isTrue);
    expect(state.musicAccounts, isEmpty);
    expect(state.queue, isEmpty);
    expect(state.current, isNull);
    expect(state.playing, isFalse);
    expect(state.home, isNull);
    expect(state.collections.liked, isNull);
    expect(
      (await SharedPreferences.getInstance()).getString(
        'lazer_music_connection',
      ),
      _localKey,
      reason: 'the persisted selection must not name a removed source',
    );
    expect(
      (await SharedPreferences.getInstance()).getString(
        'lazer_last_music_account',
      ),
      isNull,
    );
  });

  testWidgets('a gateway retired behind the selection cannot leak its queue', (
    tester,
  ) async {
    final gateway = _PluginGateway();
    final manager = _PluginManager();
    final engine = _Engine();
    final library = _Library();
    final state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      localLibrary: library,
      pluginManager: manager,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
    });

    manager.provided.add(gateway);
    await tester.runAsync(() => manager.afterChange!.call());
    await tester.pump();
    // Listening on local music while the plugin connection stays available.
    await tester.runAsync(() => state.selectMusicConnection(_localKey));
    await tester.pump();
    expect(state.activeConnectionKey, _localKey);

    final pluginTrack = _track(
      gateway.id(MusicEntityKind.song, 'a').cacheKey,
    );
    final localTrack = _track('local-a', local: true);
    state.playQueue([localTrack, pluginTrack]);
    await tester.pump();
    expect(state.queue, hasLength(2));

    await tester.runAsync(() => manager.disable());
    await tester.pump();

    expect(state.activeConnectionKey, _localKey);
    expect(state.queue, <Track>[localTrack]);
    expect(state.current, same(localTrack));
    expect(state.playing, isTrue);
    expect(engine.loads.last, contains('local-a'));
    // The playback ticker outlives the assertions; this test ends silently.
    state.pause();
    await tester.pump();
  });

  testWidgets('same raw song IDs keep their own connections across play, skip and disable', (tester) async {
    final first = _PluginGateway('first');
    final second = _PluginGateway('second');
    final manager = _PluginManager()..provided.addAll([first, second]);
    final engine = _Engine();
    final library = _Library();
    final state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      localLibrary: library,
      pluginManager: manager,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
    });
    await tester.runAsync(() => manager.afterChange!.call());
    final a = _track(first.id(MusicEntityKind.song, '42').cacheKey);
    final b = _track(second.id(MusicEntityKind.song, '42').cacheKey);
    await tester.runAsync(() => state.selectMusicConnection(_localKey));
    state.playQueue([a, b]);
    await tester.pump();
    state.next();
    await tester.pump();
    expect(engine.loads, ['https://cdn.test/first/42.mp3', 'https://cdn.test/second/42.mp3']);
    expect(state.recentTracks.map((t) => t.id), [b.id, a.id]);
    await tester.runAsync(() => state.selectMusicConnection(GatewayRegistry.keyOf(first)));
    expect(state.recentTracks.map((t) => t.id), [b.id, a.id]);
    state.playQueue(state.recentTracks);
    await tester.pump();
    expect(engine.loads.last, 'https://cdn.test/second/42.mp3');
    manager.provided.remove(second);
    await tester.runAsync(() => manager.afterChange!.call());
    await tester.pump();
    expect(state.queue.map((t) => t.id), [a.id]);
    expect(state.recentTracks.map((t) => t.id), [a.id]);
    final opens = engine.loads.length;
    state.playQueue([b]);
    await tester.pump();
    expect(engine.loads, hasLength(opens));
    expect(state.playbackFailure?.trackId, b.id);
  });

  testWidgets('a re-enabled plugin is adopted again as a live source', (
    tester,
  ) async {
    final gateway = _PluginGateway();
    final manager = _PluginManager();
    final library = _Library();
    final state = AppState(
      catalog: _Catalog(),
      audioEngine: _Engine(),
      localLibrary: library,
      pluginManager: manager,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
    });

    manager.provided.add(gateway);
    await tester.runAsync(() => manager.afterChange!.call());
    await tester.pump();
    await tester.runAsync(() => manager.disable());
    await tester.pump();
    expect(state.musicConnections, hasLength(1));

    // The plugin is enabled again and contributes a fresh gateway object.
    final reopened = _PluginGateway();
    await tester.runAsync(() => manager.enable(reopened));
    await tester.pump();

    expect(state.musicConnections, hasLength(2));
    expect(
      state.musicConnections.map(GatewayRegistry.keyOf),
      contains(GatewayRegistry.keyOf(reopened)),
    );
    await tester.runAsync(
      () => state.selectMusicConnection(GatewayRegistry.keyOf(reopened)),
    );
    await tester.pump();
    expect(state.activeConnectionKey, GatewayRegistry.keyOf(reopened));
    expect(state.musicAccounts.keys, contains(GatewayRegistry.keyOf(reopened)));
  });
}
