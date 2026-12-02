// i18n:data — probe failures are displayed by the plugin manager.
import 'plugin_manifest.dart';
import 'wasm_console.dart';

/// The operation and lifecycle contract shared by plugin engines.
abstract interface class PluginRuntime {
  Future<void> start();

  Future<Object?> invoke(
    String operation, [
    Map<String, dynamic> args = const {},
    Duration? budget,
  ]);

  /// Initiates shutdown without waiting (e.g. during synchronous disposal).
  void close();

  Future<void> shutdown();

  /// Completes once the worker and any pending shutdown have settled.
  Future<void> get settled;
}

/// Wasm ABI v1 requires an object for `describe`; older Lua plugins can rely
/// on manifest defaults instead. A failed operation is not a description.
Future<Object?> describePluginRuntime(
  PluginRuntime runtime,
  PluginRuntimeKind kind,
) async {
  if (kind == PluginRuntimeKind.lua) return runtime.invoke('describe');
  Object? description;
  try {
    description = await runtime.invoke('describe');
  } catch (_) {
    // Do not put a guest response or an exception containing its data in UI.
  }
  if (description is! Map || description['error'] != null) {
    throw const FormatException('Wasm 插件的 describe 必须返回 JSON 对象。');
  }
  return description;
}

Future<void> probePluginRuntime(PluginRuntime probe, PluginRuntimeKind kind, {PluginManifest? manifest}) async {
  try {
    // start checks the module's ABI exports; describe exercises the JSON ABI.
    try {
      await probe.start();
    } catch (_) {
      if (kind == PluginRuntimeKind.lua) rethrow;
      throw const FormatException('Wasm 插件启动失败，请检查模块和 ABI 导出。');
    }
    if (kind == PluginRuntimeKind.wasm) {
      final description = await describePluginRuntime(probe, kind);
      if (manifest != null) WasmConsoleSpec.parse(manifest, description);
    }
  } finally {
    await probe.shutdown();
  }
}
