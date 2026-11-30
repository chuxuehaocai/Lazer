import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/playlist_page.dart';
import 'package:lazer_nextgen/widgets/playback_queue_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

const ValueKey<String> _wavesKey = ValueKey<String>('apple-like-waves');

const Playlist _playlist = Playlist(
  id: 'waves-playlist',
  name: 'Waves playlist',
  trackIds: <String>[],
  coverSeed: 3,
  trackCount: 4,
);

class _Catalog extends Catalog {
  @override
  Future<List<Track>?> cachedPlaylistTracks(String playlistId) async => null;

  @override
  Stream<List<Track>> playlistTrackPages(String playlistId) =>
      const Stream<List<Track>>.empty();
}

AppState _state() => AppState(
  catalog: _Catalog(),
  localLibrary: LocalLibrary(),
  audioEngine: null,
  queueStore: PlaybackQueueStore(read: () async => null, write: (_) async {}),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('the playlist header carries the visualizer', (tester) async {
    final AppState state = _state();
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        theme: buildAppleTheme(),
        home: AppPlaylistPage(
          state: state,
          playlist: _playlist,
          embedded: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(_wavesKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the queue header carries the visualizer', (tester) async {
    final AppState state = _state();
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        theme: buildAppleTheme(),
        home: Scaffold(body: PlaybackQueueView(state: state)),
      ),
    );
    await tester.pump();

    expect(find.byKey(_wavesKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a host panel that draws its own title drops the visualizer too',
    (tester) async {
      final AppState state = _state();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          theme: buildAppleTheme(),
          home: Scaffold(
            body: PlaybackQueueView(state: state, showHeader: false),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(_wavesKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  test('the transport rows no longer paint a visualizer', () {
    // The wave used to sit against the play/pause row in both now-playing
    // surfaces; it was moved to the collection and queue headers, and this
    // guards against it being re-added beside the controls.
    for (final String path in <String>[
      'lib/player/now_playing_page.dart',
      'lib/player/desktop_now_playing.dart',
    ]) {
      final String source = File(path).readAsStringSync();
      expect(source.contains('AppleLikeWaves'), isFalse, reason: path);
    }
  });
}
