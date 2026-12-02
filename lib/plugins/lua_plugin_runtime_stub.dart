// i18n:data — platform-support messages are interface keys shown by the plugin
// UI through `context.tr`.
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'plugin_manifest.dart';
import 'plugin_page_navigation.dart';
import 'plugin_runtime.dart';
import '../utils/system_http.dart';
import '../state/ui_preferences.dart';

/// Web-safe facade. Browser deployments can still inspect plugin metadata;
/// network plugins are enabled by the native client where ZIP storage and
/// isolates are available.
class LuaPluginRuntime implements PluginRuntime {
  final debugPause = ValueNotifier<Map<String, dynamic>?>(null);
  Future<Map<String, dynamic>> debugControl(
    String action, [
    Map<String, dynamic> args = const {},
  ]) => Future.error(UnsupportedError('Lua VM unavailable'));
  bool get acceptsCalls => false;
  int get sessionRevision => 0;
  LuaPluginRuntime({
    required this.manifest,
    required this.sources,
    this.resources = const <String, String>{},
    required this.dataDirectory,
    this.developmentPreview = false,
    this.timeout = const Duration(seconds: 40),
    this.instructionLimit = kLuaVmInstructionLimitDefault,
    this.httpHandler,
    this.networkGranted = false,
    this.socketGranted = false,
    this.socketServerGranted = false,
    this.websocketGranted = false,
    this.websocketServerGranted = false,
    this.filesystemGranted = false,
    this.permissionRequester,
    this.onSettingAdded,
    this.onPlayerMenuItemAdded,
    this.onPageAdded,
    this.onPageEdited,
    this.pageNavigation,
    this.onPlayerControl,
    this.onColors,
    this.onLog,
    this.onVmCrash,
  });
  final PluginManifest manifest;
  final Map<String, String> sources;
  final Map<String, String> resources;
  final String dataDirectory;
  final bool developmentPreview;
  final Duration timeout;
  int instructionLimit;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>)?
  httpHandler;
  final bool networkGranted;
  final bool socketGranted;
  final bool socketServerGranted;
  final bool websocketGranted;
  final bool websocketServerGranted;
  final bool filesystemGranted;
  final Future<bool> Function(String permission)? permissionRequester;
  final Future<Object?> Function(Map<String, dynamic> spec)? onSettingAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)?
  onPlayerMenuItemAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPageAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPageEdited;
  final PluginPageNavigation? Function()? pageNavigation;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPlayerControl;
  final Future<Object?> Function(Map<String, dynamic> spec)? onColors;
  final void Function(Map<String, dynamic> record)? onLog;

  /// Reports a VM that died on its own so its owner can rebuild it. The
  /// platform stub has no VM to crash; the field keeps every build's
  /// constructor identical.
  void Function(String reason, Object? error, StackTrace? stack)? onVmCrash;

  /// Reproduces a VM crash in tests of the shared plugin manager contract.
  void debugSimulateCrash([String reason = 'debug']) {}

  void setInstructionLimit(int value) {
    instructionLimit = normalizeLuaVmInstructionLimit(value);
  }

  @override
  Future<void> start() =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  @override
  Future<Object?> invoke(
    String operation, [
    Map<String, dynamic> args = const {},
    Duration? budget,
  ]) => Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));

  /// Completes once the runtime holds no worker or listener.
  ///
  /// The native implementation waits for its isolate to release the listen
  /// ports; the browser build has nothing to release, so this is immediate.
  @override
  Future<void> get settled => Future<void>.value();

  @override
  Future<void> shutdown() async {
    close();
  }

  @override
  void close() {}
  void updateProxy({required ProxyMode mode, String? endpoint}) {}
  Future<List<String>> reloadModule(String path, String source) =>
      evaluate(source);
  Future<List<String>> evaluate(String source) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
}
