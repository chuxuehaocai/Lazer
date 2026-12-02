import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/system_media_handler.dart';
import 'package:lazer_nextgen/l10n/app_language.dart';
import 'package:lazer_nextgen/l10n/app_localizations.dart';
import 'package:lazer_nextgen/main.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/state/ui_preferences.dart';
import 'package:lazer_nextgen/theme/font_preferences.dart';
import 'package:lazer_nextgen/theme/lazer_theme.dart';
import 'package:lazer_nextgen/ui/custom_image_backdrop.dart';
import 'package:lazer_nextgen/ui/oobe_page.dart';

const _snapshotKey = 'lazer_selected_skin_snapshot_v1';
const _pluginId = 'fixture.startup';
const _themeId = 'studio.paper';
const _layoutId = 'studio.wide';

class _FailedThemeWrite extends InMemorySharedPreferencesStore {
  _FailedThemeWrite() : super.withData({});

  var attempts = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.lazer_theme_mode' && ++attempts == 1) return false;
    return super.setValue(valueType, key, value);
  }
}

/// The VM blocks independently of first-frame preparations.
class _DelayedPlugins extends PluginManager {
  final enteredRestore = Completer<void>();
  final release = Completer<void>();
  int calls = 0;

  @override
  Future<void> restore() {
    calls++;
    enteredRestore.complete();
    return release.future;
  }
}

class _DeferredBootstrap extends AppState {
  final startup = Completer<void>();
  @override
  Future<void> bootstrap() => startup.future;
}

class _UnusedAudio extends Fake implements AudioEngine {
  @override
  void dispose() {}
}

