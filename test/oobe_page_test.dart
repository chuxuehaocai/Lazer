import 'dart:async';
import 'dart:ui' show CheckedState;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/l10n/app_localizations.dart';
import 'package:lazer_nextgen/storage/oobe_preferences.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/theme/font_preferences.dart';
import 'package:lazer_nextgen/theme/lazer_theme.dart';
import 'package:lazer_nextgen/ui/oobe_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _completedKey = OobePreferences.completedKey;
final _finish = find.byKey(const ValueKey('oobe-finish'));
final _skip = find.byKey(const ValueKey('oobe-skip'));

Future<SharedPreferences> _reopenPreferences() {
  SharedPreferences.resetStatic();
  return SharedPreferences.getInstance();
}

Future<void> _show(
  WidgetTester tester, {
  ThemeMode mode = ThemeMode.system,
  ThemeData? darkTheme,
  Future<void> Function(ThemeMode)? onThemeModeChanged,
  VoidCallback? onFinished,
  bool reduceMotion = false,
  double textScale = 1,
  Widget? home,
}) async {
  await tester.runAsync(() => AppLocalizations.loadLocale(const Locale('en')));
  await tester.pumpWidget(
    MaterialApp(
      showSemanticsDebugger: false,
      theme: buildAppleTheme(brightness: Brightness.light),
      darkTheme: darkTheme ?? buildAppleTheme(brightness: Brightness.dark),
      themeMode: mode,
      locale: const Locale('en'),
      localizationsDelegates: const [AppLocalizations.delegate],
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: reduceMotion,
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home:
          home ??
          OobePage(
            initialThemeMode: mode,
            onThemeModeChanged: onThemeModeChanged ?? (_) async {},
            onFinished: onFinished ?? () {},
          ),
    ),
  );
}

class _RetryStore extends InMemorySharedPreferencesStore {
  _RetryStore() : super.withData({'flutter.$_completedKey': false});

  int attempts = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.$_completedKey' && ++attempts == 1) return false;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'a fresh install interrupted after a background scan still sees setup',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('unrelated_plugin_key', 'present');
      expect(await OobePreferences.shouldShowOnLaunch(prefs), isTrue);
      expect(prefs.getBool(_completedKey), isFalse);

