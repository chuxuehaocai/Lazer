import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/l10n/app_localizations.dart';
import 'package:lazer_nextgen/plugins/plugin_extensions.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/ui_preferences.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/settings_page.dart';
import 'package:lazer_nextgen/utils/system_http.dart';
import 'package:lazer_nextgen/widgets/apple_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/music_gateway.dart';

Finder _key(String value) => find.byKey(ValueKey(value));

class _Plugin extends PluginManager {
  final writes = <(String, String, Object?)>[];
  @override
  List<LuaPluginSetting> get pluginSettings => [
    for (final (id, label) in [
      ('retry', 'Retry alternate versions'),
      ('art', 'Load artwork'),
    ])
      LuaPluginSetting.fromSpec(
        pluginId: 'fixture',
        pluginName: 'Test provider',
        spec: {'id': id, 'type': 'toggle', 'title': label, 'default': false},
      ),
  ];

  @override
  Future<void> setPluginSetting(
    String pluginId,
    String settingId,
    Object? value,
  ) async {
    writes.add((pluginId, settingId, value));
  }
}

Future<AppState> _openSettings(
  WidgetTester tester, {
  bool categorized = true,
  bool compact = true,
  PluginManager? plugins,
}) async {
  tester.view.physicalSize = compact
      ? const Size(390, 844)
      : const Size(1280, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final state = AppState(
    catalog: Catalog(gateway: TestMusicGateway()),
    pluginManager: plugins,
  )..layoutStyle = compact ? AppLayoutStyle.phone : AppLayoutStyle.desktop;
  addTearDown(state.dispose);
  await tester.pumpWidget(
    MaterialApp(
      showSemanticsDebugger: false,
      locale: const Locale('en'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      theme: buildAppleTheme(compact: compact),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: Scaffold(
        body: AppSettingsPage(state: state, categorized: categorized),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return state;
}

Future<void> _search(WidgetTester tester, String text) async {
  await tester.enterText(_key('settings-search-field'), text);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The real English asset is decoded off the UI isolate; finish this before
  // pumping fake widget-test frames so the settings navigator already exists.
  setUpAll(() => AppLocalizations.loadLocale(const Locale('en')));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final categorized in [true, false]) {
    testWidgets(
      'settings search changes the actual saved setting (categorized: $categorized)',
      (tester) async {
        final state = await _openSettings(
          tester,
          categorized: categorized,
          compact: categorized,
        );
        await _search(tester, '  RESUME PLAYBACK  ');
        final row = _key('auto-resume-playback');
        expect(row, findsOneWidget);
        expect(find.text('Resume playback on launch'), findsOneWidget);
        expect(_key('skip-unavailable-songs'), findsNothing);
        final control = find.descendant(of: row, matching: find.byType(Switch));
        await tester.ensureVisible(control);
        await tester.tap(control);
        await tester.pumpAndSettle();
        expect(tester.widget<Switch>(control).value, isFalse);
        expect(state.autoResumePlayback, isFalse);
        expect(
          (await SharedPreferences.getInstance()).getBool(
            'lazer_auto_resume_playback',
          ),
          isFalse,
        );

        await _search(tester, '自动续播');
        expect(
          row,
          findsOneWidget,
          reason: 'source-language labels work in English too',
        );
        await _search(tester, 'no_such_setting_84ed');
        expect(find.text('No matching settings'), findsOneWidget);
        expect(row, findsNothing);
        await tester.tap(_key('settings-search-clear'));
        await tester.pumpAndSettle();
        expect(find.text('No matching settings'), findsNothing);
        expect(
          tester
              .widget<AppleSearchField>(_key('settings-search-field'))
              .controller
              .text,
          isEmpty,
        );
        if (categorized) expect(find.text('Network Proxy'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final compact in [false, true]) {
    testWidgets(
      'opening a real search result preserves the query on Back (compact: $compact)',
      (tester) async {
        await _openSettings(tester, compact: compact);
        await _search(tester, 'Font customization');
        final result = _key('open-font-settings');
        await tester.ensureVisible(result);
        await tester.tap(result);
        await tester.pumpAndSettle();
        expect(_key('reset-all-fonts'), findsOneWidget);
        await tester.tap(_key('settings-detail-back'));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<AppleSearchField>(_key('settings-search-field'))
              .controller
              .text,
          'Font customization',
        );
        expect(result, findsOneWidget);
        expect(_key('auto-resume-playback'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a network search result changes the proxy used by the app', (
    tester,
  ) async {
    final previousMode = SystemHttpProxy.currentMode;
    final previousEndpoint = SystemHttpProxy.customEndpoint;
    final previousRules = SystemHttpProxy.cachedSystemRules;
    addTearDown(
      () => SystemHttpProxy.setMode(
        previousMode,
        endpoint: previousEndpoint,
        initialSystemRules: previousRules,
      ),
    );
    SystemHttpProxy.setMode(ProxyMode.direct);
    await _openSettings(tester);
    await _search(tester, '手动配置代理');
    final custom = _key('network-proxy-custom');
    await tester.ensureVisible(custom);
    await tester.tap(custom);
    await tester.pumpAndSettle();
    expect(SystemHttpProxy.currentMode, ProxyMode.custom);
    expect(
      (await SharedPreferences.getInstance()).getString(
        SystemHttpProxy.prefKeyMode,
      ),
      'custom',
    );
  });

  testWidgets('results include only matching live plugin controls', (
    tester,
  ) async {
    final plugin = _Plugin();
    await _openSettings(tester, plugins: plugin);
    await _search(tester, 'alternate versions');
    expect(_key('lua-setting-fixture-art'), findsNothing);
    final toggle = _key('lua-setting-fixture-retry');
    await tester.tap(toggle);
    expect(plugin.writes, [('fixture', 'retry', true)]);
  });

  testWidgets('search respects layout-specific availability', (tester) async {
    final state = await _openSettings(tester, compact: false);
    await _search(tester, '应用音量');
    expect(
      _key('app-volume'),
      findsNothing,
      reason: 'desktop uses the player bar for volume',
    );
    expect(state.layoutStyle, AppLayoutStyle.desktop);
    expect(tester.takeException(), isNull);
  });
}
