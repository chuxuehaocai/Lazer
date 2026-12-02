import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/plugins/plugin_extensions.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/ui/plugin_settings.dart';

class _Pages extends PluginManager {
  @override
  List<LuaPluginPage> pluginPages = [];

  void show(List<LuaPluginPage> pages) {
    pluginPages = pages;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('now-playing placement survives page edits and is opt-in', () {
    final manifest = PluginManifest.fromJson({
      'id': 'test.pages',
      'apiVersion': 1,
      'type': 'other',
      'runtime': 'wasm',
      'name': 'Pages',
      'version': '1.0.0',
      'capabilities': ['page_canvas_v1'],
    });
    final pages = <LuaPluginPage>[];
    LuaPluginPageEditor.registerDescription(manifest, {
      'pages': [
        {'id': 'tools', 'title': 'Tools', 'elements': []},
        {
          'id': 'meter',
          'title': 'Meter',
          'nowPlaying': true,
          'surface': 'canvas',
          'orientation': 'landscape',
          'elements': [],
        },
      ],
    }, pages);
    expect(pages.first.nowPlaying, isFalse);
    final changed = pages.last.copyWithElements([]).patch({
      'title': 'New meter',
    });
    expect(changed.nowPlaying && changed.canvas && changed.landscape, isTrue);
    expect(changed.toSpec()['title'], 'New meter');
  });

  testWidgets('header follows enabled pages and opens the selected owner', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = _Pages();
    final state = AppState(pluginManager: manager);
    LuaPluginPage page(String owner, String title) => LuaPluginPage.fromSpec(
      pluginId: owner,
      pluginName: owner,
      spec: {
        'id': 'same',
        'title': title,
        'icon': 'lyrics',
        'nowPlaying': true,
        'elements': [
          {'type': 'text', 'text': '$owner content'},
        ],
      },
    );

    final first = page('first', 'First page'),
        second = page('second', 'Second page');
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: Scaffold(body: NowPlayingPluginButton(state: state)),
      ),
    );
    expect(find.byType(IconButton), findsNothing);
    manager.show([first]);
    await tester.pump();
    expect(find.byTooltip('First page'), findsOneWidget);
    manager.show([first, second]);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.extension_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Second page'));
    await tester.pumpAndSettle();
    expect(find.text('second content'), findsOneWidget);
    expect(find.text('first content'), findsNothing);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    manager.show([]);
    await tester.pump();
    expect(find.byIcon(Icons.extension_outlined), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
}
