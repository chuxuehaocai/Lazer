// i18n:data — manager status and validation messages are interface keys shown
// by the plugin manager through `context.tr`.
import '../state/build_safe_notifier.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'plugin_package.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../storage/app_storage.dart';
import '../gateway/lua_music_gateway.dart';
import '../gateway/music_gateway.dart';
import '../utils/media_requests.dart';
import '../utils/system_http.dart';
import '../diagnostics/app_log.dart';
import '../diagnostics/lua_vm_restart.dart';
import '../theme/lazer_theme.dart';
import '../state/ui_preferences.dart';
import '../ui/layout_system.dart';
import 'lua_plugin_runtime.dart';
import 'lua_theme_engine.dart';
import 'plugin_manifest.dart';

import 'wasm_console.dart';
import 'wasm_console_io.dart';
import 'plugin_page_navigation.dart';
import 'plugin_runtime.dart';
import 'plugin_host_bridge.dart';
import 'wasm_plugin_runtime.dart';
import 'plugin_data_access.dart';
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
  final List<LuaMusicGateway> gateways = [];
  LazerThemeTokens? theme;
  LazerLayoutDefinition? layout;
  MusicGateway? get gateway => gateways.firstOrNull;

  String? error;
}

class PluginManager extends ChangeNotifier with BuildSafeNotifier {
  PluginManager({this.rootDirectory});
  Directory? rootDirectory;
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
  List<MusicGateway> get gateways => [
    for (final plugin in _plugins)
      if (plugin.enabled && plugin.runtime != null) ...plugin.gateways,
  ];
  List<LuaPluginSetting> get pluginSettings => [
    for (final plugin in _plugins)
      if (plugin.enabled && plugin.runtime != null) ...plugin.settings,
  ];
  List<LuaPlayerMenuItem> get playerMenuItems => [
    for (final plugin in _plugins)
      if (plugin.enabled && plugin.runtime != null) ...plugin.playerMenuItems,
  ];
  List<LuaPluginPage> get pluginPages => [
    for (final plugin in _plugins)
      if (plugin.enabled && plugin.runtime != null) ...plugin.pages,
  ];
  LazerThemeTokens? get activeTheme => _plugins
      .where((plugin) => plugin.enabled && plugin.runtime != null)
      .map((plugin) => plugin.theme)
      .whereType<LazerThemeTokens>()
      .firstOrNull;
  LazerLayoutDefinition? get activeLayout => _plugins
      .where((plugin) => plugin.enabled && plugin.runtime != null)
      .map((plugin) => plugin.layout)
      .whereType<LazerLayoutDefinition>()
      .firstOrNull;
  LazerThemeTokens? _hashedTheme;
  LazerLayoutDefinition? _hashedLayout;
  int? _skinRevision;
  int get skinRevision {
    final LazerThemeTokens? theme = activeTheme;
    final LazerLayoutDefinition? layout = activeLayout;
    final int? cached = _skinRevision;
    if (cached != null && theme == _hashedTheme && layout == _hashedLayout) {
      return cached;
    }
    _hashedTheme = theme;
    _hashedLayout = layout;
    return _skinRevision = Object.hash(
      theme?.toJson().toString(),
      layout?.toJson().toString(),
    );
  }

  bool busy = false;
  PluginPageNavigation? pageNavigation;
  Future<Object?> Function(Map<String, dynamic> spec)? onPlayerControl;

  /// Consecutive automatic VM restarts a crashed plugin gets.
  ///
  /// The VM cannot restart itself: starting it is what registers its gateways,
  /// settings, pages and theme, so only [_start] can bring one back. Two
  /// failures in a row mean the plugin cannot start again in this session and
  /// the user is asked to reopen the app; any success resets the count.
  static const int maximumVmRestartAttempts =
      LuaVmRestartBudget.defaultMaximumAttempts;

  /// Pause before a second restart attempt, exposed so tests can widen the
  /// window in which a user action has to win.
  Duration vmRestartDelay = const Duration(milliseconds: 400);

  /// Consecutive failed restarts per plugin id.
  final Map<String, int> _restartFailures = <String, int>{};

  /// Bumped by every user action on a plugin; an in-flight restart that sees a
  /// newer value stops instead of overwriting what the user just did.
  final Map<String, int> _restartRevision = <String, int>{};

  /// Plugin ids with a recovery running, so one crash cannot start two.
  final Set<String> _restarting = <String>{};

  /// Completes when the recovery for a plugin stops touching it, so a user
  /// action can wait for a half-finished restart instead of racing it.
  final Map<String, Completer<void>> _recoveryIdle =
      <String, Completer<void>>{};

  /// Serializes the operations that stop, start or delete a VM — one restart
  /// and one user action must never spawn two workers for the same plugin.
  Future<void> _mutation = Future<void>.value();

  /// The plugin whose restart budget ran out, waiting for the app shell to
  /// tell the user exactly once. Taken by [acknowledgeRestartFailure].
  String? _restartNotice;

  /// The plugin whose automatic restart budget ran out, or null.
  String? get restartFailureNotice => _restartNotice;

  /// Reads and clears the pending notice, so the dialog opens only once per
  /// failure streak instead of once per failed operation.
  String? acknowledgeRestartFailure() {
    final String? id = _restartNotice;
    _restartNotice = null;
    return id;
  }

  /// Consecutive failed automatic restarts for [id]; zero for a healthy plugin.
  int restartFailuresFor(String id) => _restartFailures[id] ?? 0;

  /// Invalidates any restart in flight for [id].
  void _invalidateRestart(String id) {
    _restartRevision[id] = (_restartRevision[id] ?? 0) + 1;
  }