      await prefs.setBool('lazer_local_music_autoscan_v1', true);
      expect(
        await OobePreferences.shouldShowOnLaunch(await _reopenPreferences()),
        isTrue,
      );
      await OobePreferences.markCompleted();
      expect(
        await OobePreferences.shouldShowOnLaunch(await _reopenPreferences()),
        isFalse,
      );
    },
  );

  test(
    'existing installations retain their settings and skip first launch',
    () async {
      for (final entry in <String, Object>{
        'lazer_theme_mode': 'dark',
        'lazer_update_checked_at': 123,
        'lazer_local_music_autoscan_v1': true,
        'hifi_native_engine': true,
        'lazer.web.plugin.example': '{}',
      }.entries) {
        SharedPreferences.setMockInitialValues({entry.key: entry.value});
        final prefs = await SharedPreferences.getInstance();
        expect(
          await OobePreferences.shouldShowOnLaunch(prefs),
          isFalse,
          reason: entry.key,
        );
        final reopened = await _reopenPreferences();
        expect(reopened.getBool(_completedKey), isTrue);
        expect(reopened.get(entry.key), entry.value);
      }
    },
  );

  testWidgets(
    'first frame uses the restored theme and exposes labelled keyboard controls',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1366, 768);
      addTearDown(tester.view.reset);
      const ink = Color(0xffffe3b0);
      final darkTheme = buildAppleTheme(
        brightness: Brightness.dark,
        fonts: const FontPreferences({
          FontCategory.pageTitle: FontCustomization(scale: 1.25),
        }, FontFamilyPreference(source: FontSource.system)),
        ui: LazerThemeTokens.apple.copyWith(darkColors: {'label': ink}),
      );
      await _show(
        tester,
        mode: ThemeMode.dark,
        darkTheme: darkTheme,
        reduceMotion: true,
      );

      final heading = find.text('Welcome to Lazer');
      expect(heading.hitTestable(), findsOneWidget);
      expect(tester.getSemantics(heading).flagsCollection.isHeader, isTrue);
      expect(Theme.of(tester.element(heading)).brightness, Brightness.dark);
      final style = tester.widget<Text>(heading).style!;
      expect(style.color, ink);
      expect(style.fontSize, darkTheme.textTheme.displayLarge!.fontSize);
      expect(style.fontFamily, darkTheme.textTheme.displayLarge!.fontFamily);
      expect(
        tester.getSize(find.byType(RadioGroup<ThemeMode>)).width,
        lessThanOrEqualTo(480),
      );
      expect(
        tester
            .getSemantics(find.text('Dark'))
            .getSemanticsData()
            .flagsCollection
            .isChecked,
        CheckedState.isTrue,
      );
      expect(_finish.hitTestable(), findsOneWidget);
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(
        tester
            .getSemantics(find.text('Light'))
            .getSemanticsData()
            .flagsCollection
            .isChecked,
        CheckedState.isTrue,
      );
    },
  );

  testWidgets(
    'welcome and appearance stack on phones and sit side by side on desktop',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final welcome = find.text('Welcome to Lazer');
      final appearance = find.byType(RadioGroup<ThemeMode>);
      for (final width in [390.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 850);
        await _show(tester, reduceMotion: true);
        expect(welcome.hitTestable(), findsOneWidget);
        expect(_finish.hitTestable(), findsOneWidget);
        if (width < 740) {
          expect(
            tester.getRect(welcome).bottom,
            lessThan(tester.getRect(appearance).top),
          );
        } else {
          expect(
            tester.getRect(welcome).right,
            lessThan(tester.getRect(appearance).left),
          );
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Done commits the chosen appearance once before completing setup',
    (tester) async {
      final prefs = await SharedPreferences.getInstance();
      await OobePreferences.shouldShowOnLaunch(prefs);
      final changes = <ThemeMode>[];
      final savingTheme = Completer<void>();
      var exits = 0;
      await _show(
        tester,
        onThemeModeChanged: (mode) async {
          changes.add(mode);
          await savingTheme.future;
          await prefs.setString('lazer_theme_mode', mode.name);
        },
        onFinished: () => exits++,
      );
      await tester.tap(find.text('Dark'));
      await tester.pump();
      expect(changes, isEmpty);
      expect(
        Theme.of(tester.element(find.text('Welcome to Lazer'))).brightness,
        Brightness.dark,
      );
      expect(prefs.getString('lazer_theme_mode'), isNull);
      await tester.tap(_finish);
      await tester.tap(_skip);
      expect(changes, [ThemeMode.dark]);
      expect(exits, 0);
      expect(prefs.getBool(_completedKey), isFalse);

      savingTheme.complete();
      await tester.pumpAndSettle();
      expect(exits, 1);
      final reopened = await _reopenPreferences();
      expect(reopened.getString('lazer_theme_mode'), 'dark');
      expect(await OobePreferences.shouldShowOnLaunch(reopened), isFalse);
    },
  );

  testWidgets(
    'Skip is reachable with large text and preserves the current appearance',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 400);
      addTearDown(tester.view.reset);
      final changes = <ThemeMode>[];
      var exits = 0;
      await _show(
        tester,
        mode: ThemeMode.light,
        textScale: 2,
        reduceMotion: true,
        onThemeModeChanged: (mode) async => changes.add(mode),
        onFinished: () => exits++,
      );

      await tester.ensureVisible(find.text('Dark'));
      await tester.tap(find.text('Dark'));
      await tester.pump();
      await tester.ensureVisible(_skip);
      expect(_skip.hitTestable(), findsOneWidget);
      await tester.tap(_skip);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(changes, isEmpty);
      expect(exits, 1);
      expect(
        await OobePreferences.shouldShowOnLaunch(await _reopenPreferences()),
        isFalse,
      );
    },
  );

  testWidgets('a completed welcome page can be pushed and backed out of', (
    tester,
  ) async {
    await OobePreferences.markCompleted();
    final changes = <ThemeMode>[];
    var exits = 0;
    await _show(tester, home: const Scaffold(body: Text('Library')));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => OobePage(
            initialThemeMode: ThemeMode.dark,
            onThemeModeChanged: (mode) async => changes.add(mode),
            onFinished: () => exits++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Welcome to Lazer'), findsOneWidget);
    await tester.tap(find.text('Light'));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Library'), findsOneWidget);
    expect(changes, isEmpty);
    expect(exits, 0);
    expect(
      await OobePreferences.shouldShowOnLaunch(await _reopenPreferences()),
      isFalse,
    );
  });

  testWidgets('a failed appearance save can be retried before leaving', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await OobePreferences.shouldShowOnLaunch(prefs);
    final changes = <ThemeMode>[];
    var exits = 0;
    await _show(
      tester,
      onThemeModeChanged: (mode) async {
        changes.add(mode);
        if (changes.length == 1) throw StateError('temporary store failure');
      },
      onFinished: () => exits++,
    );
    await tester.tap(find.text('Dark'));
    await tester.pump();
    await tester.tap(_finish);
    await tester.pumpAndSettle();
    expect(exits, 0);
    expect(prefs.getBool(_completedKey), isFalse);
    await tester.tap(_finish);
    await tester.pumpAndSettle();
    expect(changes, [ThemeMode.dark, ThemeMode.dark]);
    expect(exits, 1);
    expect((await _reopenPreferences()).getBool(_completedKey), isTrue);
  });

  testWidgets(
    'a failed completion write leaves a visible retry and does not exit',
    (tester) async {
      final store = _RetryStore();
      SharedPreferencesStorePlatform.instance = store;
      final changes = <ThemeMode>[];
      var exits = 0;
      await _show(
        tester,
        onThemeModeChanged: (mode) async => changes.add(mode),
        onFinished: () => exits++,
      );
      await tester.tap(find.text('Dark'));
      await tester.pump();
      await tester.tap(_finish);
      await tester.pumpAndSettle();
      expect(exits, 0);
      expect(
        find.text('Your settings could not be saved. Please try again.'),
        findsOneWidget,
      );
      expect((await store.getAll())['flutter.$_completedKey'], isFalse);
      await tester.tap(_finish);
      await tester.pumpAndSettle();
      expect(store.attempts, 2);
      expect(changes, [ThemeMode.dark]);
      expect(exits, 1);
      expect(
        await OobePreferences.shouldShowOnLaunch(await _reopenPreferences()),
        isFalse,
      );
    },
  );
}
