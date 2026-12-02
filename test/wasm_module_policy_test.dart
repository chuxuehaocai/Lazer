import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/plugins/wasm/wasm_module_policy.dart';

import 'support/wasm_module.dart';

void main() {
  const manifest = {
    'id': 'fixture.wasm',
    'name': 'Fixture',
    'provider': 'fixture',
    'version': '1.0.0',
    'apiVersion': 1,
    'runtime': 'wasm',
    'entry': 'main.wasm',
  };
  test('runtime and entry type agree; Wasm may declare host permissions', () {
    expect(PluginManifest.fromJson(manifest).runtime, PluginRuntimeKind.wasm);
    expect(
      PluginManifest.fromJson({...manifest, 'permissions': {}}).runtime,
      PluginRuntimeKind.wasm,
    );
    // Wasm reaches the host through lazer.host_call, so it declares the same
    // permission fields a Lua plugin does.
    expect(
      PluginManifest.fromJson({
        ...manifest,
        'permissions': {'storage': true},
      }).storage,
      isTrue,
    );
    expect(
      PluginManifest.fromJson({
        ...manifest,
        'permissions': {
          'network': ['fixture.invalid'],
        },
      }).domains,
      ['fixture.invalid'],
    );
    for (final change in [
      {'runtime': 'unknown'},
      {'entry': 'main.lua'},
      {'runtime': 'lua'},
      {'permissions': 'not-a-map'},
    ]) {
      expect(
        () => PluginManifest.fromJson({...manifest, ...change}),
        throwsFormatException,
        reason: '$change',
      );
    }
  });

  test(
    'a real module with explicit maximum of exactly 256 pages is admitted',
    () {
      expect(
        () => validateWasmPluginModule(wasmModule(maxPages: 256)),
        returnsNormally,
      );
    },
  );
  for (final (name, bytes) in [
    ('independent host import', wasmModule(hostImport: true)),
    ('mismatched ABI export arity', wasmModule(wrongAllocType: true)),
    ('unbounded memory', wasmModule(maxPages: null)),
    ('memory above the page budget', wasmModule(maxPages: 257)),
    ('truncated header', Uint8List.fromList([0, 97, 115, 109])),
  ]) {
    test('admission rejects $name before instantiation', () {
      expect(() => validateWasmPluginModule(bytes), throwsFormatException);
    });
  }

  test(
    'the module-size limit includes the entire binary, even custom sections',
    () {
      const limit = 2 * 1024 * 1024;
      final module = wasmModule();
      // Section 0, a three-byte LEB128 size, and a zero-length custom name.
      Uint8List padded(int length) {
        final n = length - module.length - 4;
        return Uint8List(length)
          ..setAll(0, module)
          ..setAll(module.length, [
            0,
            (n & 127) | 128,
            ((n >> 7) & 127) | 128,
            n >> 14,
          ]);
      }

      expect(() => validateWasmPluginModule(padded(limit)), returnsNormally);
      expect(
        () => validateWasmPluginModule(padded(limit + 1)),
        throwsFormatException,
      );
    },
  );
}
