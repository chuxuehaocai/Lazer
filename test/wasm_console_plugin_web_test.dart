@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/plugins/wasm_console.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/wasm_browser_base_stub.dart'
    if (dart.library.js_interop) 'support/wasm_browser_base.dart';

const _base = String.fromEnvironment('LAZER_WASM_TEST_BASE');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'web import keeps the kernel in binary storage across disable and restore',
    () async {
      final undo = installWorkerBase(_base);
      addTearDown(undo);
      SharedPreferences.setMockInitialValues({});
      var manager = PluginManager();
      addTearDown(() async {
        manager.dispose();
        await manager.shutdownSettled;
      });
      final response = await http.get(
        Uri.base.resolve(_base).resolve('lazer.linux-1.0.0.zip'),
      );
      expect(response.statusCode, 200);
      final plugin = await manager.importZip(response.bodyBytes);
      final id = plugin.manifest.id;
      expect(plugin.console?.memoryMiB, 512);
      final imageKey = '$id/$wasmConsoleImageSha256';
      validateConsoleImage(await readBrowserConsoleImage(imageKey));
      await manager.setEnabled(id, false);
      manager.dispose();
      await manager.shutdownSettled;
      manager = PluginManager();
      await manager.restore();
      expect(manager.plugins.single.enabled, false);
      await manager.setEnabled(id, true);
      expect(manager.plugins.single.console?.cpus, 1);
      final session = await manager.openConsole(manager.plugins.single, 'en');
      expect(session.uri.origin, Uri.base.origin);
      expect(
        session.uri.path,
        endsWith('/assets/assets/wasm_console/index.html'),
      );
      expect(Uri.splitQueryString(session.uri.fragment)['cpus'], '1');
      await manager.uninstall(id);
      expect(await readBrowserConsoleImage(imageKey), isNull);
    },
    skip: _base.isEmpty
        ? 'Stage the production Worker and Linux ZIP at LAZER_WASM_TEST_BASE.'
        : false,
  );
}
