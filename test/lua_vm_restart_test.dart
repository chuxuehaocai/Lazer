import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/diagnostics/app_log.dart';
import 'package:lazer_nextgen/diagnostics/lua_vm_restart.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:path/path.dart' as p;

const String _healthyPlugin = '''
local config = host.resource("config.json")
host.add_setting({id="enabled", type="toggle", title="启用", default=true})
return {providers={{id="demo", name="Demo"}}, call=function(operation)
  if operation == "describe" then return {providers={{id="demo", name="Demo"}}} end
  if operation == "resource" then return config end
  return 7
end}
''';

/// A plugin ZIP with one manifest, one Lua entry and one text resource.
Uint8List _pluginZip({required String id, required String lua}) {
  final manifestBytes = utf8.encode(
    jsonEncode(<String, Object?>{
      'id': id,
      'name': 'Restart $id',
      'version': '1.0.0',
      'provider': 'demo',
      'apiVersion': 1,
      'entry': 'main.lua',
    }),
  );
  final sourceBytes = utf8.encode(lua);
  final resourceBytes = utf8.encode('{"value":42}');
  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('main.lua', sourceBytes.length, sourceBytes))
    ..addFile(
      ArchiveFile('config.json', resourceBytes.length, resourceBytes),
    );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// Polls until [done] holds; the recovery runs on its own schedule.
