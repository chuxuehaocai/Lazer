import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_console_evaluator.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

void main() {
  test(
    'console evaluates expressions and keeps variables in its session',
    () async {
      final lua = ConsoleCapableLuaState();
      expect(await lua.evaluate('x = 40'), isEmpty);
      expect(await lua.evaluate('x + 2'), ['42']);
      expect(await lua.evaluate('print("hello", x)'), ['hello\t40']);
    },
  );

  test('console rejects oversized input before compiling it', () async {
    final lua = ConsoleCapableLuaState();
    await expectLater(
      lua.evaluate('x' * (16 * 1024 + 1)),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('an exhausted console budget is a typed failure', () async {
    final lua = ConsoleCapableLuaState(consoleInstructionBudget: 2000);
    await expectLater(
      lua.evaluate('local n = 0\nwhile true do n = n + 1 end'),
      throwsA(isA<LuaInstructionBudgetException>()),
    );
    // The failed chunk must not leave the shared state unbounded.
    expect(await lua.evaluate('1 + 1'), ['2']);
  });

  test('an evaluated chunk reports the frames it failed in', () async {
    final runtime = LuaPluginRuntime(
      manifest: PluginManifest.fromJson(const {
        'id': 'lazer.console-test',
        'name': 'Console',
        'version': '1.0.0',
        'apiVersion': 1,
        'provider': 'console',
      }),
      sources: const {'main.lua': 'return {call=function() end}'},
      dataDirectory: '',
      timeout: const Duration(seconds: 5),
      instructionLimit: 20000,
    );
    addTearDown(runtime.close);
    await runtime.start();
    // The console echoes the interpreter's message *and* the frames the chunk
    // died in: the Lua VM has no call stack of its own to report.
    await expectLater(
      runtime.evaluate('error("boom")'),
      throwsA(
        isA<PluginException>().having(
          (error) => error.message,
          'message',
          allOf(contains('boom'), contains('#0')),
        ),
      ),
    );
    expect(await runtime.evaluate('1 + 2'), ['3']);
  });
}
