import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/plugins/plugin_market.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/ui/plugin_manager_page.dart';
import 'package:lazer_nextgen/ui/plugin_market_page.dart';
import 'package:lazer_nextgen/widgets/settings_detail.dart';

/// Counts subscribers, so a page that keeps following reports it cannot show
/// is visible in a test instead of only on a device.
class _CountingMarket extends PluginMarket {
  _CountingMarket(super.manager, {super.client});
  int listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }
}

class _CountingState extends AppState {
  _CountingState({required super.pluginManager, required super.pluginMarket});
  int listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }
}

const _catalogue = {
  'schemaVersion': 1,
  'plugins': [
    {
      'id': 'fixture.alpha',
      'version': '1.2.0',
      'name': 'Alpha',
      'summary': 'first fixture',
      'author': 'fixture',
      'download': 'https://example.com/alpha.zip',
      'sha256':
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    },
    {
      'id': 'fixture.beta',
      'version': '1.3.0',
      'name': 'Beta',
      'summary': 'second fixture',
      'author': 'fixture',
      'download': 'https://example.com/beta.zip',
      'sha256':
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    },
  ],
};

/// Pumps until the tree stops asking for frames; a page that keeps scheduling
/// is the reported symptom and must fail the test instead of hanging it.
Future<void> _settle(WidgetTester tester, String what) async {
  for (var frame = 0; frame < 160; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!tester.binding.hasScheduledFrame) return;
  }
  fail('$what kept scheduling frames: the page never handed the frame back');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  late Directory root;
  late PluginManager manager;
  late _CountingMarket market;
  late _CountingState state;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('plugin-market-return-');
    manager = PluginManager(rootDirectory: root);
    market = _CountingMarket(
      manager,
      client: MockClient(
        (_) async => http.Response(jsonEncode(_catalogue), 200),
      ),
    );
    state = _CountingState(pluginManager: manager, pluginMarket: market);
    await manager.restore();
    await market.restore();
  });

  tearDown(() {
    market.dispose();
    state.dispose();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  testWidgets('returning from the plugin market releases its page and state', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final int baseline = state.listeners;

    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: Scaffold(
          body: SettingsDetailHost(
            compact: false,
            child: Builder(
              builder: (inner) {
                host = inner;
                return const Center(child: Text('Overview'));
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (var visit = 0; visit < 3; visit++) {
      SettingsDetailHost.open(
        host,
        page: (_) => PluginManagerPage(state: state),
        view: (_) => PluginManagerView(state: state),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plugin-market-action')));
      await tester.pumpAndSettle();
      expect(find.byType(PluginMarketView), findsOneWidget);
      expect(find.text('Alpha'), findsOneWidget);

      for (var level = 0; level < 2; level++) {
        await tester.tap(
          find.byKey(const ValueKey('settings-detail-back')).last,
          warnIfMissed: false,
        );
        await tester.pump();
        await _settle(tester, 'visit $visit, Back ${level + 1}');
      }
      expect(
        find.byType(PluginMarketView, skipOffstage: false),
        findsNothing,
        reason: 'the market page must be gone after Back',
      );
      expect(
        find.byType(PluginManagerView, skipOffstage: false),
        findsNothing,
        reason: 'the manager page must be gone after Back',
      );
      // The host is interactive again: its own page is back on screen.
      expect(find.text('Overview'), findsOneWidget);
      // Nothing is left behind to keep the page alive or to report into it.
      expect(market.listeners, 0, reason: 'visit $visit left a listener');
      expect(state.listeners, baseline, reason: 'visit $visit leaked a report');
      expect(market.loading, isFalse);
      expect(market.installing, isNull);
      expect(manager.busy, isFalse);
      expect(SchedulerBinding.instance.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('a covered plugin page stops following app-wide reports', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final int baseline = state.listeners;

    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: Scaffold(
          body: SettingsDetailHost(
            compact: false,
            child: Builder(
              builder: (inner) {
                host = inner;
                return const Center(child: Text('Overview'));
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    SettingsDetailHost.open(
      host,
      page: (_) => PluginManagerPage(state: state),
      view: (_) => PluginManagerView(state: state),
    );
    await tester.pumpAndSettle();
    expect(
      state.listeners,
      baseline + 1,
      reason: 'the visible manager follows playback reports',
    );

    await tester.tap(find.byKey(const ValueKey('plugin-market-action')));
    await tester.pumpAndSettle();
    expect(find.byType(PluginMarketView), findsOneWidget);
    expect(
      state.listeners,
      baseline,
      reason: 'a covered page must not rebuild for reports it cannot show',
    );

    await tester.tap(
      find.byKey(const ValueKey('settings-detail-back')).last,
      warnIfMissed: false,
    );
    await tester.pump();
    await _settle(tester, 'back to the manager');
    expect(
      state.listeners,
      baseline + 1,
      reason: 'the manager follows reports again once it is on screen',
    );
    expect(
      find.byType(PluginMarketView, skipOffstage: false),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a chunked download reports progress in bounded steps', () async {
    const chunks = 200;
    const chunkSize = 64;
    final body = StreamController<List<int>>();
    final counting = _CountingMarket(
      manager,
      client: MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          body.stream,
          200,
          contentLength: chunks * chunkSize,
        ),
      ),
    );
    addTearDown(() {
      counting.dispose();
      body.close();
    });
    var reports = 0;
    counting.addListener(() => reports++);
    final entry = MarketPlugin.fromJson(
      Map<String, dynamic>.from(
        (_catalogue['plugins']! as List).first as Map,
      ),
      pluginIndexUri(defaultPluginSource),
    );
    final installing = counting.install(entry);
    for (var chunk = 0; chunk < chunks; chunk++) {
      body.add(List<int>.filled(chunkSize, 7));
      await Future<void>.delayed(Duration.zero);
    }
    await body.close();
    await installing;

    // Every chunk used to rebuild the page. The bar only has to move in
    // visible steps, so one report per few percent is enough.
    expect(reports, lessThan(chunks ~/ 2));
    expect(reports, greaterThan(1));
    // The final state is still exact: nothing is left busy or half applied.
    expect(counting.installing, isNull);
    expect(counting.progress, isNull);
    expect(counting.error, isNotNull);
    expect(counting.error, contains('校验'));
    expect(manager.plugins, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
