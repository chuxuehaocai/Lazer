import 'package:flutter/widgets.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/wasm_plugin_runtime.dart';

class PluginCanvasWorker {
  PluginCanvasWorker(PluginManager manager, InstalledPlugin plugin)
    : runtime = manager
          .readPageModule(plugin)
          .then((b) => WasmPluginRuntime(moduleBytes: b)) {
    runtime.ignore();
  }
  final Future<WasmPluginRuntime> runtime;
  bool closed = false;
  Widget get view => const SizedBox.shrink();
  Future<Object?> invoke(String op, Map<String, dynamic> args) async {
    final engine = await runtime;
    if (closed) throw StateError('Session closed');
    return engine.invoke(op, args);
  }

  void close() {
    closed = true;
    runtime.then((engine) => engine.close()).ignore();
  }
}