  /// Runs [action] after every queued mutation of a plugin VM has finished.
  Future<T> _serialize<T>(Future<T> Function() action) {
    final Completer<T> result = Completer<T>();
    _mutation = _mutation.then((_) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  /// Whether [plugin] may still be rebuilt by the recovery identified by
  /// [revision]: it is enabled, installed, and the user has not touched it.
  bool _isRestartCandidate(InstalledPlugin plugin, int revision) =>
      !_disposed &&
      plugin.enabled &&
      _plugins.contains(plugin) &&
      (_restartRevision[plugin.manifest.id] ?? 0) == revision;

  /// Waits for the recovery of [id] to release the plugin.
  ///
  /// A user action calls this after invalidating the restart: the attempt then
  /// abandons its own VM and only afterwards does the action stop, start or
  /// delete one — never two workers for the same plugin at once.
  Future<void> _awaitRecovery(String id) =>
      _recoveryIdle[id]?.future ?? Future<void>.value();

  /// Applies a plugin's `appearance` palette request; AppState injects this
  /// because it owns the accent the settings page also edits.
  Future<Object?> Function(Map<String, dynamic> spec)? onColors;

  static bool _listensToPlayerEvents(InstalledPlugin plugin) {
    if (!plugin.enabled || plugin.runtime == null) return false;
    final caps = plugin.manifest.capabilities;
    return caps.contains('player_events') || caps.contains('player-events');
  }

  bool get hasPlayerEventListeners => _plugins.any(_listensToPlayerEvents);

  void broadcastPlayerEvent(String type, Map<String, dynamic> data) {
    for (final plugin in _plugins) {
      if (!_listensToPlayerEvents(plugin)) continue;
      unawaited(
        plugin.runtime!
            .invoke('player_event', {
              'type': type,
              'data': data,
              ...data,
            }, const Duration(milliseconds: 1500))
            .catchError((Object _) => null),
      );
    }
  }

  bool _disposed = false;
  Future<void>? _restoring;

  void notifyProxyUpdated({required ProxyMode mode, String? endpoint}) {
    for (final plugin in _plugins) {
      final runtime = plugin.runtime;
      if (runtime is LuaPluginRuntime) {
        runtime.updateProxy(mode: mode, endpoint: endpoint);
      }
    }
  }

  /// Stop owned playback and detach gateways before shutting down a VM.
  Future<void> Function(String pluginId)? beforeChange;
  Future<void> Function()? afterChange;
  Future<bool> Function(InstalledPlugin plugin, String permission)?
  onPermissionRequest;

  Future<void> _saveDataPermissions(InstalledPlugin plugin) async {
    if (!_plugins.contains(plugin)) {
      throw const PluginException('Plugin is no longer installed');
    }
    await File(
      p.join((await root).path, plugin.manifest.id, '.data-permissions'),
    ).writeAsString(jsonEncode(plugin.dataAccess.granted.toList()));
    _notify();
  }

  Future<void> setDataPermission(String id, String scope, bool granted) async {
    final plugin = _plugins.firstWhere((value) => value.manifest.id == id);
    plugin.dataAccess.setGranted(scope, granted);
    await _saveDataPermissions(plugin);
  }

  Future<bool> _requestPermission(
    InstalledPlugin plugin,
    String permission,
  ) async {
    if (permission == 'network' && plugin.networkGranted) return true;
    if (permission == 'socket' && plugin.socketGranted) return true;
    if (permission == 'socketServer' && plugin.socketServerGranted) return true;
    if (permission == 'websocket' && plugin.websocketGranted) return true;
    if (permission == 'websocketServer' && plugin.websocketServerGranted) {
      return true;
    }
    if (permission == 'filesystem' && plugin.filesystemGranted) return true;
    if (onPermissionRequest == null) return false;
    bool granted;
    try {
      granted = await onPermissionRequest!(plugin, permission);
    } catch (_) {
      return false;
    }
    if (granted) {
      // The request originates inside this plugin's isolate. Restarting the
      // runtime here would wait for that isolate to finish the request while
      // it is waiting for this answer, so persist the grant in place. The
      // runtime updates its own capability after the reply; explicit toggles
      // still use the lifecycle-aware setters below.
      await _rememberPermission(plugin, permission);
    }
    return granted;
  }

  Future<void> _rememberPermission(
    InstalledPlugin plugin,
    String permission,
  ) async {
    final String? markerName = switch (permission) {
      'network' => '.network-enabled',
      'socket' => '.socket-enabled',
      'socketServer' => '.socket-server-enabled',
      'websocket' => '.websocket-enabled',
      'websocketServer' => '.websocket-server-enabled',
      'filesystem' => '.filesystem-enabled',
      _ => null,
    };
    if (markerName == null) return;
    switch (permission) {
      case 'network':
        plugin.networkGranted = true;
      case 'socket':
        plugin.socketGranted = true;
      case 'socketServer':
        plugin.socketServerGranted = true;
      case 'websocket':
        plugin.websocketGranted = true;
      case 'websocketServer':
        plugin.websocketServerGranted = true;
      case 'filesystem':
        plugin.filesystemGranted = true;
    }
    await File(
      p.join((await root).path, plugin.manifest.id, markerName),
    ).writeAsString('');
    _notify();
  }

  Future<Object?> _registerSetting(
    InstalledPlugin plugin,
    Map<String, dynamic> spec,
  ) async {
    final setting = LuaPluginSetting.fromSpec(
      pluginId: plugin.manifest.id,
      pluginName: plugin.manifest.name,
      spec: spec,
      persistedValue: plugin.settingValues[spec['id']],
    );
    if (!plugin.settings.any((value) => value.id == setting.id) &&
        plugin.settings.length >= 64) {
      throw const FormatException('Too many plugin settings');
    }
    plugin.settings.removeWhere((value) => value.id == setting.id);
    plugin.settings.add(setting);
    plugin.settingValues[setting.id] = setting.value;
    await _persistSettingValues(plugin);
    _notify();
    return setting.value;
  }

  Future<Object?> _registerPlayerMenuItem(
    InstalledPlugin plugin,
    Map<String, dynamic> spec,
  ) async {
    final item = LuaPlayerMenuItem.fromSpec(
      pluginId: plugin.manifest.id,
      pluginName: plugin.manifest.name,
      spec: spec,
    );
    if (!plugin.playerMenuItems.any((value) => value.id == item.id) &&
        plugin.playerMenuItems.length >= 32) {
      throw const FormatException('Too many plugin player menu items');
    }
    plugin.playerMenuItems.removeWhere((value) => value.id == item.id);
    plugin.playerMenuItems.add(item);
    _notify();
    return true;
  }

  Future<Object?> _registerPage(
    InstalledPlugin plugin,
    Map<String, dynamic> spec,
  ) async {
    final page = LuaPluginPage.fromSpec(
      pluginId: plugin.manifest.id,
      pluginName: plugin.manifest.name,
      spec: spec,
    );
    LuaPluginPageEditor.register(plugin.pages, page);
    _notify();
    return true;
  }

  /// Restyles, re-shapes or extends a page this plugin already registered.
  Future<Object?> _editPage(
    InstalledPlugin plugin,
    Map<String, dynamic> spec,
  ) async {
    final result = LuaPluginPageEditor.apply(
      pages: plugin.pages,
      pluginId: plugin.manifest.id,
      pluginName: plugin.manifest.name,
      spec: spec,
    );
    _notify();
    return result;
  }

  Future<void> _loadSettingValues(InstalledPlugin plugin) async {
    try {
      final file = File(
        p.join(
          (await root).parent.path,
          'lua_plugin_data',
          plugin.manifest.id,
          'ui-settings.json',
        ),
      );
      if (!await file.exists() || await file.length() > 128 * 1024) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        plugin.settingValues
          ..clear()
          ..addAll(Map<String, Object?>.from(decoded));
      }
    } catch (_) {}
  }

  Future<void> _persistSettingValues(InstalledPlugin plugin) async {
    try {
      final file = File(
        p.join(
          (await root).parent.path,
          'lua_plugin_data',
          plugin.manifest.id,
          'ui-settings.json',
        ),
      );
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(plugin.settingValues));
    } catch (_) {}
  }