Future<void> _settle(
  bool Function() done, {
  Duration limit = const Duration(seconds: 20),
}) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > limit) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  group('LuaVmRestartBudget', () {
    test('two consecutive failures ask the user exactly once', () async {
      var attempts = 0;
      var giveUps = 0;
      final budget = LuaVmRestartBudget(
        attempt: () async {
          attempts++;
          return false;
        },
        onGiveUp: () => giveUps++,
        retryDelay: Duration.zero,
      );
      expect(await budget.recover(), isFalse);
      expect(attempts, 2);
      expect(budget.failures, 2);
      expect(budget.exhausted, isTrue);
      expect(giveUps, 1);
      // A later crash cannot start a third attempt nor a second dialog.
      expect(await budget.recover(), isFalse);
      expect(attempts, 2);
      expect(giveUps, 1);
    });

    test(
      'a success clears the count so the next crash gets two tries',
      () async {
        var results = <bool?>[false, true];
        var attempts = 0;
        var giveUps = 0;
        final budget = LuaVmRestartBudget(
          attempt: () async => results[attempts++],
          onGiveUp: () => giveUps++,
          retryDelay: Duration.zero,
        );
        expect(await budget.recover(), isTrue);
        expect(attempts, 2);
        expect(budget.failures, 0);
        expect(giveUps, 0);

        results = <bool?>[true];
        attempts = 0;
        expect(await budget.recover(), isTrue);
        expect(attempts, 1);
        expect(giveUps, 0);
      },
    );

    test('an abandoned attempt is not a failure', () async {
      var attempts = 0;
      var giveUps = 0;
      final budget = LuaVmRestartBudget(
        attempt: () async {
          attempts++;
          return null;
        },
        onGiveUp: () => giveUps++,
        retryDelay: Duration.zero,
      );
      expect(await budget.recover(), isFalse);
      expect(attempts, 1);
      expect(budget.failures, 0);
      expect(budget.exhausted, isFalse);
      expect(giveUps, 0);
    });
  });

  group('PluginManager VM recovery', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('lazer-lua-restart-');
      AppLog.shared.clear();
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('a crashed VM is rebuilt with its gateway and settings', () async {
      final manager = PluginManager(rootDirectory: root);
      addTearDown(manager.dispose);
      var beforeChanges = 0;
      var afterChanges = 0;
      manager.beforeChange = (_) async => beforeChanges++;
      manager.afterChange = () async => afterChanges++;
      final plugin = await manager.importZip(
        _pluginZip(id: 'demo.restart', lua: _healthyPlugin),
      );
      final runtime = plugin.runtime as LuaPluginRuntime;
      expect(manager.gateways, isNotEmpty);
      expect(manager.pluginSettings, isNotEmpty);
      final beforeInstall = beforeChanges;
      final afterInstall = afterChanges;

      runtime.debugSimulateCrash('test');

      // The VM is assigned before start/describe finish registering gateways.
      await _settle(() => afterChanges > afterInstall);
      expect(plugin.runtime, isNotNull);
      expect(identical(plugin.runtime, runtime), isFalse);
      // A successful restart leaves a full budget for the next crash.
      expect(manager.restartFailuresFor('demo.restart'), 0);
      expect(manager.restartFailureNotice, isNull);
      // The registrations `_start` makes are back, not just the VM.
      expect(manager.gateways, isNotEmpty);
      expect(manager.pluginSettings, isNotEmpty);
      expect(await plugin.runtime!.invoke('echo'), 7);
      // The replacement VM boots from the same installed sources and resources.
      expect(await plugin.runtime!.invoke('resource'), '{"value":42}');
      // A crash restart only re-synchronizes the platform: it must never retire
      // the user's account, queue or selection the way `beforeChange` does.
      expect(beforeChanges, beforeInstall);
      expect(afterChanges, afterInstall + 1);

      final snapshot = AppLog.shared.snapshot();
      expect(snapshot, contains('[lua.vm] crash'));
      expect(snapshot, contains('[lua.vm] restart-attempt'));
      expect(snapshot, contains('[lua.vm] restart-ok'));
    });

    test('a failed attempt then a success clears the restart count', () async {
      final manager = PluginManager(rootDirectory: root);
      addTearDown(manager.dispose);
      manager.vmRestartDelay = const Duration(milliseconds: 300);
      final plugin = await manager.importZip(
        _pluginZip(id: 'demo.recover', lua: _healthyPlugin),
      );
      final source = File(p.join(root.path, 'demo.recover', 'main.lua'));
      final healthy = await source.readAsString();
      await source.writeAsString('return {call=function() return ');
      final runtime = plugin.runtime as LuaPluginRuntime;
      final rebound = Completer<void>();
      manager.afterChange = () async => rebound.complete();

      runtime.debugSimulateCrash('test');
      await _settle(() => manager.restartFailuresFor('demo.recover') == 1);
      expect(manager.restartFailuresFor('demo.recover'), 1);

      // The plugin is installable again while the retry is still waiting.
      await source.writeAsString(healthy);
      await rebound.future.timeout(const Duration(seconds: 20));

      expect(plugin.runtime, isNotNull);
      expect(identical(plugin.runtime, runtime), isFalse);
      expect(plugin.error, isNull);
      // One success is enough to hand the next crash a fresh budget.
      expect(manager.restartFailuresFor('demo.recover'), 0);
      expect(manager.restartFailureNotice, isNull);
      expect(await plugin.runtime!.invoke('echo'), 7);
    });

    test('two failed restarts stop the plugin and ask the user once', () async {
      final manager = PluginManager(rootDirectory: root);
      addTearDown(manager.dispose);
      manager.vmRestartDelay = const Duration(milliseconds: 20);
      var beforeChanges = 0;
      var afterChanges = 0;
      manager.beforeChange = (_) async => beforeChanges++;
      manager.afterChange = () async => afterChanges++;
      final plugin = await manager.importZip(
        _pluginZip(id: 'demo.broken', lua: _healthyPlugin),
      );
      // Break the installed source: neither restart attempt can bootstrap it.
      await File(
        p.join(root.path, 'demo.broken', 'main.lua'),
      ).writeAsString('return {call=function() return ');
      final runtime = plugin.runtime as LuaPluginRuntime;
      final beforeInstall = beforeChanges;
      final afterInstall = afterChanges;

      runtime.debugSimulateCrash('test');
      await _settle(() => afterChanges > afterInstall);

      expect(manager.restartFailuresFor('demo.broken'), 2);
      expect(plugin.runtime, isNull);
      expect(plugin.gateways, isEmpty);
      expect(plugin.error, '插件自动重启失败，请关闭应用后重新打开。');
      expect(manager.restartFailureNotice, 'demo.broken');
      expect(AppLog.shared.snapshot(), contains('[lua.vm] restart-exhausted'));
      // The dead gateway is pruned by the platform re-sync, once, and the
      // give-up path still never retires the user's playback.
      expect(beforeChanges, beforeInstall);
      expect(afterChanges, afterInstall + 1);
      // The shell takes the notice once; a repeated poll must not open again.
      expect(manager.acknowledgeRestartFailure(), 'demo.broken');
      expect(manager.restartFailureNotice, isNull);
    });

    test('disabling a crashed plugin cancels its restart', () async {
      final manager = PluginManager(rootDirectory: root);
      addTearDown(manager.dispose);
      manager.vmRestartDelay = const Duration(milliseconds: 300);
      final plugin = await manager.importZip(
        _pluginZip(id: 'demo.race', lua: _healthyPlugin),
      );
      await File(
        p.join(root.path, 'demo.race', 'main.lua'),
      ).writeAsString('return {call=function() return ');
      final runtime = plugin.runtime as LuaPluginRuntime;

      runtime.debugSimulateCrash('test');
      await _settle(() => manager.restartFailuresFor('demo.race') == 1);
      expect(manager.restartFailuresFor('demo.race'), 1);

      // The user acts while the retry is still waiting to start.
      await manager.setEnabled('demo.race', false);

      expect(manager.plugins.single.enabled, isFalse);
      expect(manager.plugins.single.runtime, isNull);
      expect(manager.restartFailuresFor('demo.race'), 0);
      expect(manager.restartFailureNotice, isNull);
      // The abandoned attempt must not leave a worker for a disabled plugin.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(manager.plugins.single.runtime, isNull);
    });
  });
}
