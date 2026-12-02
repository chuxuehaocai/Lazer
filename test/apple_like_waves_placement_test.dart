import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/catalog_details.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/tv/large_screen_pages.dart';
import 'package:lazer_nextgen/tv/large_screen_widgets.dart';
import 'package:lazer_nextgen/ui/chart_page.dart';
import 'package:lazer_nextgen/ui/home_pages.dart';
import 'package:lazer_nextgen/ui/playlist_page.dart';
import 'package:lazer_nextgen/ui/widgets.dart';
import 'package:lazer_nextgen/watch/watch_shell.dart';
import 'package:lazer_nextgen/widgets/apple_like_waves.dart';
import 'package:lazer_nextgen/widgets/playback_queue_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _first = Track(
  id: 'one',
  title: 'First song',
  artist: 'Artist',
  album: 'Album',
  duration: Duration(minutes: 3),
  coverSeed: 1,
);
const _second = Track(
  id: 'two',
  title: 'Second song',
  artist: 'Artist',
  album: 'Album',
  duration: Duration(minutes: 4),
  coverSeed: 2,
);
const _x = Track(
  id: 'x',
  title: 'Song X',
  artist: 'Artist',
  album: 'Album',
  duration: Duration(minutes: 2),
  coverSeed: 3,
);
const _y = Track(
  id: 'y',
  title: 'Song Y',
  artist: 'Artist',
  album: 'Album',
  duration: Duration(minutes: 2),
  coverSeed: 4,
);
const _tracks = [_first, _second, _first];
const _otherQueue = [_x, _y, _first];
const _playlist = Playlist(
  id: 'waves-playlist',
  name: 'Waves playlist',
  trackIds: [],
  coverSeed: 3,
);
const _album = Album(
  id: 'waves-album',
  title: 'Waves album',
  artist: 'Artist',
  year: '2024',
  coverSeed: 3,
  note: '',
);

class _Catalog extends Catalog {
  @override
  Future<List<Track>?> cachedPlaylistTracks(String playlistId) async => null;

  @override
  Stream<List<Track>> playlistTrackPages(String playlistId) =>
      Stream.value(_tracks);

  @override
  Future<List<Track>> playlistTracks(String playlistId) async => _tracks;

  @override
  Future<MusicChart> prepareChart(
    MusicChart chart, {
    bool force = false,
  }) async => chart;

  @override
  Future<AlbumDetails> albumDetailsFor(
    String key, {
    bool force = false,
  }) async => const AlbumDetails(album: _album, tracks: _tracks);
}

class _Playback extends AppState {
  _Playback()
    : super(
        catalog: _Catalog(),
        localLibrary: LocalLibrary(),
        queueStore: PlaybackQueueStore(
          read: () async => null,
          write: (_) async {},
        ),
      );

  int _index = -1;
  bool _playing = false;
  List<Track> _queue = _tracks;
  int _revision = 0;
  int queueReads = 0;

  @override
  List<Track> get queue {
    queueReads++;
    return _index < 0 ? const [] : _queue;
  }

  @override
  int get queueRevision => _revision;
  @override
  int get queueLength => _index < 0 ? 0 : _queue.length;
  @override
  int get queueIndex => _index;
  @override
  Track? get current => _index < 0 ? null : _queue[_index];
  @override
  bool get playing => _playing;
  @override
  bool get audioReady => current != null;

  @override
  void playQueue(List<Track> tracks, {int startIndex = 0}) {
    _queue = List.unmodifiable(tracks);
    _revision++;
    change(startIndex);
  }

  @override
  void playTrackAt(int index) => change(index);

  void change(int index, {bool playing = true}) {
    _index = index;
    _playing = playing;
    notifyListeners();
  }
}

Widget _host(Widget child) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme(),
  home: Scaffold(body: child),
);

Finder _wavesIn(Finder parent) =>
    find.descendant(of: parent, matching: find.byType(AppleLikeWaves));