  /// Re-reads a plugin's declarative skin after a setting or page change.
  ///
  /// Skin tokens (`cornerScale`, `railWidth`, colours …) are host-side data that
  /// was loaded exactly once in [_start], so a plugin that keeps a slider for one
  /// of them had no way to make the change visible without a restart. The host
  /// now re-runs the plugin's `theme`/`describe` pair and repaints in place; a
  /// failed reload keeps the previous skin instead of flashing the default theme.
  Future<void> _reloadSkin(InstalledPlugin plugin) async {
    final runtime = plugin.runtime;
    if (runtime == null || plugin.error != null) return;
    if (!plugin.enabled || !_plugins.contains(plugin)) return;
    try {
      final description = await runtime.invoke('describe');
      final skin = await LuaThemeEngine.load(runtime, description);
      if (skin == null) return;
      if (skin.theme == plugin.theme && skin.layout == plugin.layout) {
        return;
      }
      plugin.theme = skin.theme;
      plugin.layout = skin.layout;
      _notify();
    } catch (e) {
      final wasm = plugin.manifest.runtime == PluginRuntimeKind.wasm;
      AppLog.shared.event(wasm ? 'wasm.plugin' : 'lua.plugin', 'skin-reload-failed', {
        'plugin': plugin.manifest.id,
        'error': wasm ? e.runtimeType.toString() : '$e',
      });
    }
  }

  Future<void> setPluginSetting(
    String pluginId,
    String settingId,
    Object? value,
  ) async {
    final plugin = _plugins.firstWhere((item) => item.manifest.id == pluginId);
    final index = plugin.settings.indexWhere((item) => item.id == settingId);
    if (index < 0) throw const PluginException('插件设置不存在。');
    final setting = plugin.settings[index];
    if (!setting.accepts(value)) {
      throw const PluginException('插件设置值无效。');
    }
    _beginNotificationBatch();
    try {
      plugin.settingValues[settingId] = value;
      plugin.settings[index] = setting.copyWithValue(value);
      await _persistSettingValues(plugin);
      _notify();
      try {
        await plugin.runtime?.invoke('setting_changed', {
          'id': settingId,
          'value': value,
        });
      } catch (_) {
        // The value is host-owned and remains available after a plugin restart.
      }
      await _reloadSkin(plugin);
    } finally {
      _endNotificationBatch();
    }
  }

  Future<void> invokePluginSetting(String pluginId, String settingId) async {
    final plugin = _plugins.firstWhere((item) => item.manifest.id == pluginId);
    if (!plugin.settings.any((item) => item.id == settingId)) {
      throw const PluginException('插件设置不存在。');
    }
    _beginNotificationBatch();
    try {
      await plugin.runtime?.invoke('setting_changed', {
        'id': settingId,
        'value': null,
      });
      await _reloadSkin(plugin);
    } finally {
      _endNotificationBatch();
    }
  }

  Future<void> invokePlayerMenu(
    LuaPlayerMenuItem item,
    Map<String, dynamic> track,
  ) async {
    final plugin = _plugins.firstWhere(
      (value) => value.manifest.id == item.pluginId,
      orElse: () => throw const PluginException('插件不存在。'),
    );
    if (!plugin.playerMenuItems.any((value) => value.id == item.id)) return;
    await plugin.runtime?.invoke('player_menu', {
      'id': item.id,
      'track': track,
    });
  }

  Future<void> invokePluginPageEvent(
    String pluginId,
    String pageId,
    String elementId,
    Object? value,
  ) async {
    final plugin = _plugins.firstWhere(
      (item) => item.manifest.id == pluginId,
      orElse: () => throw const PluginException('插件不存在。'),
    );
    final pageIndex = plugin.pages.indexWhere((item) => item.id == pageId);
    if (pageIndex < 0) throw const PluginException('插件页面不存在。');
    final page = plugin.pages[pageIndex];
    final elementIndex = page.elements.indexWhere(
      (item) => item.id == elementId,
    );
    if (elementIndex < 0) throw const PluginException('插件页面控件不存在。');
    final element = page.elements[elementIndex];
    if (!element.accepts(value)) {
      throw const PluginException('插件页面控件值无效。');
    }
    final elements = [...page.elements];
    elements[elementIndex] = element.type == LuaPluginPageElementType.secretField || element.type == LuaPluginPageElementType.qrInput
        ? element : element.copyWithValue(value);
    _beginNotificationBatch();
    try {
      plugin.pages[pageIndex] = page.copyWithElements(elements);
      _notify();
      await plugin.runtime?.invoke('page_event', {
        'page': pageId,
        'id': elementId,
        'value': value,
      });
      await _reloadSkin(plugin);
    } finally {
      _endNotificationBatch();
    }
  }

  Future<Directory> get root async => rootDirectory ??= Directory(
    p.join((await AppStorage.shared.supportDirectory()).path, 'lua_plugins'),
  );

