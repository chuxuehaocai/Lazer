import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lazer_nextgen/plugins/plugin_host_bridge.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/plugins/wasm_plugin_runtime.dart';

PluginManifest _manifest() => PluginManifest.fromJson(<String, dynamic>{
  'id': 'test.wasm.host',
  'name': 'Host fixture',
  'version': '1.0.0',
  'apiVersion': 1,
  'runtime': 'wasm',
  'type': 'other',
  'entry': 'main.wasm',
  'permissions': <String, dynamic>{'storage': true},
});

void main() {
  late Directory directory;
  late PluginManifest manifest;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('wasm-host-');
    manifest = _manifest();
  });
  tearDown(() => directory.delete(recursive: true));

  Future<Object?> run(String fixture) async {
    final bridge = LuaPluginHostBridge(
      manifest: manifest,
      resources: const <String, String>{},
      dataDirectory: directory.path,
    );
    final runtime = WasmPluginRuntime(
      moduleBytes: File('test/support/wasm_fixtures/$fixture').readAsBytesSync(),
      hostBridge: bridge,
      timeout: const Duration(seconds: 20),
      startupTimeout: const Duration(seconds: 20),
    );
    addTearDown(runtime.shutdown);
    await runtime.start();
    return runtime.invoke('probe');
  }

  test('a Wasm module reaches host.now through lazer.host_call', () async {
    final reply = await run('host_now.wasm') as Map;
    expect(reply['ok'], isTrue);
    expect(reply['value'], isA<int>());
    expect(reply['value'] as int, greaterThan(0));
  });

  test('arguments cross the boundary as UTF-8 JSON', () async {
    final reply = await run('host_json.wasm') as Map;
    expect(reply['ok'], isTrue);
    // host.json_encode returns the JSON text of the table it was given.
    expect(reply['value'], '{"value":"h\u00e9llo"}');
  });

  test('host storage writes through the same file a Lua plugin uses', () async {
    final reply = await run('host_storage.wasm') as Map;
    expect(reply['ok'], isTrue);
    final saved = File('${directory.path}/storage.json');
    expect(saved.existsSync(), isTrue);
    final decoded = jsonDecode(await saved.readAsString()) as Map;
    expect(decoded['k'], 'v');
  });

  test('the host enforces the same permission rules as Lua', () async {
    final unrestricted = PluginManifest.fromJson(<String, dynamic>{
      'id': 'test.wasm.host',
      'name': 'Host fixture',
      'version': '1.0.0',
      'apiVersion': 1,
      'runtime': 'wasm',
      'type': 'other',
      'entry': 'main.wasm',
    });
    final bridge = LuaPluginHostBridge(
      manifest: unrestricted,
      resources: const <String, String>{},
      dataDirectory: '${directory.path}/denied',
    );
    addTearDown(bridge.shutdown);
    await bridge.start();
    final reply = utf8.decode(
      await bridge.call('storage_set', utf8.encode('{"key":"k","value":"v"}')),
    );
    final decoded = jsonDecode(reply) as Map;
    expect(decoded['ok'], isFalse, reason: 'storage was not declared');
  });

  test('the manager wires the host bridge into an imported Wasm plugin', () async {
    final archive = Archive();
    final manifestBytes = utf8.encode(
      jsonEncode(<String, dynamic>{
        ...manifest.toJson(),
        'type': 'gateway',
        'provider': 'fixture',
        'capabilities': <String>['search'],
        'permissions': <String, dynamic>{'storage': true},
      }),
    );
    archive.addFile(
      ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
    );
    final moduleBytes = File(
      'test/support/wasm_fixtures/host_now.wasm',
    ).readAsBytesSync();
    archive.addFile(
      ArchiveFile('main.wasm', moduleBytes.length, moduleBytes),
    );
    final manager = PluginManager(
      rootDirectory: Directory('${directory.path}/plugins'),
    );
    addTearDown(manager.dispose);
    final installed = await manager.importZip(
      Uint8List.fromList(ZipEncoder().encode(archive)),
    );
    expect(installed.error, isNull);
    expect(installed.manifest.runtime, PluginRuntimeKind.wasm);
    final reply = await installed.runtime!.invoke('ping') as Map;
    expect(reply['ok'], isTrue);
    expect(reply['value'], isA<int>());
  });
}
