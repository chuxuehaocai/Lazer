import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/settings_page.dart';
import 'package:lazer_nextgen/widgets/apple_ui.dart';

import 'support/music_gateway.dart';

Widget _host(AppState state) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme(compact: true),
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(padding: const EdgeInsets.only(top: 24), disableAnimations: true),
    child: child!,
  ),
  home: Scaffold(body: AppSettingsPage(state: state, categorized: true)),
);

Future<void> _openCategory(WidgetTester tester, String label) async {
  final Finder category = find.ancestor(
    of: find.text(label),
    matching: find.byType(AppleListTile),
  );
  await tester.tap(category);
  await tester.pumpAndSettle();
}

Future<void> _tapSwitch(WidgetTester tester, String key) async {
  final Finder row = find.byKey(ValueKey<String>(key));
  await tester.scrollUntilVisible(row, 120);
  await tester.pumpAndSettle();
  await tester.tap(
    find.descendant(of: row, matching: find.byType(Switch)).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('the playback section carries the auto-resume switch', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final AppState state = AppState(catalog: Catalog(gateway: TestMusicGateway()));
    addTearDown(state.dispose);

    await tester.pumpWidget(_host(state));
    await tester.pumpAndSettle();
    await _openCategory(tester, '播放与滚动');

    final Finder row = find.byKey(
      const ValueKey<String>('auto-resume-playback'),
    );
    await tester.scrollUntilVisible(row, 120);
    expect(row, findsOneWidget);
    expect(find.text('启动后自动续播'), findsOneWidget);
    expect(state.autoResumePlayback, isTrue);

    await _tapSwitch(tester, 'auto-resume-playback');
    expect(state.autoResumePlayback, isFalse);
    expect(
      (await SharedPreferences.getInstance()).getBool(
        'lazer_auto_resume_playback',
      ),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the network section carries the gh-proxy switch', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final AppState state = AppState(catalog: Catalog(gateway: TestMusicGateway()));
    addTearDown(state.dispose);

    await tester.pumpWidget(_host(state));
    await tester.pumpAndSettle();
    await _openCategory(tester, '网络代理');

    final Finder row = find.byKey(const ValueKey<String>('update-gh-proxy'));
    await tester.scrollUntilVisible(row, 120);
    expect(find.text('通过 gh-proxy.com 下载更新'), findsOneWidget);
    expect(state.ghProxyEnabled, isTrue, reason: 'on by default');

    await _tapSwitch(tester, 'update-gh-proxy');
    expect(state.ghProxyEnabled, isFalse);
    expect(
      (await SharedPreferences.getInstance()).getBool('lazer_update_gh_proxy'),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });
}