  Future<void> restore() => _restoring ??= _restore();
  Future<void> _restore() async {
    try {
      final directory = await (await root).create(recursive: true);
      await for (final item in directory.list(followLinks: false)) {
        if (item is! Directory || p.basename(item.path).startsWith('.')) {
          continue;
        }
        try {
          final manifest = PluginManifest.decode(utf8.decode(
            await _readInstalledFile(File(p.join(item.path, 'manifest.json'))),
          ));
          if (p.basename(item.path) != manifest.id) continue;
          final disabled = await File(p.join(item.path, '.disabled')).exists();
          final plugin = InstalledPlugin(manifest, enabled: !disabled);
          await _loadSettingValues(plugin);
          if (manifest.runtime == PluginRuntimeKind.lua) {
            Future<bool> marker(String name) => File(p.join(item.path, name)).exists();
            plugin.networkGranted = await marker('.network-enabled');
            plugin.socketGranted = await marker('.socket-enabled');
            plugin.socketServerGranted = await marker('.socket-server-enabled');
            plugin.websocketGranted = await marker('.websocket-enabled');
            plugin.websocketServerGranted = await marker('.websocket-server-enabled');
            plugin.filesystemGranted = await marker('.filesystem-enabled');
            final dataFile = File(p.join(item.path, '.data-permissions'));
            if (await dataFile.exists()) {
              final grants = jsonDecode(await dataFile.readAsString());
              if (grants is List) {
                for (final scope in manifest.dataPermissions) {
                  if (grants.contains(scope)) plugin.dataAccess.setGranted(scope, true);
                }
              }
            }
          } else {
            plugin.networkGranted = manifest.domains.isNotEmpty &&
                await File(p.join(item.path, '.network-enabled')).exists();
            if (disabled) await _readWasmEntry(item, manifest);
          }
          _plugins.add(plugin);
          if (!disabled) await _start(plugin);
        } catch (_) {
          /* Ignore incomplete staging directories. */
        }
      }
    } catch (_) {
      // Plugin storage may be unavailable in a sandboxed test or web build.
    }
    _notify();
  }

  Future<Uint8List> readPageModule(InstalledPlugin plugin) async {
    if (!plugin.enabled ||
        plugin.runtime == null ||
        !_plugins.contains(plugin) ||
        !plugin.manifest.supportsCanvas) {
      throw StateError('Plugin page is inactive');
    }
    final directory = Directory(p.join((await root).path, plugin.manifest.id));
    return _readWasmEntry(
      directory,
      plugin.manifest,
      fileName: wasmPageModuleName,
    );
  }

  Future<WasmConsoleSession> openConsole(InstalledPlugin plugin, String language) async {
    final spec = plugin.console;
    final runtime = plugin.runtime;
    bool active() => plugin.enabled && runtime != null &&
        _plugins.contains(plugin) && identical(runtime, plugin.runtime);
    if (busy || spec == null || !active()) throw StateError('Console is inactive');
    final image = File(p.join((await root).path, plugin.manifest.id, wasmConsoleImageName));
    final bytes = await _readInstalledFile(image, limit: maxConsoleImageBytes);
    return prepareWasmConsole(plugin.manifest.id, spec, language, bytes, active);
  }

