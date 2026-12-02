import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/cache/disk_cache.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/detail_requests.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/tv/large_screen_pages.dart';
import 'package:lazer_nextgen/ui/search_page.dart';
import 'package:lazer_nextgen/watch/watch_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

MusicPage<T> _page<T>(T item) => MusicPage([item], offset: 0, hasMore: false);

class _Gateway extends MusicGateway {
  _Gateway(this.connectionId, {this.searchable = true});

  @override
  final String connectionId;
  bool searchable;
  String account = 'first';
  final queries = <String>[];
  Completer<MusicSearchResult>? pending;

  @override
  MusicProvider get provider =>
      const MusicProvider(id: 'service', name: 'Studio');
  @override
  MusicUser get user =>
      MusicUser(id: id(MusicEntityKind.user, account), name: account);
  @override
  Set<MusicCapability> get capabilities => {
    if (searchable) MusicCapability.search,
  };

  MusicArtist get musician => MusicArtist(
    id: id(MusicEntityKind.artist, 'artist:1'),
    name: '$connectionId artist',
  );
  MusicAlbum get record => MusicAlbum(
    id: id(MusicEntityKind.album, 'album/1'),
    title: '$connectionId album',
    artists: [musician],
  );
  MusicPlaylist get list => MusicPlaylist(
    id: id(MusicEntityKind.playlist, 'list/1'),
    name: '$connectionId playlist',
  );
  MusicSong songNamed(String title) => MusicSong(
    id: id(MusicEntityKind.song, 'same/song'),
    title: title,
    artists: [musician],
    albumId: record.id,
    albumName: record.title,
    duration: const Duration(minutes: 3),
  );
  MusicSearchResult hits(String title) => MusicSearchResult(
    songs: _page(songNamed(title)),
    albums: _page(record),
    artists: _page(musician),
    playlists: _page(list),
  );

  @override
  Future<MusicSearchResult> search(
    String query, {
    int limit = 30,
    int offset = 0,
  }) async {
    queries.add(query);
    return pending?.future ?? hits('$connectionId $account $query');
  }

  @override
  Future<MusicAlbum> album(MusicId key) async {
    remoteId(key, MusicEntityKind.album);
    return record;
  }

  @override
  Future<MusicArtist> artist(MusicId key) async {
    remoteId(key, MusicEntityKind.artist);
    return musician;
  }

  @override
  Future<MusicPage<MusicSong>> albumSongs(
    MusicId key, {
    int limit = 100,
    int offset = 0,
  }) async {
    remoteId(key, MusicEntityKind.album);
    return _page(songNamed('$connectionId album track'));
  }

  @override
  Future<MusicPage<MusicSong>> artistSongs(
    MusicId key, {
    int limit = 100,
    int offset = 0,
  }) async {
    remoteId(key, MusicEntityKind.artist);
    return _page(songNamed('$connectionId artist track'));
  }

  @override
  Future<MusicPage<MusicSong>> playlistSongs(
    MusicId key, {
    int limit = 100,
    int offset = 0,
  }) async {
    remoteId(key, MusicEntityKind.playlist);
    return _page(songNamed('$connectionId playlist track'));
  }

  @override
  Future<MusicStream> stream(
    MusicId key, {
    MusicStreamQuality quality = MusicStreamQuality.original,
  }) async {
    remoteId(key, MusicEntityKind.song);
    return MusicStream(uri: Uri.https('audio.invalid', '/$connectionId'));
  }
}

const _localTrack = Track(
  id: 'disk-track',
  title: 'Needle on disk',
  artist: 'Local artist',
  album: 'Home',
  duration: Duration(minutes: 3),
  coverSeed: 1,
  localPath: '/local/needle.mp3',
);

class _Library extends LocalLibrary {
  @override
  Future<void> load() async {}
  @override
  List<Track> get playableTracks => [_localTrack];
}

class _State extends AppState {
  _State({MusicGateway? initial})
    : super(
        catalog: Catalog(
          gateway: initial,
          cache: DiskCache(
            directory: () async =>
                throw StateError('No disk cache in this test.'),
          ),
        ),
        localLibrary: _Library(),
      );

  final played = <Track>[];
  @override
  void playQueue(List<Track> tracks, {int startIndex = 0}) =>
      played.add(tracks[startIndex]);

  void switchTo(MusicGateway source) {
    catalog.selectConnection(GatewayRegistry.keyOf(source));
    notifyListeners();
  }

  void changed() => notifyListeners();
}

Widget _host(Widget page) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme(),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: child!,
  ),
  home: Scaffold(body: page),
);

