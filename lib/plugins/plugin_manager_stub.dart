// i18n:data — platform-support messages are interface keys shown by the plugin
// manager through `context.tr`.
import '../state/build_safe_notifier.dart';
import 'package:flutter/foundation.dart';

import 'plugin_manifest.dart';
import 'wasm_console.dart';
import 'plugin_page_navigation.dart';
import 'plugin_data_access.dart';
import '../gateway/music_gateway.dart';
import '../utils/system_http.dart';
import '../theme/lazer_theme.dart';
import '../state/ui_preferences.dart';
import '../ui/layout_system.dart';
import 'lua_plugin_runtime.dart';
import 'plugin_runtime.dart';
import 'plugin_extensions.dart';

class InstalledPlugin {
  InstalledPlugin(
    this.manifest, {
    required this.enabled,
    this.runtime,
    this.error,
  });
  final PluginManifest manifest;
  WasmConsoleSpec? console;
  bool enabled;
  bool networkGranted = false;
  bool socketGranted = false;
  bool socketServerGranted = false;
  bool websocketGranted = false;
  bool websocketServerGranted = false;
  bool filesystemGranted = false;
  late final PluginDataAccess dataAccess = PluginDataAccess(manifest);
  final Map<String, Object?> settingValues = <String, Object?>{};
  final List<LuaPluginSetting> settings = <LuaPluginSetting>[];
  final List<LuaPlayerMenuItem> playerMenuItems = <LuaPlayerMenuItem>[];
  final List<LuaPluginPage> pages = <LuaPluginPage>[];
  PluginRuntime? runtime;
  // 桩实现没有 Lua 运行时，网关永远为空；类型用基类，跟 io/web 侧的\LuaMusicGateway\n  // 兼容（它是 MusicGateway 的子类）。
  final List<MusicGateway> gateways = <MusicGateway>[];
  MusicGateway? get gateway => null;
  LazerThemeTokens? theme;
  LazerLayoutDefinition? layout;
  String? error;
}

class PluginManager extends ChangeNotifier with BuildSafeNotifier {
  PluginManager({this.rootDirectory});
  final Object? rootDirectory;
  final List<InstalledPlugin> _plugins = [];
  int luaVmInstructionLimit = kLuaVmInstructionLimitDefault;

  void setLuaVmInstructionLimit(int value) {
    luaVmInstructionLimit = normalizeLuaVmInstructionLimit(value);
    for (final plugin in _plugins) {
      final runtime = plugin.runtime;
      if (runtime is LuaPluginRuntime) {
        runtime.setInstructionLimit(luaVmInstructionLimit);
      }
    }
  }

  List<InstalledPlugin> get plugins => List.unmodifiable(_plugins);
  List<MusicGateway> get gateways => const [];
  List<LuaPluginSetting> get pluginSettings => const [];
  List<LuaPlayerMenuItem> get playerMenuItems => const [];
  List<LuaPluginPage> get pluginPages => const [];
  LazerThemeTokens? get activeTheme => null;
  LazerLayoutDefinition? get activeLayout => null;
  int get skinRevision => 0;
  Future<Uint8List> readPageModule(InstalledPlugin plugin) async =>
      throw UnsupportedError('Plugin page unavailable');
  Future<WasmConsoleSession> openConsole(InstalledPlugin plugin, String language) async =>
      throw UnsupportedError('Wasm console unavailable');
  bool busy = false;
  PluginPageNavigation? pageNavigation;
  Future<Object?> Function(Map<String, dynamic> spec)? onPlayerControl;

  /// Applies a plugin's `appearance` palette request; the platform stub has no
  /// VM to call it, but AppState wires it through the same field on every
  /// platform so the callers stay identical.
  Future<Object?> Function(Map<String, dynamic> spec)? onColors;
  bool get hasPlayerEventListeners => false;
  void broadcastPlayerEvent(String type, Map<String, dynamic> data) {}

  /// Completes once every installed plugin has released its worker.
  ///
  /// Paired with [dispose], which cannot await. This variant has no worker to
  /// wait for, so it completes immediately.
  Future<void> get shutdownSettled => Future.wait<void>(<Future<void>>[
    for (final plugin in _plugins)
      plugin.runtime?.settled ?? Future<void>.value(),
  ]);

  void notifyProxyUpdated({required ProxyMode mode, String? endpoint}) {}

  /// The plugin whose automatic restart budget ran out, or null.
  ///
  /// This platform has no Lua VM to restart, so no dialog is ever requested;
  /// the accessors keep every build's plugin manager identical for the shell.
  String? get restartFailureNotice => null;

  /// Reads and clears the pending restart notice; always empty here.
  String? acknowledgeRestartFailure() => null;

  /// Consecutive failed automatic restarts for [id]; always zero here.
  int restartFailuresFor(String id) => 0;

  /// Pause before a second restart attempt. This platform restarts nothing, so
  /// the field only keeps every build's plugin manager signature identical.
  Duration vmRestartDelay = const Duration(milliseconds: 400);

  Future<void> Function(String pluginId)? beforeChange;
  Future<void> Function()? afterChange;
  Future<bool> Function(InstalledPlugin plugin, String permission)?
  onPermissionRequest;
  Future<void> restore() async {}
  Future<InstalledPlugin> importZip(
    Uint8List bytes, {
    String? expectedId,
    String? expectedVersion,
  }) => Future.error(const PluginException('当前平台不支持 ZIP 插件安装。'));
  Future<void> setEnabled(String id, bool enabled) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setDataPermission(String id, String scope, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setNetworkPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setFilesystemPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setSocketPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setSocketServerPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setWebsocketPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setWebsocketServerPermission(String id, bool granted) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> setPluginSetting(
    String pluginId,
    String settingId,
    Object? value,
  ) => Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> invokePluginSetting(String pluginId, String settingId) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> invokePlayerMenu(
    LuaPlayerMenuItem item,
    Map<String, dynamic> track,
  ) => Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> invokePluginPageEvent(
    String pluginId,
    String pageId,
    String elementId,
    Object? value,
  ) => Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
  Future<void> uninstall(String id) =>
      Future.error(const PluginException('当前平台不支持 Lua 插件运行时。'));
}
