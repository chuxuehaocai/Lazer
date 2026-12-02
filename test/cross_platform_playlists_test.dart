import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/library_page.dart';
import 'package:lazer_nextgen/ui/playlist_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/music_gateway.dart';

class _Gateway extends TestMusicGateway {
  _Gateway(this.connectionId);
  @override
  final String connectionId;
  @override
  Set<MusicCapability> get capabilities => const {
    MusicCapability.playlists,
    MusicCapability.editPlaylists,
  };
  final lists = <MusicPlaylist>[];
  final additions = <MusicId>[];

  @override
  Future<MusicPlaylist> createPlaylist(
    String name, {
    bool isPublic = false,
  }) async {
    final playlist = MusicPlaylist(
      id: id(MusicEntityKind.playlist, '${lists.length}'),
      name: name,
      isPublic: isPublic,
      writable: true,
    );
    lists.add(playlist);
    return playlist;
  }

  @override
  Future<MusicPage<MusicPlaylist>> playlists({
    int limit = 30,
    int offset = 0,
  }) async => MusicPage(lists, offset: offset, hasMore: false);

  @override
  Future<void> addToPlaylist(MusicId playlist, List<MusicId> songs) async {
    remoteId(playlist, MusicEntityKind.playlist);
    for (final song in songs) {
      remoteId(song, MusicEntityKind.song);
    }
    additions.addAll(songs);
  }
}

Track _track(String id, String name, {String? localPath}) => Track(
  id: id,
  title: name,
  artist: 'Artist',
  album: 'Album',
  duration: const Duration(minutes: 3),
  coverSeed: 1,
  localPath: localPath,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'concurrent adds keep full song identities, order and local files after restart',
    () async {
      final app = AppState();
      final a = _Gateway('left');
      final b = _Gateway('right');
      final first = _track(a.id(MusicEntityKind.song, '42').cacheKey, 'First');
      final second = _track(
        b.id(MusicEntityKind.song, '42').cacheKey,
        'Second',
      );
      final local = _track(
        'local:recording',
        'Recording',
        localPath: '/library/live.flac',
      );
      final playlist = await app.createCrossPlatformPlaylist('  Mix  ');
      expect(app.playlistCreationMode, PlaylistCreationMode.ask);
      expect(playlist.name, 'Mix');
      expect(MusicId.tryParse(playlist.id), isNull);
      final oldLibrary = app.libraryPlaylists;
      await Future.wait([
        app.addTrackToPlaylist(playlist.id, first),
        app.addTrackToPlaylist(playlist.id, second),
        app.addTrackToPlaylist(playlist.id, first),
        app.addTrackToPlaylist(playlist.id, local),
      ]);
      expect(oldLibrary.single.trackCount, 0);
      final ids = [first.id, second.id, local.id];
      expect(app.libraryPlaylists.single.trackIds, ids);
      expect(app.libraryPlaylists.single.trackCount, 3);
      expect(app.libraryPlaylists, same(app.libraryPlaylists));
      await app.setPlaylistCreationMode(PlaylistCreationMode.crossPlatform);
      app.dispose();

      final restored = AppState();
      addTearDown(restored.dispose);
      await restored.bootstrap();
      expect(restored.playlistCreationMode, PlaylistCreationMode.crossPlatform);
      expect(restored.crossPlatformPlaylists.single.id, playlist.id);
      final tracks = await restored.catalog.playlistTracks(playlist.id);
      expect(tracks.map((track) => track.id), ids);
      expect(tracks.last.localPath, local.localPath);
      expect(await restored.catalog.cachedPlaylistTracks(playlist.id), tracks);
      expect(
        await restored.catalog.playlistTrackPages(playlist.id).single,
        tracks,
      );
      expect(await restored.catalog.refreshPlaylist(playlist.id), tracks);
      await restored.setPlaylistCreationMode(PlaylistCreationMode.ask);
      await expectLater(
        restored.addTrackToPlaylist('device-playlist/missing', first),
        throwsStateError,
      );
      await restored.createCrossPlatformPlaylist('Next');
      expect(restored.libraryPlaylists.map((playlist) => playlist.name), [
        'Mix',
        'Next',
      ]);
    },
  );

  test(
    'edits the song owner from another source and keeps device lists after logout',
    () async {
      final a = _Gateway('left');
      final b = _Gateway('right');
      final catalog = Catalog(gateway: a)..connections.add(b);
      final app = AppState(catalog: catalog);
      addTearDown(app.dispose);
      await b.loginWithCookie('fixture');
      final bId = b.id(MusicEntityKind.song, '42');
      final bSong = _track(bId.cacheKey, 'Song B');
      expect(app.playlistGatewayFor(bSong), same(b));
      expect(app.playlistGatewayFor(null), same(a));
      final device = await app.createCrossPlatformPlaylist('Always here');
      await app.addTrackToPlaylist(device.id, bSong);
      expect(await app.playlistCollectionsFor(b), isA<UserCollections>());
      final cloud = (await app.createPlaylistOn(b, 'B only', privacy: true))!;
      expect(b.lists.single.isPublic, isFalse);
      expect((await app.playlistCollectionsFor(b)).created.single.id, cloud.id);
      await app.addTrackToPlaylist(cloud.id, bSong);
      expect(b.additions, [bId]);
      final aSong = _track(a.id(MusicEntityKind.song, '42').cacheKey, 'Song A');
      await expectLater(
        app.addTrackToPlaylist(cloud.id, aSong),
        throwsArgumentError,
      );
      expect(a.lists, isEmpty);
      expect(a.additions, isEmpty);
      expect(b.additions, [bId]);
      expect(catalog.activeGateway, same(a));
      expect(app.libraryPlaylists.map((playlist) => playlist.id), [device.id]);
      await app.signOut(connectionKey: GatewayRegistry.keyOf(b));
      expect(b.user, isNull);
      expect(app.crossPlatformPlaylists.single.trackIds, [bId.cacheKey]);
    },
  );

  testWidgets(
    'a guest can open creation from an empty library and see additions in an open playlist',
    (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      Widget page(Widget child) => MaterialApp(
        showSemanticsDebugger: false,
        theme: buildAppleTheme(),
        home: Scaffold(body: child),
      );
      await tester.pumpWidget(
        page(
          AppLibraryPage(
            state: state,
            onOpenPlaylist: (_) {},
            onOpenLocalMusic: () {},
            onOpenSavedAlbums: () {},
          ),
        ),
      );
      final create = find.byTooltip('创建歌单');
      await tester.ensureVisible(create);
      await tester.tap(create);
      await tester.pumpAndSettle();
      expect(find.text('选择歌单类型'), findsOneWidget);
      expect(find.text('跨平台歌单'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      final playlist = await state.createCrossPlatformPlaylist('Concert');
      await tester.pumpWidget(
        page(AppPlaylistPage(state: state, playlist: playlist)),
      );
      await tester.pumpAndSettle();
      await state.addTrackToPlaylist(
        playlist.id,
        _track('local:live', 'Live recording', localPath: '/music/live.flac'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Live recording'), findsOneWidget);
      expect(
        tester
            .widget<AppPlaylistHeader>(find.byType(AppPlaylistHeader))
            .playlist
            .trackCount,
        1,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
