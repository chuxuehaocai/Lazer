import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/settings_page.dart';
import 'package:lazer_nextgen/widgets/playlist_picker_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/music_gateway.dart';

const _local = Track(
  id: 'local-file',
  title: 'Local song',
  artist: 'Artist',
  album: '',
  duration: Duration(minutes: 1),
  coverSeed: 1,
  localPath: '/music/local.flac',
);
const _remote = Track(
  id: 'fixture:test:song:remote',
  title: 'Remote song',
  artist: 'Artist',
  album: '',
  duration: Duration(minutes: 2),
  coverSeed: 2,
);

class _Gateway extends TestMusicGateway {
  _Gateway({this.editable = true});
  final bool editable;

  @override
  Set<MusicCapability> get capabilities => {
    MusicCapability.favorites,
    if (editable) MusicCapability.editPlaylists,
  };
}

Playlist _playlist(String id, String name) => Playlist(
  id: 'fixture:test:playlist:$id',
  name: name,
  trackIds: const [],
  coverSeed: 1,
);

class _PickerState extends AppState {
  final loads = <MusicGateway>[];
  final cloudCreates = <(MusicGateway, String, bool)>[];
  final cloudAdds = <(String, String)>[];
  Completer<UserCollections>? loading;
  bool failNextAdd = false;

  @override
  Future<UserCollections> playlistCollectionsFor(MusicGateway gateway) {
    loads.add(gateway);
    return loading?.future ??
        Future.value(
          UserCollections(
            liked: _playlist('favorites', 'Favorites'),
            created: [_playlist('existing', 'Provider mix')],
            subscribed: [_playlist('subscription', 'Subscription')],
          ),
        );
  }

  @override
  Future<Playlist?> createPlaylistOn(
    MusicGateway gateway,
    String name, {
    bool privacy = false,
  }) async {
    cloudCreates.add((gateway, name, privacy));
    return _playlist('created', name);
  }

  @override
  Future<void> addSongToCloudPlaylist(String playlistId, String trackId) async {
    cloudAdds.add((playlistId, trackId));
  }

  @override
  Future<void> addTrackToPlaylist(String playlistId, Track track) async {
    if (failNextAdd) {
      failNextAdd = false;
      throw StateError('temporary write failure');
    }
    await super.addTrackToPlaylist(playlistId, track);
  }
}

_PickerState _state(WidgetTester tester) {
  final state = _PickerState();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
    state.localLibrary.dispose();
  });
  return state;
}

Future<_Gateway> _account(
  _PickerState state, {
  bool active = false,
  bool editable = true,
}) async {
  final gateway = _Gateway(editable: editable);
  await gateway.loginWithCookie('fixture');
  state.catalog.connections.add(gateway, select: active);
  return gateway;
}

