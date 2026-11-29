// Regression test for the hosted lua_dardo_plus `string.gmatch` bug.
//
// The package advanced the scan position with `lastIndexOf(last) + length + 1`.
// For "6:30" with `[^:]+` that yields "6", then reads past "30" and throws
// RangeError; Lazer reports the plugin as unresponsive. The host patch in
// tool/patch_lua_dardo_plus.dart must be applied before running this test
// (CI does), exactly like the existing async-host-call test.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

const _source = '''
local parts = {}
for part in string.gmatch("6:30", "[^:]+") do
  parts[#parts + 1] = part
end

local captures = {}
for key, value in string.gmatch("a=1,b=2", "([a-z])=([0-9])") do
  captures[#captures + 1] = key .. ":" .. value
end

local words = {}
for word in string.gmatch("one two three", "[a-z]+") do
  words[#words + 1] = word
end

return {
  call = function(operation)
    if operation == "describe" then return { providers = {} } end
    return {
      parts = parts,
      captures = captures,
      words = words,
    }
  end,
}
''';

PluginManifest _manifest() => PluginManifest.fromJson(const {
  'id': 'demo.gmatch',
  'name': 'gmatch regression',
  'version': '1.0.0',
  'provider': 'demo',
  'apiVersion': 1,
  'entry': 'main.lua',
});

void main() {
  test(
    'gmatch walks durations and capture groups without RangeError',
    () async {
      final directory = await Directory.systemTemp.createTemp('lua-gmatch');
      addTearDown(() => directory.delete(recursive: true));
      final runtime = LuaPluginRuntime(
        manifest: _manifest(),
        sources: const {'main.lua': _source},
        dataDirectory: directory.path,
        timeout: const Duration(seconds: 20),
      );
      addTearDown(runtime.close);

      await runtime.start();
      final result = Map<String, dynamic>.from(
        await runtime.invoke('run') as Map,
      );
      expect(result['parts'], ['6', '30']);
      expect(result['captures'], ['a:1', 'b:2']);
      expect(result['words'], ['one', 'two', 'three']);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