  static Future<Uint8List> _readInstalledFile(File file, {int limit = maxPluginFileBytes}) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('Expected a regular plugin file');
    }
    final handle = await file.open();
    try {
      final size = await handle.length();
      if (size > limit) throw const FormatException('插件解压后体积过大。');
      // Bound the read itself, even if the file grows after the size check.
      final bytes = await handle.read(size + 1);
      if (bytes.length != size) throw const FormatException('Plugin file changed');
      return bytes;
    } finally {
      await handle.close();
    }
  }

  static Future<Uint8List> _readWasmEntry(
    Directory directory,
    PluginManifest manifest, {
    String? fileName,
  }) async {
    // Walk without following links, including links in a nested entry's path.
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException('Expected an installed plugin directory');
    }
    var count = 0;
    var total = 0;
    Uint8List? module;
    var hasImage = false;
    await for (final file in directory.list(recursive: true, followLinks: false)) {
      if (file is Directory) continue;
      if (file is! File) throw const FormatException('Unexpected plugin link');
      final name = p.relative(file.path, from: directory.path).replaceAll('\\', '/');
      if (name == '.disabled') continue;
      if (!isAllowedPluginFile(manifest, name)) {
        throw const FormatException('Unexpected installed plugin file');
      }
      final size = await file.length();
      total += size;
      final isImage = name == manifest.consoleImage;
      hasImage |= isImage;
      if (++count > maxPluginFiles || size > (isImage ? maxConsoleImageBytes : maxPluginFileBytes) ||
          total > maxPluginUnpackedBytes) {
        throw const FormatException('插件解压后体积过大。');
      }
      if (name == (fileName ?? manifest.entry)) module = await _readInstalledFile(file);
    }
    if (manifest.consoleImage != null && !hasImage) throw const FormatException('Missing console image');
    if (module == null) throw const FormatException('缺少插件入口。');
    validateWasmModuleBytes(module);
    return module;
  }

  Future<PluginRuntime> _createRuntime(InstalledPlugin plugin) async {
      final directory = Directory(p.join((await root).path, plugin.manifest.id));
      final dataDirectory = p.join(
        (await root).parent.path,
        'lua_plugin_data',
        plugin.manifest.id,
      );
      if (plugin.manifest.runtime == PluginRuntimeKind.wasm) {
        final module = await _readWasmEntry(directory, plugin.manifest);
        final resources = await _readTextResources(directory);
        late final WasmPluginRuntime wasm;
        bool active() =>
            plugin.enabled &&
            _plugins.contains(plugin) &&
            identical(plugin.runtime, wasm) &&
            wasm.acceptsCalls;
        final bridge = LuaPluginHostBridge(
          manifest: plugin.manifest,
          resources: resources,
          dataDirectory: dataDirectory,
          instructionLimit: luaVmInstructionLimit,
          networkGranted: plugin.networkGranted,
          socketGranted: plugin.socketGranted,
          socketServerGranted: plugin.socketServerGranted,
          websocketGranted: plugin.websocketGranted,
          websocketServerGranted: plugin.websocketServerGranted,
          filesystemGranted: plugin.filesystemGranted,
          permissionRequester: (permission) =>
              _requestPermission(plugin, permission),
          onSettingAdded: (spec) => _registerSetting(plugin, spec),
          onPlayerMenuItemAdded: (spec) => _registerPlayerMenuItem(plugin, spec),
          onPageAdded: (spec) => _registerPage(plugin, spec),
          onPageEdited: (spec) => _editPage(plugin, spec),
          onPlayerControl: (spec) => plugin.dataAccess.dispatch(
            spec,
            prompt: (permission) async {
              final granted =
                  await onPermissionRequest?.call(plugin, permission) ?? false;
              return active() && granted;
            },
            persist: () => _saveDataPermissions(plugin),
            isActive: active,
            backend: (request) async {
              if (!plugin.enabled || !_plugins.contains(plugin)) {
                throw const PluginException('Plugin is disabled');
              }
              return onPlayerControl?.call(request);
            },
          ),
          onColors: (spec) {
            if (!active()) throw const PluginException('Plugin is disabled');
            final apply = onColors;
            if (apply == null) {
              throw const PluginException('Color control is unavailable');
            }
            return apply(spec);
          },
          onLog: (record) => _logPluginRecord(plugin, record),
        );
        wasm = WasmPluginRuntime(moduleBytes: module, hostBridge: bridge);
        return wasm;
      }
      final sources = <String, String>{};
      final resources = await _readTextResources(directory, sources: sources);
      var total = 0;
      await for (final file in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (file is! File) continue;
        final name = p
            .relative(file.path, from: directory.path)
            .replaceAll('\\', '/');
        final isLua = name.endsWith('.lua');
        if (!isLua) continue;
        total += await file.length();
        if (total > 8 * 1024 * 1024) throw const FormatException();
        sources[name] = await file.readAsString();
      }
      late final LuaPluginRuntime runtime;
      bool isCurrentRuntime() =>
          !_disposed &&
          plugin.enabled &&
          _plugins.contains(plugin) &&
          identical(plugin.runtime, runtime) &&
          runtime.acceptsCalls;
      runtime = LuaPluginRuntime(
        manifest: plugin.manifest,
        sources: sources,
        resources: resources,
        dataDirectory: dataDirectory,
        instructionLimit: luaVmInstructionLimit,
        networkGranted: plugin.networkGranted,
        socketGranted: plugin.socketGranted,
        socketServerGranted: plugin.socketServerGranted,
        websocketGranted: plugin.websocketGranted,
        websocketServerGranted: plugin.websocketServerGranted,
        filesystemGranted: plugin.filesystemGranted,
        permissionRequester: (permission) =>
            _requestPermission(plugin, permission),
        onSettingAdded: (spec) => _registerSetting(plugin, spec),
        onPlayerMenuItemAdded: (spec) => _registerPlayerMenuItem(plugin, spec),
        onPageAdded: (spec) => _registerPage(plugin, spec),
        onPageEdited: (spec) => _editPage(plugin, spec),
        pageNavigation: () => isCurrentRuntime() ? pageNavigation : null,
        onPlayerControl: (spec) {
          final revision = runtime.sessionRevision;
          bool active() => isCurrentRuntime() && runtime.sessionRevision == revision;
          return plugin.dataAccess.dispatch(
            spec,
            prompt: (permission) async {
              final granted =
                  await onPermissionRequest?.call(plugin, permission) ?? false;
              return active() && granted;
            },
            persist: () => _saveDataPermissions(plugin),
            isActive: active,
            backend: (request) async {
              if (!plugin.enabled || !_plugins.contains(plugin)) {
                throw const PluginException('Plugin is disabled');
              }
              return onPlayerControl?.call(request);
            },
          );
        },
        onLog: (record) => _logPluginRecord(plugin, record),
        onColors: (spec) {
          if (!plugin.enabled || !_plugins.contains(plugin)) {
            throw const PluginException('Plugin is disabled');
          }
          final apply = onColors;
          if (apply == null) {
            throw const PluginException('Color control is unavailable');
          }
          return apply(spec);
        },
        // The worker is gone and cannot answer again. Rebuilding it is this
        // manager's job: only `_start` restores the gateways, settings, pages
        // and theme the app holds references to.
        onVmCrash: (reason, error, stack) =>
            _onVmCrash(plugin, runtime, reason, error, stack),
      );
      return runtime;
  }

  void _logPluginRecord(InstalledPlugin plugin, Map<String, dynamic> record) {
    final level = record['level']?.toString() ?? 'info';
    AppLog.shared.event('lua.plugin', level, <String, Object?>{
      'plugin': plugin.manifest.id,
      if (record['message'] != null) 'message': record['message'],
      if (record['stack'] is List) 'stack': record['stack'],
      if (record['data'] is Map) 'data': record['data'],
    });
  }

  /// Reads the text resources a plugin ships (JSON tables, notes, JS assets).
  Future<Map<String, String>> _readTextResources(
    Directory directory, {
    Map<String, String>? sources,
  }) async {
    final resources = <String, String>{};
    var total = 0;
    await for (final file in directory.list(recursive: true, followLinks: false)) {
      if (file is! File) continue;
      final name = p
          .relative(file.path, from: directory.path)
          .replaceAll('\\', '/');
      final isLua = name.endsWith('.lua');
      final isResource = isPluginTextResource(name);
      if (!isLua && !isResource) continue;
      total += await file.length();
      if (total > 8 * 1024 * 1024) throw const FormatException();
      final text = await file.readAsString();
      if (isLua) {
        sources?[name] = text;
      } else {
        resources[name] = text;
      }
    }
    return resources;
  }

  Future<void> _start(InstalledPlugin plugin) async {
    _beginNotificationBatch();
    try {
      plugin.settings.clear();
      plugin.playerMenuItems.clear();
      plugin.pages.clear();
      final runtime = await _createRuntime(plugin);
      plugin.dataAccess.resume();
      plugin.runtime = runtime;
      await runtime.start();
      final description = await describePluginRuntime(runtime, plugin.manifest.runtime);
      plugin.console = WasmConsoleSpec.parse(plugin.manifest, description);
      LuaPluginPageEditor.registerDescription(plugin.manifest, description, plugin.pages);
      final skin = await LuaThemeEngine.load(runtime, description);
      plugin.theme = skin?.theme;
      plugin.layout = skin?.layout;
      MediaRequestRules.register(plugin.manifest.id, [
        for (final rule
            in description is Map && description['media'] is List
                ? description['media'] as List
                : const [])
          if (rule is Map) Map<String, dynamic>.from(rule),
      ], permittedDomains: plugin.manifest.domains);
      // A skin-only plugin declares `providers = {}`. Lua encodes an empty table
      // as `{}`, which arrives here as an empty **Map**, not a List — the old
      // `declared is List` check therefore failed and the manifest's `provider`
      // string was promoted into a gateway nobody asked for. Treat an empty map
      // as "no providers" instead of inventing one.
      final declared = description is Map ? description['providers'] : null;
      final bool declaresNoProviders = declared is Map && declared.isEmpty;
      final providers = plugin.manifest.runtime == PluginRuntimeKind.wasm &&
              plugin.manifest.type != PluginType.gateway
          ? const <Map>[]
          : declared is List
          ? declared.whereType<Map>().toList()
          : declaresNoProviders
          ? const <Map>[]
          : [
              {
                'id': plugin.manifest.provider,
                'name': plugin.manifest.name,
                'capabilities': plugin.manifest.capabilities,
                'auth': plugin.manifest.auth,
              },
            ];
      plugin.gateways.clear();
      final identities = <String>{};
      for (final descriptor in providers) {
        final providerId = descriptor['id'] as String? ?? '';
        final name = descriptor['name'] as String? ?? '';
        if (!RegExp(r'^[a-z][a-z0-9_-]{1,39}$').hasMatch(providerId) ||
            providerId == 'local' ||
            name.trim().isEmpty ||
            !identities.add(providerId)) {
          throw const FormatException('Invalid Lua platform description');
        }
        plugin.gateways.add(
          LuaMusicGateway(
            runtime: runtime,
            pluginId: plugin.manifest.id,
            provider: MusicProvider(
              id: providerId,
              name: name,
              experimental: descriptor['experimental'] == true,
            ),
            connectionId: plugin.manifest.id,
            authenticationMethods: Set<String>.from(
              descriptor['auth'] is List
                  ? descriptor['auth'] as List
                  : plugin.manifest.auth,
            ),
            loginHint: descriptor['loginHint'] as String?,
            cookieHint: descriptor['cookieHint'] as String?,
            forgotPasswordUrl: descriptor['forgotPasswordUrl'] as String?,
            declaredCapabilities: MusicCapability.parseAll(
              descriptor['capabilities'],
              fallback: plugin.manifest.capabilities,
            ),
            restrictStreamToWebUrls:
                plugin.manifest.runtime == PluginRuntimeKind.wasm,
          ),
        );
      }
      plugin.error = null;
    } catch (e, st) {
      // Keep Lua's diagnostics; never record Wasm guest data or URLs.
      final wasm = plugin.manifest.runtime == PluginRuntimeKind.wasm;
      AppLog.shared.event(wasm ? 'wasm.plugin' : 'lua.plugin', 'skin-failed', {
        'plugin': plugin.manifest.id,
        'error': wasm ? e.runtimeType.toString() : '$e',
        if (!wasm) 'stack': '$st',
      });
      MediaRequestRules.remove(plugin.manifest.id);
      plugin.dataAccess.suspend();
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.theme = null;
      plugin.layout = null;
      plugin.settings.clear();
      plugin.playerMenuItems.clear();
      plugin.pages.clear();
      plugin.error = '插件启动失败，请检查插件版本或重新导入。';
    } finally {
      _endNotificationBatch();
    }
  }

  /// Starts the recovery for a plugin whose VM died on its own.
  ///
  /// The runtime only reports; the re-registration of gateways, settings,
  /// pages and theme lives here, so the restart goes through [_start] exactly
  /// like enabling a plugin does.
  void _onVmCrash(
    InstalledPlugin plugin,
    LuaPluginRuntime crashed,
    String reason,
    Object? error,
    StackTrace? stack,
  ) {
    final String id = plugin.manifest.id;
    if (_disposed ||
        !plugin.enabled ||
        !_plugins.contains(plugin) ||
        !identical(plugin.runtime, crashed)) {
      return;
    }
    // A crash while the replacement is starting is reported by that start
    // failing; it must not queue a second recovery on top of the first.
    if (!_restarting.add(id)) return;
    _recoveryIdle[id] = Completer<void>();
    AppLog.shared.event('lua.vm', 'recovery-started', <String, Object?>{
      'plugin': id,
      'reason': reason,
      'attempt': restartFailuresFor(id) + 1,
      if (error != null) 'error': '$error',
      if (stack != null) 'stack': '$stack',
    });
    _notify();
    unawaited(_recoverAfterCrash(plugin, reason));
  }

  /// Rebuilds a crashed plugin at most [maximumVmRestartAttempts] times.
  ///
  /// The platform is only *re-synchronized* afterwards, never suspended: a
  /// crashed VM still owns the user's account, queue and selection, so running
  /// the `beforeChange` path here would retire them and drop playback back to
  /// local music for the length of a restart. `afterChange` is enough — it
  /// swaps the gateway object the registry holds for the one the new VM
  /// registers, and prunes a connection the manager no longer provides after a
  /// give-up. Only a user action (enable, permission change, uninstall,
  /// reinstall) still pays the full `beforeChange` cost.
  ///
  /// Nothing here fights the user: a disable, uninstall, reinstall or
  /// permission change bumps the revision and every later step simply stops.
  Future<void> _recoverAfterCrash(InstalledPlugin plugin, String reason) async {
    final String id = plugin.manifest.id;
    final int revision = (_restartRevision[id] ?? 0) + 1;
    _restartRevision[id] = revision;
    bool rebindPlatform = false;
    void log(String event, [Map<String, Object?> fields = const {}]) =>
        AppLog.shared.event('lua.vm', event, <String, Object?>{
          'plugin': id,
          'reason': reason,
          ...fields,
        });
    try {
      if (!_isRestartCandidate(plugin, revision)) return;
      rebindPlatform = true;
      final budget = LuaVmRestartBudget(
        maximumAttempts: maximumVmRestartAttempts,
        retryDelay: vmRestartDelay,
        attempt: () => _restartAttempt(plugin, revision, reason),
        onGiveUp: () {
          plugin.error = '插件自动重启失败，请关闭应用后重新打开。';
          // One notice per failure streak; the shell takes it exactly once.
          _restartNotice ??= id;
          log('restart-exhausted', <String, Object?>{
            'attempts': restartFailuresFor(id),
          });
          _notify();
        },
      );
      final bool restored = await budget.recover();
      log(restored ? 'restart-succeeded' : 'restart-gave-up', <String, Object?>{
        'attempts': restartFailuresFor(id),
      });
    } finally {
      if (rebindPlatform) {
        try {
          await afterChange?.call();
        } catch (error, stack) {
          log('recovery-platform-failed', <String, Object?>{
            'stage': 'after',
            'error': '$error',
            'stack': '$stack',
          });
        }
      }
      _restarting.remove(id);
      final Completer<void>? idle = _recoveryIdle.remove(id);
      if (idle != null && !idle.isCompleted) idle.complete();
      _notify();
    }
  }

  /// One rebuild of a crashed plugin from its installed sources.
  ///
  /// Returns true when the plugin answers again, false when this attempt
  /// failed, and null when the user changed the plugin first — an abandoned
  /// attempt is not a failure and never spends the restart budget.
  Future<bool?> _restartAttempt(
    InstalledPlugin plugin,
    int revision,
    String reason,
  ) {
    final String id = plugin.manifest.id;
    return _serialize<bool?>(() async {
      if (!_isRestartCandidate(plugin, revision)) return null;
      final int attempt = restartFailuresFor(id) + 1;
      final Stopwatch clock = Stopwatch()..start();
      final dead = plugin.runtime;
      // The dead VM is replaced wholesale: its isolate, sockets and timers go
      // with it, and `_start` rebuilds every registration on the new one.
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.theme = null;
      plugin.layout = null;
      MediaRequestRules.remove(id);
      await dead?.shutdown();
      if (!_isRestartCandidate(plugin, revision)) {
        plugin.error = null;
        return null;
      }
      AppLog.shared.event('lua.vm', 'restart-attempt', <String, Object?>{
        'plugin': id,
        'attempt': attempt,
        'reason': reason,
      });
      await _start(plugin);
      final created = plugin.runtime;
      final bool restored = created != null && plugin.error == null;
      AppLog.shared.event(
        'lua.vm',
        restored ? 'restart-ok' : 'restart-failed',
        <String, Object?>{
          'plugin': id,
          'attempt': attempt,
          'elapsed_ms': clock.elapsedMilliseconds,
          if (plugin.error != null && !restored) 'error': plugin.error,
        },
      );
      if (!_isRestartCandidate(plugin, revision)) {
        // The user disabled, removed or replaced the plugin while this restart
        // was starting. Release only the VM this attempt created: whatever the
        // user started afterwards is not ours to stop.
        if (created != null && identical(plugin.runtime, created)) {
          plugin.runtime = null;
          plugin.gateways.clear();
          plugin.theme = null;
          plugin.layout = null;
          await created.shutdown();
        }
        return null;
      }
      if (restored) {
        _restartFailures[id] = 0;
      } else {
        _restartFailures[id] = attempt;
      }
      _notify();
      return restored;
    });
  }

  /// Installs (or replaces) a plugin from a ZIP.
  ///
  /// A restart of the same plugin is invalidated before the swap, so a crash
  /// recovery can never leave a worker running for the version this call
  /// replaces.
  Future<InstalledPlugin> importZip(
    Uint8List bytes, {
    String? expectedId,
    String? expectedVersion,
  }) {
    if (busy) {
      return Future<InstalledPlugin>.error(
        const PluginException('正在处理插件，请稍候。'),
      );
    }
    busy = true;
    _notify();
    return _installPackage(
      bytes,
      expectedId: expectedId,
      expectedVersion: expectedVersion,
    ).whenComplete(() {
      busy = false;
      _notify();
    });
  }

  Future<InstalledPlugin> _installPackage(
    Uint8List bytes, {
    String? expectedId,
    String? expectedVersion,
  }) async {
    Directory? staging;
    try {
      await restore();
      final package = await compute(
        decodePluginPackage,
        bytes,
        debugLabel: 'lua-plugin-package',
      );
      final manifest = package.manifest;
      if (expectedId != null && manifest.id != expectedId ||
          expectedVersion != null && manifest.version != expectedVersion) {
        throw const FormatException('插件包与市场信息不一致，请刷新插件源后重试。');
      }
      final base = (await root).absolute;
      staging = await Directory(
        p.join(base.path, '.staging-${DateTime.now().microsecondsSinceEpoch}'),
      ).create();
      for (final file in package.files.entries) {
        final destination = File(
          p.join(staging.path, file.key.replaceAll('/', p.separator)),
        );
        await destination.parent.create(recursive: true);
        await destination.writeAsBytes(file.value);
      }
      // Compile and initialize before touching the installed version or its data.
      final probePages = <LuaPluginPage>[];
      Future<Object?> probeSetting(Map<String, dynamic> spec) async =>
          LuaPluginSetting.fromSpec(
            pluginId: manifest.id,
            pluginName: manifest.name,
            spec: spec,
          ).value;
      Future<Object?> probeMenu(Map<String, dynamic> spec) async {
        LuaPlayerMenuItem.fromSpec(
          pluginId: manifest.id,
          pluginName: manifest.name,
          spec: spec,
        );
        return true;
      }

      Future<Object?> probePage(Map<String, dynamic> spec) async {
        LuaPluginPageEditor.register(
          probePages,
          LuaPluginPage.fromSpec(
            pluginId: manifest.id,
            pluginName: manifest.name,
            spec: spec,
          ),
        );
        return true;
      }

      Future<Object?> probePageEdit(Map<String, dynamic> spec) async =>
          LuaPluginPageEditor.apply(
            pages: probePages,
            pluginId: manifest.id,
            pluginName: manifest.name,
            spec: spec,
          );
      final String probeData = p.join(staging.path, '.probe-data');
      final PluginRuntime probe = manifest.runtime == PluginRuntimeKind.wasm
          ? WasmPluginRuntime(
              moduleBytes: package.files[manifest.entry]!,
              hostBridge: LuaPluginHostBridge(
                manifest: manifest,
                resources: package.resources,
                dataDirectory: probeData,
                onSettingAdded: probeSetting,
                onPlayerMenuItemAdded: probeMenu,
                onPageAdded: probePage,
                onPageEdited: probePageEdit,
              ),
            )
          : LuaPluginRuntime(
        manifest: manifest,
        sources: package.sources,
        resources: package.resources,
        dataDirectory: probeData,
        onSettingAdded: probeSetting,
        onPlayerMenuItemAdded: probeMenu,
        onPageAdded: probePage,
        onPageEdited: probePageEdit,
      );
      await probePluginRuntime(probe, manifest.runtime, manifest: manifest);
      // Only a validated replacement can interrupt recovery of the old VM.
      _invalidateRestart(manifest.id);
      _restartFailures.remove(manifest.id);
      await _awaitRecovery(manifest.id);
      final previous = _plugins
          .where((v) => v.manifest.id == manifest.id)
          .firstOrNull;
      final enabled = previous?.enabled ?? true;
      final installed = Directory(p.join(base.path, manifest.id));
      final backup = Directory(p.join(base.path, '.backup-${manifest.id}'));
      if (await backup.exists()) await backup.delete(recursive: true);
      previous?.dataAccess.suspend();
      try {
        await beforeChange?.call(manifest.id);
      } catch (_) {
        if (previous?.runtime != null) previous!.dataAccess.resume();
        rethrow;
      }
      await previous?.runtime?.shutdown();
      previous?.runtime = null;
      MediaRequestRules.remove(manifest.id);
      var backedUp = false;
      var swapped = false;
      try {
        if (await installed.exists()) {
          await installed.rename(backup.path);
          backedUp = true;
        }
        await staging.rename(installed.path);
        staging = null;
        swapped = true;
        if (!enabled) {
          await File(p.join(installed.path, '.disabled')).writeAsString('');
        }
        final plugin = InstalledPlugin(manifest, enabled: enabled);
        if (previous != null) {
          plugin.settingValues.addAll(previous.settingValues);
        } else {
          await _loadSettingValues(plugin);
        }
        _plugins.removeWhere((v) => v.manifest.id == manifest.id);
        _plugins.add(plugin);
        if (enabled) {
          await _start(plugin);
          if (plugin.error != null) {
            throw const PluginException('新插件无法启动，已保留旧版本。');
          }
        }
        await afterChange?.call();
        if (await backup.exists()) await backup.delete(recursive: true);
        return plugin;
      } catch (_) {
        await _plugins
            .where((v) => v.manifest.id == manifest.id)
            .firstOrNull
            ?.runtime
            ?.shutdown();
        MediaRequestRules.remove(manifest.id);
        _plugins.removeWhere((v) => v.manifest.id == manifest.id);
        if (swapped) await installed.delete(recursive: true);
        if (backedUp) await backup.rename(installed.path);
        if (previous != null) {
          _plugins.removeWhere((v) => v.manifest.id == manifest.id);
          _plugins.add(previous);
          if (previous.enabled) await _start(previous);
        }
        await afterChange?.call();
        rethrow;
      }
    } finally {
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
      }
    }
  }

  Future<void> setEnabled(String id, bool enabled) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    // The user owns this plugin now: stop a restart of the crashed VM and give
    // it a fresh restart budget for the next crash.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    _beginNotificationBatch();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      MediaRequestRules.remove(plugin.manifest.id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.enabled = enabled;
      final marker = File(p.join((await root).path, id, '.disabled'));
      if (enabled) {
        if (await marker.exists()) await marker.delete();
        await _start(plugin);
      } else {
        await marker.writeAsString('');
        plugin.error = null;
      }
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
      _endNotificationBatch();
    }
  }

  Future<void> setWebsocketPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    plugin.manifest.checkHostGrant(granted);
    if (plugin.websocketGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.websocketGranted = granted;
      final marker = File(p.join((await root).path, id, '.websocket-enabled'));
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> setWebsocketServerPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    plugin.manifest.checkHostGrant(granted);
    if (plugin.websocketServerGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.websocketServerGranted = granted;
      final marker = File(
        p.join((await root).path, id, '.websocket-server-enabled'),
      );
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> setNetworkPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    if (plugin.manifest.domains.isEmpty) plugin.manifest.checkHostGrant(granted);
    if (plugin.networkGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.networkGranted = granted;
      final marker = File(p.join((await root).path, id, '.network-enabled'));
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> setFilesystemPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    plugin.manifest.checkHostGrant(granted);
    if (plugin.filesystemGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.filesystemGranted = granted;
      final marker = File(p.join((await root).path, id, '.filesystem-enabled'));
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> setSocketPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    plugin.manifest.checkHostGrant(granted);
    if (plugin.socketGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.socketGranted = granted;
      final marker = File(p.join((await root).path, id, '.socket-enabled'));
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> setSocketServerPermission(String id, bool granted) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    plugin.manifest.checkHostGrant(granted);
    if (plugin.socketServerGranted == granted) return;
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      await plugin.runtime?.shutdown();
      plugin.runtime = null;
      plugin.gateways.clear();
      plugin.socketServerGranted = granted;
      final marker = File(
        p.join((await root).path, id, '.socket-server-enabled'),
      );
      if (granted) {
        await marker.writeAsString('');
      } else if (await marker.exists()) {
        await marker.delete();
      }
      if (plugin.enabled) await _start(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> uninstall(String id) async {
    if (busy) throw const PluginException('正在处理插件，请稍候。');
    final plugin = _plugins.firstWhere((v) => v.manifest.id == id);
    // A user action owns the plugin: no restart may overwrite it, and any VM
    // this call starts begins with a full restart budget.
    _invalidateRestart(id);
    _restartFailures.remove(id);
    busy = true;
    _notify();
    try {
      await _awaitRecovery(id);
      plugin.dataAccess.suspend();
      await beforeChange?.call(id);
      MediaRequestRules.remove(plugin.manifest.id);
      await plugin.runtime?.shutdown();
      plugin.gateways.clear();
      final base = (await root).absolute.path;
      final directory = Directory(p.join(base, plugin.manifest.id));
      if (p.dirname(directory.absolute.path) != base) {
        throw const FormatException();
      }
      if (await directory.exists()) await directory.delete(recursive: true);
      // Credentials and storage written by the plugin live beside the plugin
      // directory, not inside it. Uninstalling used to leave session cookies in
      // plaintext, and reinstalling the same id brought them back.
      final dataParent = Directory(p.join(p.dirname(base), 'lua_plugin_data'));
      final data = Directory(p.join(dataParent.path, plugin.manifest.id));
      if (data.absolute.parent.path != dataParent.absolute.path) {
        throw const FormatException();
      }
      if (await data.exists()) await data.delete(recursive: true);
      final backup = Directory(p.join(base, '.backup-${plugin.manifest.id}'));
      if (p.dirname(backup.absolute.path) == base && await backup.exists()) {
        await backup.delete(recursive: true);
      }
      _plugins.remove(plugin);
      await afterChange?.call();
    } finally {
      busy = false;
      _notify();
    }
  }

  int _notificationBatchDepth = 0;
  bool _notificationPending = false;

  void _beginNotificationBatch() => _notificationBatchDepth++;

  void _endNotificationBatch() {
    if (_notificationBatchDepth == 0) return;
    _notificationBatchDepth--;
    if (_notificationBatchDepth == 0 && _notificationPending) {
      _notificationPending = false;
      _notifyNow();
    }
  }

  void _notify() {
    if (_notificationBatchDepth > 0) {
      _notificationPending = true;
      return;
    }
    _notifyNow();
  }

  void _notifyNow() {
    if (!_disposed) notifyListeners();
  }

  /// Completes once every installed plugin has released its worker.
  ///
  /// Paired with [dispose], which cannot await: a caller that needs the plugins
  /// fully stopped - a test, or a rebind of the same listen port - awaits this
  /// instead of sleeping.
  Future<void> get shutdownSettled => Future.wait<void>(<Future<void>>[
    for (final plugin in _plugins)
      plugin.runtime?.settled ?? Future<void>.value(),
  ]);

  @override
  void dispose() {
    _disposed = true;
    // A recovery still awaiting a start must not rebuild a VM after shutdown.
    _restartRevision.clear();
    _restarting.clear();
    for (final idle in _recoveryIdle.values) {
      if (!idle.isCompleted) idle.complete();
    }
    _recoveryIdle.clear();
    for (final plugin in _plugins) {
      MediaRequestRules.remove(plugin.manifest.id);
      plugin.dataAccess.suspend();
      plugin.runtime?.close();
    }
    super.dispose();
  }
}