Future<void> _mount(WidgetTester tester, Widget body) => tester.pumpWidget(
  MaterialApp(
    showSemanticsDebugger: false,
    theme: buildAppleTheme(),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: child!,
    ),
    home: Scaffold(body: body),
  ),
);

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _open(
  WidgetTester tester,
  AppState state, {
  Track? track,
  bool loading = false,
}) async {
  await _mount(
    tester,
    Builder(
      builder: (context) => TextButton(
        onPressed: () => track == null
            ? showCreatePlaylistDialog(context, state)
            : showAddToPlaylistDialog(context, state, track: track),
        child: const Text('Open'),
      ),
    ),
  );
  if (loading) {
    await tester.tap(find.text('Open'));
    await tester.pump();
  } else {
    await _tap(tester, 'Open');
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'standalone creation remembers only a confirmed successful choice',
    (tester) async {
      final state = _state(tester);
      await _account(state, active: true);
      await _open(tester, state);
      expect(find.text('同步到平台账号，只能添加该平台的歌曲。'), findsOneWidget);
      expect(find.text('保存在本机，可添加不同平台的歌曲和本地音乐。'), findsOneWidget);
      await _tap(tester, '跨平台歌单');
      await _tap(tester, '记住我的选择');
      await _tap(tester, '下一步');
      expect(find.text('创建跨平台歌单'), findsOneWidget);
      expect(find.text('仅自己可见'), findsNothing);
      await _tap(tester, '创建');
      expect(find.text('请输入歌单名称'), findsOneWidget);
      await _tap(tester, '取消');
      expect(state.playlistCreationMode, PlaylistCreationMode.ask);
      expect(state.crossPlatformPlaylists, isEmpty);

      await _tap(tester, 'Open');
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      await _tap(tester, '跨平台歌单');
      await _tap(tester, '记住我的选择');
      await _tap(tester, '下一步');
      await tester.enterText(find.byType(TextField), '  My mix  ');
      await _tap(tester, '创建');
      expect(state.crossPlatformPlaylists.single.name, 'My mix');
      expect(state.playlistCreationMode, PlaylistCreationMode.crossPlatform);
      await _tap(tester, 'Open');
      expect(find.text('创建跨平台歌单'), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
    },
  );

  testWidgets(
    'guest local creation offers a one-off fallback and retries only the add',
    (tester) async {
      final state = _state(tester)..failNextAdd = true;
      await state.setPlaylistCreationMode(PlaylistCreationMode.singlePlatform);
      await _open(tester, state, track: _local);
      await _tap(tester, '新建歌单');
      final single = find.widgetWithText(
        RadioListTile<PlaylistCreationMode>,
        '单平台歌单',
      );
      expect(
        tester.widget<RadioListTile<PlaylistCreationMode>>(single).enabled,
        isFalse,
      );
      await _tap(tester, '下一步');
      expect(find.text('创建跨平台歌单'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Device mix');
      await _tap(tester, '创建');
      expect(find.text('添加失败，请稍后重试。'), findsOneWidget);
      final id = state.crossPlatformPlaylists.single.id;
      await _tap(tester, '重试');
      expect(state.crossPlatformPlaylists.single.id, id);
      expect(
        (await state.catalog.playlistTracks(id)).single.localPath,
        _local.localPath,
      );
      expect(state.playlistCreationMode, PlaylistCreationMode.singlePlatform);

      await _open(tester, state, track: _remote);
      await _tap(tester, 'Device mix');
      expect(state.crossPlatformPlaylists.single.trackIds, [
        _local.id,
        _remote.id,
      ]);
      expect(state.loads, isEmpty);
    },
  );

  testWidgets(
    'cloud creation and privacy use the track owner while browsing local music',
    (tester) async {
      final state = _state(tester);
      final owner = await _account(state);
      await state.setPlaylistCreationMode(PlaylistCreationMode.singlePlatform);
      await _open(tester, state, track: _remote);
      expect(state.loads, [owner]);
      expect(find.text('Provider mix'), findsOneWidget);
      expect(find.text('Subscription'), findsNothing);
      await _tap(tester, '新建歌单');
      expect(find.text('创建单平台歌单'), findsOneWidget);
      await _tap(tester, '仅自己可见');
      await tester.enterText(find.byType(TextField), 'Private mix');
      await _tap(tester, '创建');
      expect(state.cloudCreates, [(owner, 'Private mix', true)]);
      expect(state.cloudAdds, [('fixture:test:playlist:created', _remote.id)]);
    },
  );

  testWidgets(
    'favorites-only source exposes its favorites and existing device playlists',
    (tester) async {
      final state = _state(tester);
      final owner = await _account(state, editable: false);
      await state.createCrossPlatformPlaylist('Offline mix');
      await _open(tester, state, track: _remote);
      expect(state.loads, [owner]);
      expect(find.text('Offline mix'), findsOneWidget);
      expect(find.text('Provider mix'), findsNothing);
      expect(find.text('Subscription'), findsNothing);
      await _tap(tester, 'Favorites');
      expect(state.cloudAdds, [
        ('fixture:test:playlist:favorites', _remote.id),
      ]);
    },
  );

  testWidgets('cloud loading and failure leave device playlists usable', (
    tester,
  ) async {
    final state = _state(tester)..loading = Completer<UserCollections>();
    await _account(state);
    await state.createCrossPlatformPlaylist('Offline mix');
    await _open(tester, state, track: _remote, loading: true);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Offline mix'), findsOneWidget);
    state.loading!.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('歌单加载失败，请重试'), findsOneWidget);
    await _tap(tester, 'Offline mix');
    expect(state.crossPlatformPlaylists.single.trackIds, [_remote.id]);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'settings searches the playlist control and saves all three modes',
    (tester) async {
      final state = _state(tester);
      await _mount(tester, AppSettingsPage(state: state, categorized: true));
      await tester.enterText(
        find.byKey(const ValueKey('settings-search-field')),
        '默认歌单类型',
      );
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('playlist-creation-mode-setting'));
      var current = '每次询问';
      for (final (label, mode) in [
        ('单平台歌单', PlaylistCreationMode.singlePlatform),
        ('跨平台歌单', PlaylistCreationMode.crossPlatform),
        ('每次询问', PlaylistCreationMode.ask),
      ]) {
        await tester.tap(
          find.descendant(of: row, matching: find.text(current)),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(MenuItemButton, label));
        await tester.pumpAndSettle();
        expect(state.playlistCreationMode, mode);
        expect(
          find.descendant(of: row, matching: find.text(label)),
          findsOneWidget,
        );
        current = label;
      }
    },
  );
}