void _expectLeading(WidgetTester tester, Finder parent, Track track) {
  final wave = _wavesIn(parent);
  expect(wave, findsOneWidget);
  final title = find.descendant(of: parent, matching: find.text(track.title));
  expect(
    tester.getRect(wave).right,
    lessThanOrEqualTo(tester.getRect(title).left),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('duplicate row builders share the queue comparison', () {
    final state = _Playback()..change(2);
    addTearDown(state.dispose);
    final rows = _tracks.map((track) => track.copyWith()).toList();
    state.queueReads = 0;
    final indicatorAt = CurrentTrackIndicator.forList(state, rows);
    expect(indicatorAt(1), isNull);
    expect(state.queueReads, 0);
    expect(indicatorAt(2), isNotNull);
    expect(indicatorAt(0), isNull);
    expect(indicatorAt(2), isNotNull);
    expect(state.queueReads, 1);
  });

  for (final (width, album) in [(390.0, false), (1100.0, true)]) {
    testWidgets(
      '${album ? 'Album' : 'Playlist'} at $width shows one wave in the current row',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 980);
        addTearDown(tester.view.reset);
        final state = _Playback();
        addTearDown(state.dispose);
        await tester.pumpWidget(
          _host(
            AppPlaylistPage(
              state: state,
              playlist: _playlist,
              album: album ? _album : null,
              embedded: true,
            ),
          ),
        );
        await tester.pump();
        final rows = find.byType(AppTrackRow);
        expect(rows, findsNWidgets(_tracks.length));
        expect(find.byType(AppleLikeWaves), findsNothing);

        state.change(1);
        await tester.pump();
        expect(find.byType(AppleLikeWaves), findsOneWidget);
        expect(_wavesIn(find.byType(AppPlaylistHeader)), findsNothing);
        _expectLeading(tester, rows.at(1), _second);
        final identity = tester.state(_wavesIn(rows.at(1)));
        state.change(1, playing: false);
        await tester.pump();
        expect(tester.state(_wavesIn(rows.at(1))), same(identity));

        state.change(2);
        await tester.pump();
        expect(find.byType(AppleLikeWaves), findsOneWidget);
        _expectLeading(tester, rows.at(2), _first);
        expect(
          find.descendant(of: rows.first, matching: find.text('1')),
          findsOneWidget,
        );

        // The song and slot stay the same while the queue changes underneath.
        state.playQueue(_otherQueue, startIndex: 2);
        await tester.pump();
        _expectLeading(tester, rows.first, _first);
        expect(_wavesIn(rows.at(2)), findsNothing);
        state.playQueue(
          _tracks.map((track) => track.copyWith()).toList(),
          startIndex: 2,
        );
        await tester.pump();
        _expectLeading(tester, rows.at(2), _first);
        expect(_wavesIn(rows.first), findsNothing);

        await tester.longPress(rows.at(2));
        await tester.pump();
        expect(find.byType(AppleLikeWaves), findsNothing);
        expect(
          find.descendant(
            of: rows.at(2),
            matching: find.byIcon(Icons.check_circle_rounded),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final header in [true, false]) {
    testWidgets(
      'queue with showHeader=$header keeps the row wave through pause',
      (tester) async {
        final state = _Playback();
        addTearDown(state.dispose);
        await tester.pumpWidget(
          _host(PlaybackQueueView(state: state, showHeader: header)),
        );
        final waves = find.byType(AppleLikeWaves);
        expect(waves, findsNWidgets(header ? 1 : 0));

        state.change(2);
        await tester.pump();
        Finder row(int i) =>
            find.byKey(ValueKey('queue-row-${_tracks[i].id}-$i'));
        _expectLeading(tester, row(2), _first);
        expect(_wavesIn(row(0)), findsNothing);
        expect(waves, findsNWidgets(header ? 2 : 1));
        final identity = tester.state(_wavesIn(row(2)));
        state.change(2, playing: false);
        await tester.pump();
        expect(tester.state(_wavesIn(row(2))), same(identity));
        state.change(1);
        await tester.pump();
        expect(_wavesIn(row(2)), findsNothing);
        _expectLeading(tester, row(1), _second);
        state.change(-1, playing: false);
        await tester.pump();
        expect(waves, findsNWidgets(header ? 1 : 0));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'recent songs highlight the title while keeping the cover clear',
    (tester) async {
      final state = _Playback()..change(1);
      addTearDown(state.dispose);
      for (final compact in [true, false]) {
        await tester.pumpWidget(
          _host(
            HomeRecentTrackShelf(
              state: state,
              compact: compact,
              tracks: const [_first, _second],
              onPlay: (_, _) {},
            ),
          ),
        );
        final card = find.byKey(const ValueKey('recent-track:two'));
        final cover = find.descendant(
          of: card,
          matching: find.byType(AppCover),
        );
        final title = find.descendant(
          of: card,
          matching: find.text(_second.title),
        );
        expect(cover, findsOneWidget);
        expect(
          tester.getRect(cover).right,
          lessThan(tester.getRect(title).left),
        );
        expect(tester.widget<AppArtistTrackCard>(card).current, isTrue);
        expect(find.byType(AppleLikeWaves), findsNothing);
      }
    },
  );

  for (final tv in [false, true]) {
    testWidgets('${tv ? 'TV' : 'UI'} chart plays each duplicate at its rank', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.reset);
      final state = _Playback();
      addTearDown(state.dispose);
      final chart = MusicChart(
        id: 'board',
        title: 'Board',
        source: 'Chart',
        issueLabel: '',
        entries: [
          const ChartEntry(rank: 3, title: 'Unmatched', artist: 'Artist'),
          for (final (i, track) in _tracks.indexed)
            ChartEntry(
              rank: 12 + i,
              title: track.title,
              artist: track.artist,
              track: track,
            ),
        ],
      );
      await tester.pumpWidget(
        _host(
          tv
              ? LargeScreenChartPage(state: state, chart: chart)
              : AppChartPage(state: state, chart: chart),
        ),
      );
      await tester.pump();
      final rows = find.byType(tv ? LargeScreenTrackRow : ListTile);
      final waves = find.byType(AppleLikeWaves);
      bool isCurrent(int index) {
        final row = rows.at(index);
        if (tv) return tester.widget<LargeScreenTrackRow>(row).current;
        final accent = AppleSemanticColors.of(tester.element(row)).accent;
        return tester.widget<ListTile>(row).titleTextStyle?.color == accent;
      }

      expect(rows, findsNWidgets(4));
      await tester.tap(rows.first);
      await tester.pump();
      expect(state.queue, isEmpty);
      expect(waves, findsNothing);

      for (final (row, slot) in [(1, 0), (3, 2)]) {
        await tester.tap(rows.at(row));
        await tester.pump();
        expect(state.queue, orderedEquals(_tracks));
        expect(state.queueIndex, slot);
        expect(waves, findsNothing);
        expect(isCurrent(row), isTrue);
        expect(isCurrent(row == 1 ? 3 : 1), isFalse);
        final cover = find.descendant(
          of: rows.at(row),
          matching: find.byType(tv ? LargeScreenArtwork : AppCover),
        );
        final rank = find.descendant(
          of: rows.at(row),
          matching: find.text('${12 + slot}'),
        );
        expect(
          tester.getRect(rank).right,
          lessThanOrEqualTo(tester.getRect(cover).left),
        );
      }
      expect(
        _wavesIn(
          find.byType(tv ? LargeScreenCollectionHeader : AppPlaylistHeader),
        ),
        findsNothing,
      );
      state.playQueue(_otherQueue, startIndex: 2);
      await tester.pump();
      expect(isCurrent(1), isTrue);
      expect(isCurrent(3), isFalse);
      expect(waves, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('TV collection keeps the current mark in the number column', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 1000);
    addTearDown(tester.view.reset);
    final state = _Playback()..change(2);
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _host(LargeScreenCollectionPage(state: state, playlist: _playlist)),
    );
    await tester.pump();
    final rows = find.byType(LargeScreenTrackRow);
    expect(rows, findsNWidgets(_tracks.length));
    _expectLeading(tester, rows.at(2), _first);
    expect(find.byType(AppleLikeWaves), findsOneWidget);
    await tester.longPress(rows.at(2));
    await tester.pump();
    expect(find.byType(AppleLikeWaves), findsNothing);
    expect(
      find.descendant(
        of: rows.at(2),
        matching: find.byIcon(Icons.check_circle_rounded),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final page in ['播放队列', '歌词与状态']) {
    testWidgets(
      'watch $page follows live queue insertions and plays the tapped slot',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(240, 260);
        addTearDown(tester.view.reset);
        final state = _Playback()..change(2);
        addTearDown(state.dispose);
        await tester.pumpWidget(_host(WatchShell(state: state, round: false)));
        final waves = find.byType(AppleLikeWaves);
        expect(waves, findsNothing);
        await tester.tap(find.byTooltip(page));
        await tester.pump();
        final duplicate = find.byKey(const ValueKey('watch-track-one'));
        expect(duplicate, findsNWidgets(2));
        _expectLeading(tester, duplicate.last, _first);
        expect(waves, findsOneWidget);

        state.playQueue(const [_first, _x, _second, _first], startIndex: 3);
        await tester.pump();
        final liveQueue = state.queue;
        final inserted = find.byKey(const ValueKey('watch-track-x'));
        expect(inserted, findsOneWidget);
        _expectLeading(tester, duplicate.last, _first);
        state.playTrackAt(1);
        await tester.pump();
        _expectLeading(tester, inserted, _x);
        expect(waves, findsOneWidget);
        await tester.ensureVisible(duplicate.last);
        await tester.tap(duplicate.last);
        await tester.pump();
        expect(state.queue, same(liveQueue));
        expect(state.queueIndex, 3);
        expect(find.byKey(const ValueKey('watch-player')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  test('transport controls stay free of waves', () {
    for (final path in [
      'lib/player/now_playing_page.dart',
      'lib/player/desktop_now_playing.dart',
    ]) {
      expect(
        File(path).readAsStringSync().contains('AppleLikeWaves'),
        isFalse,
        reason: path,
      );
    }
  });
}