Future<void> _installSkin(
  Directory root, {
  String version = '1.0.0',
  int weight = 850,
}) async {
  final package = await Directory(
    '${root.path}/$_pluginId',
  ).create(recursive: true);
  await File('${package.path}/manifest.json').writeAsString(
    jsonEncode({
      'id': _pluginId,
      'name': 'Startup fixture',
      'version': version,
      'type': 'theme',
      'apiVersion': 1,
    }),
  );
  await File('${package.path}/main.lua').writeAsString('''
return {call = function(op)
  if op == "describe" then return {providers={},theme=true} end
  if op == "theme" then return {
    theme={id="$_themeId",name="Paper",elements={displayWeight=$weight,colors={primary="#FF334455"}}},
    layout={id="$_layoutId",name="Wide",regularInset=42}
  } end
end}
''');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp(
      'lazer-startup-appearance-',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await directory.delete(recursive: true);
  });

  AppState newState({PluginManager? plugins, PlaybackQueueStore? queue}) {
    final manager =
        plugins ??
        PluginManager(rootDirectory: Directory('${directory.path}/plugins'));
    final state = AppState(
      pluginManager: manager,
      queueStore:
          queue ??
          PlaybackQueueStore(read: () async => null, write: (_) async {}),
    );
    addTearDown(() async {
      final shutdown = manager.shutdownSettled;
      state.dispose();
      await shutdown;
    });
    return state;
  }

  test(
    'preflight restores the presentation before the playback and plugin lanes',
    () async {
      const fonts = FontPreferences({
        FontCategory.body: FontCustomization(scale: 1.3, weight: 600),
      }, FontFamilyPreference(source: FontSource.system));
      SharedPreferences.setMockInitialValues({
        'lazer_theme_mode': 'dark',
        'lazer_language': 'ja',
        'lazer_legacy_palette': 'custom',
        'lazer_legacy_accent': 0xff123456,
        'lazer_ui_mode': 'mobile',
        'lazer_layout_style': 'tablet',
        'lazer_font_preferences': fonts.encode(),
        'lazer_header_blur': 21.0,
        'lazer_corner_strength': 1.5,
        'lazer_legacy_background': 'windowsMica',
        'lazer_background_opacity': .25,
        'lazer_player_background': 'solidColor',
        'lazer_player_background_color': 0xff345678,
        'lazer_auto_dpi_scale': false,
        'lazer_dpi_scale': 1.25,
        'lazer_show_frame_stats': true,
        'lazer_auto_resume_playback': false,
      });
      final prefs = await SharedPreferences.getInstance();
      final plugins = _DelayedPlugins();
      var queueReads = 0;
      final state = newState(
        plugins: plugins,
        queue: PlaybackQueueStore(
          read: () async {
            queueReads++;
            return null;
          },
          write: (_) async {},
        ),
      );
      final ready = state.restoreStartupAppearance(prefs);
      expect(state.restoreStartupAppearance(prefs), same(ready));
      await ready;
      expect(plugins.calls, 0);
      expect(queueReads, 0);
      expect(state.autoResumePlayback, isTrue);
      expect(state.themeMode, ThemeMode.dark);
      expect(state.language, AppLanguage.japanese);
      expect(AppLocalizations.cachedLocale(const Locale('ja')), isNotNull);
      expect(state.accentSeed, const Color(0xff123456));
      expect(state.layoutStyle, AppLayoutStyle.tablet);
      expect(state.fontPreferences.encode(), fonts.encode());
      expect(state.cornerPx, 24);
      expect(state.headerBlur, 21);
      expect(state.backgroundMode, AppBackgroundMode.windowsMica);
      expect(state.backgroundOpacity, .75);
      expect(prefs.getBool('lazer_background_opacity_direction'), isFalse);
      expect(state.playerBackground, AppBackgroundMode.solidColor);
      expect(state.playerBackgroundColor, const Color(0xff345678));
      expect(state.autoDpiScale, isFalse);
      expect(state.dpiScale, 1.25);
      expect(state.showFrameStats, isTrue);
      expect(state.startupSkinNeedsRuntime, isFalse);

      // A second preference read would undo all of these first-frame choices.
      await state.setThemeMode(ThemeMode.light);
      await state.setLanguage(AppLanguage.english);
      await state.setLayoutStyle(AppLayoutStyle.desktop);
      await prefs.setString('lazer_theme_mode', 'system');
      await prefs.setString('lazer_language', 'ja');
      await prefs.setString('lazer_layout_style', 'auto');
      final boot = state.bootstrap();
      expect(state.bootstrap(), same(boot));
      await plugins.enteredRestore.future;
      expect(state.themeMode, ThemeMode.light);
      expect(state.language, AppLanguage.english);
      expect(state.layoutStyle, AppLayoutStyle.desktop);
      plugins.release.complete();
      await boot;
      expect(plugins.calls, 1);
      expect(queueReads, 1);
      expect(state.autoResumePlayback, isFalse);
      expect(state.themeMode, ThemeMode.light);
      expect(state.backgroundOpacity, .75);
    },
  );

  test(
    'repairs an unavailable imported font and tolerates old preference types',
    () async {
      final fonts = const FontPreferences().withFamily(
        FontFamilyPreference(
          source: FontSource.imported,
          family: 'MissingStartupFont',
          path: '${directory.path}/missing.otf',
        ),
      );
      SharedPreferences.setMockInitialValues({
        'lazer_font_preferences': fonts.encode(),
        'lazer_theme_mode': 7,
        'lazer_ui_mode': 'desktop',
        'lazer_language': 'en',
        'lazer_corner_px': 13,
      });
      final prefs = await SharedPreferences.getInstance();
      final state = newState();
      await state.restoreStartupAppearance(prefs);
      expect(state.themeMode, ThemeMode.system);
      expect(state.layoutStyle, AppLayoutStyle.desktop);
      expect(state.language, AppLanguage.english);
      expect(state.cornerPx, 13);
      expect(state.fontPreferences.family.source, FontSource.miSans);
      expect(
        FontPreferences.decode(
          prefs.getString('lazer_font_preferences'),
        ).family.source,
        FontSource.miSans,
      );
    },
  );

  test(
    'a failed theme-mode write retains the preview and can be retried',
    () async {
      final store = _FailedThemeWrite();
      SharedPreferencesStorePlatform.instance = store;
      final state = newState();
      final first = state.setThemeMode(ThemeMode.dark);
      expect(state.themeMode, ThemeMode.dark);
      await expectLater(first, throwsStateError);
      expect((await store.getAll())['flutter.lazer_theme_mode'], isNull);
      await state.setThemeMode(ThemeMode.dark);
      expect((await store.getAll())['flutter.lazer_theme_mode'], 'dark');
      expect(store.attempts, 2);
    },
  );

  test(
    'the selected custom browse image is decoded before startup completes',
    () async {
      final image = File('${directory.path}/cover.png');
      await image.writeAsBytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMQMgn7DwAClAGcHVtGXwAAAABJRU5ErkJggg==',
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lazer_legacy_background', 'customImage');
      await prefs.setString('lazer_legacy_background_image', image.path);
      final state = newState();
      await state.restoreStartupAppearance(prefs);
      expect(state.backgroundImagePath, image.path);
      final status = await backgroundImageProvider(
        image.path,
      ).obtainCacheStatus(configuration: ImageConfiguration.empty);
      expect(status?.keepAlive, isTrue);
    },
  );

  for (final uninstall in [false, true]) {
    test(
      'selected plugin tokens survive VM startup and invalidate on ${uninstall ? "uninstall" : "disable"}',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final root = Directory('${directory.path}/plugins');
        await _installSkin(root);
        final first = newState();
        await first.restoreStartupAppearance(prefs);
        await first.pluginManager.restore();
        expect(first.pluginManager.plugins.single.error, isNull);
        await first.setActiveTheme(_themeId);
        final saved = prefs.getString(_snapshotKey);
        expect(saved, isNotNull);
        final cold = newState();
        await cold.restoreStartupAppearance(prefs);
        expect(cold.pluginManager.plugins, isEmpty);
        expect(cold.startupSkinNeedsRuntime, isFalse);
        expect(cold.activeTheme, first.activeTheme);
        expect(cold.activeTheme.displayWeight, 850);
        expect(cold.pluginLayout, first.pluginLayout);
        expect(cold.pluginLayout?.regularInset, 42);
        expect(
          cold.themeChoices.where((theme) => theme.id == _themeId),
          hasLength(1),
        );
        final revision = cold.pluginSkinRevision;
        await cold.pluginManager.restore();
        expect(cold.pluginSkinRevision, revision);
        if (uninstall) {
          await cold.pluginManager.uninstall(_pluginId);
        } else {
          await cold.pluginManager.setEnabled(_pluginId, false);
        }
        expect(cold.activeTheme, LazerThemeTokens.mio);
        expect(cold.pluginLayout, isNull);
        expect(prefs.containsKey(_snapshotKey), isFalse);
        expect(prefs.getString('lazer_theme_skin'), LazerThemeTokens.mio.id);

        // A previous process may have exited after changing the installation but
        // before removing the preference. Check just that plugin's disk metadata.
        await prefs.setString(_snapshotKey, saved!);
        await prefs.setString('lazer_theme_skin', _themeId);
        final restarted = newState();
        await restarted.restoreStartupAppearance(prefs);
        expect(restarted.activeTheme, LazerThemeTokens.mio);
        expect(restarted.pluginLayout, isNull);
        expect(restarted.startupSkinNeedsRuntime, isFalse);
        expect(prefs.containsKey(_snapshotKey), isFalse);
      },
    );
  }

  testWidgets(
    'the first production frame uses saved brightness, font and language while bootstrap is pending',
    (tester) async {
      final fonts = const FontPreferences().update(
        FontCategory.body,
        const FontCustomization(scale: 1.2, weight: 700),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lazer_theme_mode', 'dark');
      await prefs.setString('lazer_language', 'ja');
      await prefs.setString('lazer_font_preferences', fonts.encode());
      final state = _DeferredBootstrap();
      await tester.runAsync(() => state.restoreStartupAppearance(prefs));
      await tester.pumpWidget(
        LazerApp(
          state: state,
          audio: _UnusedAudio(),
          media: SystemMediaController(state),
          showOobe: true,
          windowFrameEnabled: false,
        ),
      );
      final context = tester.element(find.byType(OobePage));
      expect(Theme.of(context).brightness, Brightness.dark);
      expect(
        Theme.of(context).extension<FontPreferences>()?.encode(),
        fonts.encode(),
      );
      expect(Localizations.localeOf(context), const Locale('ja'));
      expect(state.startup.isCompleted, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'an updated installation loads its new tokens before refreshing the cold snapshot',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final root = Directory('${directory.path}/plugins');
      await _installSkin(root);
      final first = newState();
      await first.pluginManager.restore();
      await first.setActiveTheme(_themeId);
      await _installSkin(root, version: '2.0.0', weight: 550);
      final updating = newState();
      await updating.restoreStartupAppearance(prefs);
      expect(updating.activeTheme, LazerThemeTokens.mio);
      expect(updating.pluginLayout, isNull);
      expect(updating.startupSkinNeedsRuntime, isTrue);
      await updating.bootstrap();
      expect(updating.activeTheme.displayWeight, 550);
      expect(updating.startupSkinNeedsRuntime, isFalse);
      final updated = newState();
      await updated.restoreStartupAppearance(prefs);
      expect(updated.activeTheme.displayWeight, 550);
      expect(updated.pluginLayout?.id, _layoutId);
      expect(updated.startupSkinNeedsRuntime, isFalse);
      expect(updated.pluginManager.plugins, isEmpty);
    },
  );

  test(
    'a legacy missing skin gates startup only until its first complete inventory',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lazer_theme_skin', _themeId);
      final first = newState();
      await first.restoreStartupAppearance(prefs);
      expect(first.startupSkinNeedsRuntime, isTrue);
      await first.bootstrap();
      final second = newState();
      await second.restoreStartupAppearance(prefs);
      expect(second.activeTheme, LazerThemeTokens.mio);
      expect(second.startupSkinNeedsRuntime, isFalse);
      expect(second.pluginManager.plugins, isEmpty);
    },
  );

  test(
    'upgrading a skin without cached tokens resolves its runtime-defined ID once',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lazer_theme_skin', _themeId);
      await _installSkin(Directory('${directory.path}/plugins'));
      final legacy = newState();
      await legacy.restoreStartupAppearance(prefs);
      expect(legacy.startupSkinNeedsRuntime, isTrue);
      expect(legacy.pluginManager.plugins, isEmpty);
      expect(legacy.activeTheme, LazerThemeTokens.mio);
      await legacy.bootstrap();
      expect(legacy.startupSkinNeedsRuntime, isFalse);
      expect(legacy.activeTheme.id, _themeId);
      final next = newState();
      await next.restoreStartupAppearance(prefs);
      expect(next.pluginManager.plugins, isEmpty);
      expect(next.startupSkinNeedsRuntime, isFalse);
      expect(next.activeTheme.id, _themeId);
      expect(next.pluginLayout?.id, _layoutId);
    },
  );
}