Future<void> _submit(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pump();
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(find.byType(SearchSourcePicker));
  await tester.pump();
  final option = find.descendant(
    of: find.byType(MenuItemButton),
    matching: find.text(label),
  );
  await tester.ensureVisible(option);
  await tester.tap(option);
  // MenuItemButton dispatches the selection after its dismissal frame.
  await tester.pump();
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'scoped hits with identical remote IDs open on the originating connection',
    () async {
      final east = _Gateway('east');
      final west = _Gateway('west');
      final state = _State(initial: east);
      addTearDown(state.dispose);
      state.catalog.connections.add(west);
      final first = await state.search('needle');
      final result = await state.searchOn(west, '  needle  ');
      final track = result.tracks.single;
      expect(east.queries, ['needle']);
      expect(west.queries, ['needle']);
      expect(first.tracks.single.id, isNot(track.id));
      expect(track.albumIdentity, result.albums.single.id);
      expect(track.artists.single.key, result.artists.single.key);
      final catalog = state.catalog;
      expect(
        (await catalog.audioSourceFor(track, useCache: false))?.url,
        'https://audio.invalid/west',
      );
      expect(
        (await catalog.albumDetailsFor(
          result.albums.single.id,
        )).tracks.single.title,
        'west album track',
      );
      expect(
        (await catalog.artistDetails(
          result.artists.single,
        )).tracks.single.title,
        'west artist track',
      );
      expect(
        (await catalog.playlistTracks(result.playlists.single.id)).single.title,
        'west playlist track',
      );
      expect(catalog.activeGateway, same(east));
    },
  );

  testWidgets('page-local selections survive a connection replacement', (
    tester,
  ) async {
    final state = _State();
    addTearDown(state.dispose);
    final local = state.catalog.activeGateway;
    final east = _Gateway('east');
    final west = _Gateway('west');
    state.catalog.connections.add(east, select: true);
    state.catalog.connections.add(west);
    final first = CatalogSearchSession(state);
    final second = CatalogSearchSession(state);
    addTearDown(first.dispose);
    addTearDown(second.dispose);

    first.selectSource(GatewayRegistry.keyOf(local));
    first.submit('needle');
    second.submit('another query');
    await tester.pump();
    expect(first.results!.tracks.single, same(_localTrack));
    expect(east.queries, ['another query']);

    final old = west.pending = Completer<MusicSearchResult>();
    first.selectSource(GatewayRegistry.keyOf(west));
    final replacement = _Gateway('west')..account = 'replacement';
    state.catalog.connections.remove(GatewayRegistry.keyOf(west));
    state.catalog.connections.add(replacement);
    // Completion can run before AppState has announced the replacement.
    old.complete(west.hits('old instance'));
    await tester.pump();
    expect(first.results!.tracks.single.title, 'west replacement needle');
    expect(second.results!.tracks.single.title, 'east first another query');
    expect(state.catalog.activeGateway, same(east));
    expect(replacement.queries, ['needle']);
    state.changed();
    await tester.pump();
    expect(replacement.queries, ['needle']);
  });

  testWidgets(
    'searchability, current source, pinned source and outstanding replies stay in sync',
    (tester) async {
      final state = _State();
      addTearDown(state.dispose);
      final local = state.catalog.activeGateway;
      final east = _Gateway('east');
      final west = _Gateway('west');
      final unsupported = _Gateway('disabled-search', searchable: false);
      state.catalog.connections.add(unsupported, select: true);
      await tester.pumpWidget(
        _host(AppSearchPage(state: state, onOpenPlaylist: (_) {})),
      );
      expect(find.byType(SearchSourcePicker), findsNothing);
      await _submit(tester, 'needle');
      expect(find.text(_localTrack.title), findsOneWidget);
      expect(unsupported.queries, isEmpty);

      state.catalog.connections.add(east);
      state.catalog.connections.add(west);
      state.changed();
      await tester.pump();
      final oldLocalDefault = '跟随当前源 · 本地音乐';
      expect(find.text(oldLocalDefault), findsOneWidget);
      final old = east.pending = Completer<MusicSearchResult>();
      state.switchTo(east);
      await tester.pump();
      expect(east.queries, ['needle']);
      await _choose(tester, 'Studio · west');
      expect(find.text('west first needle'), findsOneWidget);
      expect(state.catalog.activeGateway, same(east));
      old.complete(east.hits('late east'));
      await tester.pump();
      expect(find.text('late east'), findsNothing);

      state.switchTo(local);
      await tester.pump();
      expect(west.queries, ['needle']);
      expect(find.text('west first needle'), findsOneWidget);
      final earlierAccount = west.pending = Completer<MusicSearchResult>();
      await _submit(tester, 'new term');
      west.pending = null;
      west.account = 'second';
      state.changed();
      await tester.pump();
      earlierAccount.completeError(StateError('old session'));
      await tester.pump();
      expect(find.text('west second new term'), findsOneWidget);
      expect(find.text('重试'), findsNothing);

      await _submit(tester, 'needle');
      final removed = west.pending = Completer<MusicSearchResult>();
      await _submit(tester, 'needle');
      state.catalog.connections.remove(GatewayRegistry.keyOf(west));
      state.changed();
      await tester.pump();
      removed.complete(west.hits('removed gateway'));
      await tester.pump();
      expect(find.text(_localTrack.title), findsOneWidget);
      expect(find.text(oldLocalDefault), findsOneWidget);
      expect(find.text('removed gateway'), findsNothing);
      expect(find.text('专辑'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'needle',
      );
      east.searchable = false;
      state.changed();
      await tester.pump();
      expect(find.byType(SearchSourcePicker), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'searching another connection opens each result from the phone and desktop page',
    (tester) async {
      final state = _State();
      final local = state.catalog.activeGateway;
      final west = _Gateway('west');
      state.catalog.connections.add(west);
      addTearDown(state.dispose);
      addTearDown(() {
        albumDetailRequest.value = null;
        artistDetailRequest.value = null;
      });
      Playlist? opened;
      await tester.pumpWidget(
        _host(AppSearchPage(state: state, onOpenPlaylist: (p) => opened = p)),
      );
      await _choose(tester, 'Studio');
      await _submit(tester, 'needle');
      await tester.tap(find.text('west first needle'));
      expect(
        state.played.single.id,
        west.id(MusicEntityKind.song, 'same/song').cacheKey,
      );
      await tester.tap(find.text('专辑'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('west album'));
      expect(albumDetailRequest.value?.id, west.record.id.cacheKey);
      await tester.tap(find.text('歌手').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('west artist'));
      expect(artistDetailRequest.value?.key, west.musician.id.cacheKey);
      await tester.tap(find.text('歌单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('west playlist'));
      expect(opened?.id, west.list.id.cacheKey);
      await _choose(tester, '跟随当前源 · 本地音乐');
      expect(find.text(_localTrack.title), findsOneWidget);
      expect(state.catalog.activeGateway, same(local));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'TV repeats the committed query while keeping the draft and local result context',
    (tester) async {
      final state = _State();
      addTearDown(state.dispose);
      final west = _Gateway('west');
      state.catalog.connections.add(west);
      final actions = LargeScreenActions(
        onOpenAlbum: (_) {},
        onOpenArtist: (_) {},
        onOpenChart: (_) {},
        onOpenPlaylist: (_) {},
        onOpenLikes: () {},
        onOpenLocalMusic: () {},
        onOpenSavedAlbums: () {},
        onPlayTracks: (_, _) {},
      );
      await tester.pumpWidget(
        _host(LargeScreenSearchPage(state: state, actions: actions)),
      );
      await _submit(tester, 'needle');
      expect(find.text(_localTrack.title), findsOneWidget);
      expect(find.text('专辑'), findsNothing);
      await tester.enterText(find.byType(TextField), 'draft');
      await _choose(tester, 'Studio');
      expect(west.queries, ['needle']);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'draft',
      );
      expect(find.text('west first needle'), findsOneWidget);
      expect(find.text('专辑'), findsOneWidget);
      await _choose(tester, '本地音乐');
      expect(find.text(_localTrack.title), findsOneWidget);
      expect(find.text('专辑'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'watch search reopens results for a new source and drops a disabled source',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(250, 250));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = _State();
      addTearDown(state.dispose);
      final west = _Gateway('west');
      state.catalog.connections.add(west);
      await tester.pumpWidget(_host(WatchShell(state: state, round: true)));
      await tester.tap(find.text('选择音乐'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索音乐'));
      await tester.pumpAndSettle();
      await _submit(tester, 'needle');
      expect(find.text(_localTrack.title), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();
      final old = west.pending = Completer<MusicSearchResult>();
      await _choose(tester, 'Studio');
      expect(west.queries, ['needle']);
      west.searchable = false;
      state.changed();
      await tester.pump();
      expect(find.text(_localTrack.title), findsOneWidget);
      old.complete(west.hits('late watch hit'));
      await tester.pump();
      expect(find.text('late watch hit'), findsNothing);
      await tester.tap(find.text(_localTrack.title));
      expect(state.played.single, same(_localTrack));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'no searchable source can recover in place when one becomes available',
    (tester) async {
      final gateway = _Gateway('east', searchable: false);
      final state = _State(initial: gateway);
      addTearDown(state.dispose);
      await tester.pumpWidget(
        _host(AppSearchPage(state: state, onOpenPlaylist: (_) {})),
      );
      await _submit(tester, 'needle');
      expect(find.text('暂无可用的搜索源。'), findsOneWidget);
      expect(gateway.queries, isEmpty);
      gateway.searchable = true;
      state.changed();
      await tester.pump();
      expect(find.byType(SearchSourcePicker), findsNothing);
      expect(find.text('east first needle'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
