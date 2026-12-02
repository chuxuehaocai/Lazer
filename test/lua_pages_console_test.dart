import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_host_bridge.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/plugins/plugin_page_navigation.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Navigation implements PluginPageNavigation {
  final stack = <PluginBuiltinPage>[];
  final calls = <String>[];

  @override
  Future<bool> push(PluginBuiltinPage page) async {
    await Future<void>.delayed(Duration.zero);
    calls.add(page.id);
    stack.add(page);
    return true;
  }

  @override
  bool pop() {
    calls.add('pop');
    if (stack.isEmpty) return false;
    stack.removeLast();
    return true;
  }
}

const _ids = ['oobe', 'settings', 'plugins', 'now_playing'];

PluginManifest _manifest({bool navigation = false, bool wasm = false}) =>
    PluginManifest.fromJson({
      'id': 'test.lua-pages',
      'name': 'Pages',
      'version': '1.0.0',
      'apiVersion': 1,
      'type': 'other',
      if (wasm) 'runtime': 'wasm',
      if (navigation) 'permissions': {'navigation': true},
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'the VM validates navigation, exposes IDs and keeps custom pages callable',
    () async {
      final routes = _Navigation();
      PluginPageNavigation? mounted = routes;
      LuaPluginRuntime start(bool allowed) {
        final runtime = LuaPluginRuntime(
          manifest: _manifest(navigation: allowed),
          dataDirectory: '',
          sources: const {
            'main.lua': '''
return {call = function(op, args)
  if op == 'list' then return host.pages.list() end
  if op == 'owned' then return host.pages() end
  if op == 'permission' then return host.info().permissions.navigation end
  if op == 'push' then
    local ok, value = pcall(host.pages.page_push, args.page)
    return {ok = ok, value = value}
  end
  if op == 'pop' then
    local ok, value = pcall(host.pages.page_pop)
    return {ok = ok, value = value}
  end
end}
''',
          },
          pageNavigation: () => mounted,
          onPageEdited: (spec) async {
            expect(spec, {'operation': 'list'});
            return [
              {'id': 'custom'},
            ];
          },
        );
        addTearDown(runtime.shutdown);
        return runtime;
      }

      final denied = start(false);
      expect(await denied.invoke('list'), _ids);
      expect(await denied.invoke('permission'), false);
      for (final op in ['push', 'pop']) {
        final result = await denied.invoke(op, {'page': 'oobe'}) as Map;
        expect(result['ok'], false);
        expect(result['value'], contains('Navigation permission required'));
      }
      expect(routes.calls, isEmpty);

      final granted = start(true);
      expect(await granted.invoke('permission'), true);
      expect(await granted.invoke('owned'), [
        {'id': 'custom'},
      ]);
      for (final id in _ids) {
        expect(await granted.invoke('push', {'page': id}), {
          'ok': true,
          'value': true,
        });
      }
      final unknown = await granted.invoke('push', {'page': 'private'}) as Map;
      expect(unknown['ok'], false);
      expect(unknown['value'], contains('Unknown built-in page'));
      expect(routes.calls, _ids);
      expect(await granted.invoke('pop'), {'ok': true, 'value': true});
      expect(routes.stack, PluginBuiltinPage.values.take(3));
      mounted = null;
      expect(await granted.invoke('push', {'page': 'settings'}), {
        'ok': true,
        'value': false,
      });
      expect(await granted.invoke('pop'), {'ok': true, 'value': false});
      expect(routes.calls, [..._ids, 'pop']);
    },
  );

  test(
    'the Wasm v1 pages operation keeps listing the plugin-owned pages',
    () async {
      final bridge = LuaPluginHostBridge(
        manifest: _manifest(wasm: true),
        resources: const {},
        dataDirectory: '',
        onPageEdited: (spec) async {
          expect(spec['operation'], 'list');
          return [
            {'id': 'wasm-page'},
          ];
        },
      );
      addTearDown(bridge.shutdown);
      final response = await bridge.call('pages', utf8.encode('{}'));
      expect(jsonDecode(utf8.decode(response)), {
        'ok': true,
        'value': [
          {'id': 'wasm-page'},
        ],
      });
    },
  );

  test(
    'DeveloperConsole runs expressions, imports every host binding and keeps its session',
    () async {
      final state = AppState();
      addTearDown(state.dispose);
      final routes = _Navigation();
      state.pluginManager.pageNavigation = routes;
      final console = state.developerConsole;
      await console.execute('pages.page_push(pages.oobe)');
      expect(console.history, isEmpty);
      expect(routes.calls, isEmpty);
      await state.setDeveloperConsoleEnabled(true);
      Future<String> run(String source) async {
        await console.execute(source);
        expect(
          console.entries.last.error,
          false,
          reason: console.entries.last.text,
        );
        return console.entries.last.text;
      }

      expect(await run('1 + 2'), '3');
      await run('/debug attach');
      await run('/debug break console.lua:2');
      final paused = Completer<void>();
      void observe() {
        if (!paused.isCompleted &&
            console.entries.lastOrNull?.text.contains(
                  'breakpoint · console.lua:2',
                ) ==
                true) {
          paused.complete();
        }
      }

      console.addListener(observe);
      final pending = console.execute('local v = 41\nreturn v+1');
      await paused.future.timeout(const Duration(seconds: 4));
      console.removeListener(observe);
      expect(await run('/debug stack'), contains('"v": 41'));
      await run('/debug continue');
      await pending;
      expect(console.entries.any((e) => e.text == '42'), isTrue);
      await run('/debug detach');
      expect(
        await run(
          'for k,v in pairs(host) do assert(_G[k] == v, k) end; return true',
        ),
        'true',
      );
      expect(
        await run('pages.list()'),
        '{"oobe", "settings", "plugins", "now_playing"}',
      );
      expect(await run('=json_decode(\'{"value":42}\').value'), '42');
      expect(await run('answer = 40; return answer'), '40');
      expect(await run('host.pages.page_push(host.pages.oobe)'), 'true');
      expect(
        await run(
          'pages.page_push(pages.settings); pages.page_push(pages.plugins); return pages.page_pop()',
        ),
        'true',
      );
      expect(routes.calls, ['oobe', 'settings', 'plugins', 'pop']);
      expect(await run('player_state().state'), 'paused');
      expect(await run('type(now_playing)'), 'function');
      expect(await run('request_permission("history")'), 'false');
      expect(await run('local ok = pcall(player_recent); return ok'), 'false');
      expect(
        await run('local ok = pcall(storage_set, "test", "v"); return ok'),
        'false',
      );
      expect(await run('type(coroutine), type(os), type(io)'), 'nil\nnil\nnil');

      await console.execute('error("bad chunk")');
      expect(console.entries.last.error, true);
      await console.execute('/unknown');
      expect(console.entries.last.error, true);
      expect(await run('answer + 2'), '42');
      expect(await run('/help'), contains('pages.page_push(pages.oobe)'));
      await console.execute('/clear');
      expect(console.entries, isEmpty);
      expect(await run('answer'), '40');
      await run('/reset');
      expect(await run('answer'), 'nil');
      expect(await run('pages == host.pages'), 'true');
      expect(console.history, contains('/reset'));
      await state.setDeveloperConsoleEnabled(false);
      expect(console.entries, isEmpty);
      expect(console.history, isEmpty);
    },
  );
}
