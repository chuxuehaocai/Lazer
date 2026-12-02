import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

const entry = '''local mathlib = require("lib.math")
return {call=function(op)
  local x = 4
  local result = mathlib.double(x)
  local adjusted = result + 1
  return adjusted
end}''';
const lib = '''local function plus(a,b)
  local sum = a+b
  return sum
end
return {double = function(x)
  local n = plus(x,x)
  host.log("info","double")
  return n
end}''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'an attached debugger can interrupt a running loop and detach resumes it',
    () async {
      final entered = Completer<void>(), paused = Completer<void>();
      final runtime = LuaPluginRuntime(
        manifest: PluginManifest.fromJson({
          'id': 'test.debugloop',
          'name': 'Loop',
          'provider': 'loop',
          'apiVersion': 1,
          'version': '1.0.0',
        }),
        sources: const {
          'main.lua': '''return {call=function()
  host.log("info","entered")
  local n = 0
  for i=1,30000 do n = n+i end
  return n
end}''',
        },
        dataDirectory: '',
        onLog: (_) => entered.complete(),
      );
      addTearDown(runtime.shutdown);
      await runtime.debugControl('attach');
      runtime.debugPause.addListener(() {
        if (runtime.debugPause.value != null && !paused.isCompleted) {
          paused.complete();
        }
      });
      final running = runtime.invoke('count');
      await entered.future;
      await runtime.debugControl('pause');
      await paused.future.timeout(const Duration(seconds: 4));
      await runtime.debugControl('detach');
      expect(await running, 450015000);
    },
  );
  test(
    'breakpoints, step into/over/out, locals and trace use live Lua frames',
    () async {
      final logs = <Map<String, dynamic>>[];
      final rt = LuaPluginRuntime(
        manifest: PluginManifest.fromJson({
          'id': 'test.debugger',
          'provider': 'debugger',
          'name': 'Debugger',
          'version': '1.0.0',
          'apiVersion': 1,
        }),
        sources: const {'main.lua': entry, 'lib/math.lua': lib},
        dataDirectory: '',
        onLog: logs.add,
      );
      addTearDown(rt.shutdown);
      Future<Map<String, dynamic>> nextStop() {
        final result = Completer<Map<String, dynamic>>();
        void listen() {
          if (rt.debugPause.value case final stop?) {
            rt.debugPause.removeListener(listen);
            result.complete(stop);
          }
        }

        rt.debugPause.addListener(listen);
        return result.future.timeout(const Duration(seconds: 4));
      }

      await rt.debugControl('attach');
      await rt.debugControl('trace', {'mode': 'lines'});
      await rt.debugControl('break', {'file': 'main.lua', 'line': 4});
      final first = nextStop();
      final call = rt.invoke('go', {}, const Duration(milliseconds: 300));
      final stop = await first;
      expect(stop['file'], 'main.lua');
      expect(stop['frames'][0]['locals']['x'], 4);
      await Future<void>.delayed(const Duration(milliseconds: 420));
      expect(rt.acceptsCalls, isTrue);
      await rt.debugControl('remove', {'file': 'main.lua', 'line': 4});
      final entered = nextStop();
      await rt.debugControl('into');
      final inner = await entered;
      expect(inner['file'], 'lib/math.lua');
      expect(inner['line'], 6);
      expect(inner['frames'][0]['locals']['x'], 4);
      final over = nextStop();
      await rt.debugControl('over');
      final after = await over;
      expect(after['line'], 7);
      expect(after['frames'][0]['locals']['n'], 8);
      final out = nextStop();
      await rt.debugControl('out');
      final outer = await out;
      expect(outer['file'], 'main.lua');
      expect(outer['line'], 5);
      await rt.debugControl('continue');
      expect(await call, 9);
      final events = (await rt.debugControl('events'))['events'] as List;
      expect(
        events.map((e) => e['event']),
        containsAll(['call', 'line', 'return']),
      );
      expect(events.where((e) => e['event'] == 'call').length, 3);
      expect(logs.single['stack'][0]['file'], 'lib/math.lua');
      final lua = await rt.evaluate(
        'host.debug.trace("off"); return type(host.debug.events()), host.debug.stack()[1].file',
      );
      expect(lua, ['table', 'console.lua']);
      await rt.debugControl('detach');
      expect(await rt.invoke('again'), 9);
    },
  );
}
