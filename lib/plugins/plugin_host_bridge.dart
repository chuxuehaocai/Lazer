import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'plugin_endpoint.dart';
import 'lua_plugin_runtime.dart';
import 'plugin_manifest.dart';

/// Host side of a Wasm plugin's `lazer.host_call` import.
///
/// The bridge answers with a UTF-8 JSON envelope so a guest never has to parse
/// an exception: `{"ok":true,"value":...}` or
/// `{"ok":false,"error":{"code":"...","message":"..."}}`.
abstract interface class PluginHostBridge {
  Future<void> start();

  Future<Uint8List> call(String operation, Uint8List args);

  Future<void> shutdown();
}

/// A host bridge that runs the real Lua `host.*` table.
///
/// A tiny generated Lua entry forwards every call to `host[operation]`, so a
/// Wasm plugin reaches exactly the same implementation — HTTP client, storage
/// file format, crypto, DRM, permission checks, settings/pages/menus and the
/// player/data callbacks — that a Lua plugin uses. Nothing is reimplemented.
final class LuaPluginHostBridge implements PluginHostBridge {
  LuaPluginHostBridge({
    required PluginManifest manifest,
    required this.resources,
    required this.dataDirectory,
    int instructionLimit = 250000,
    bool networkGranted = false,
    bool socketGranted = false,
    bool socketServerGranted = false,
    bool websocketGranted = false,
    bool websocketServerGranted = false,
    bool filesystemGranted = false,
    Future<bool> Function(String permission)? permissionRequester,
    Future<Object?> Function(Map<String, dynamic> spec)? onSettingAdded,
    Future<Object?> Function(Map<String, dynamic> spec)? onPlayerMenuItemAdded,
    Future<Object?> Function(Map<String, dynamic> spec)? onPageAdded,
    Future<Object?> Function(Map<String, dynamic> spec)? onPageEdited,
    Future<Object?> Function(Map<String, dynamic> spec)? onPlayerControl,
    Future<Object?> Function(Map<String, dynamic> spec)? onColors,
    void Function(Map<String, dynamic> record)? onLog,
  }) : _manifest = manifest,
       _onPageAdded = onPageAdded,
       _endpoint = manifest.userEndpoints && permissionRequester != null
           ? PluginEndpoint(permissionRequester) : null,
       _runtime = LuaPluginRuntime(
         manifest: _bridgeManifest(manifest),
         sources: <String, String>{_entry: _forwarder},
         resources: resources,
         dataDirectory: dataDirectory,
         instructionLimit: instructionLimit,
         networkGranted: networkGranted,
         socketGranted: socketGranted,
         socketServerGranted: socketServerGranted,
         websocketGranted: websocketGranted,
         websocketServerGranted: websocketServerGranted,
         filesystemGranted: filesystemGranted,
         permissionRequester: permissionRequester,
         onSettingAdded: onSettingAdded,
         onPlayerMenuItemAdded: onPlayerMenuItemAdded,
         onPageAdded: onPageAdded,
         onPageEdited: onPageEdited,
         onPlayerControl: onPlayerControl,
         onColors: onColors,
         onLog: onLog,
       );

  static const String _entry = 'main.__host_bridge__.lua';
  static const String _forwarder = r'''
return { call = function(operation, args)
  -- Lua exposes pages as a callable namespace. Keep the v1 list operation.
  if operation == "pages" then return host.pages() end
  local handler = host[operation]
  if type(handler) ~= "function" then
    error("unknown host function: " .. tostring(operation), 0)
  end
  local a = args or {}
  if operation == "log" then
    return handler(a.level or "info", a.message or "", a.data)
  elseif operation == "request_permission" then
    return handler(a.scope or a.value)
  elseif operation == "random_hex" then
    return handler(a.count or a.value)
  elseif operation == "sleep" then
    return handler(a.milliseconds or a.value)
  elseif operation == "storage_set" then
    return handler(a.key, a.value)
  elseif operation == "storage_get" then
    return handler(a.key)
  elseif operation == "storage_keys" or operation == "storage_clear"
      or operation == "resource_keys" then
    return handler()
  elseif operation == "resource" or operation == "read_resource" then
    return handler(a.path or a.key or a.value)
  elseif operation == "url_encode" or operation == "url_decode"
      or operation == "cookie_compact" then
    return handler(a.value or a.text)
  elseif operation == "cookie_field" then
    return handler(a.text, a.name)
  elseif operation == "json_decode" then
    return handler(a.value or a.text)
  end
  return handler(a)
end }
''';

  final Future<Object?> Function(Map<String, dynamic>)? _onPageAdded;
  final PluginEndpoint? _endpoint;
  final PluginManifest _manifest;

  /// Only render artwork from the plugin's declared HTTPS domains, without
  /// session cookies, through the declared network permission.
  Future<Uint8List?> posterImage(String url) async {
    final uri = Uri.tryParse(url);
    final endpoint = _endpoint;
    if (endpoint == null || uri == null) return null;
    return endpoint.thumbnail(_manifest, uri);
  }

  bool get supportsUserEndpoints => _endpoint != null;
  final LuaPluginRuntime _runtime;
  final Map<String, String> resources;
  final String dataDirectory;

  /// The Wasm plugin's manifest is reused for its id, name and permissions,
  /// but the bridge VM must not register a second gateway or skin: it only
  /// answers host calls. Lua's own manifest validation still applies.
  static PluginManifest _bridgeManifest(PluginManifest source) =>
      PluginManifest.fromJson(<String, dynamic>{
        ...source.toJson(),
        'runtime': 'lua',
        'consoleImage': null,
        'entry': _entry,
        'type': 'other',
        'provider': '',
        'capabilities': <String>[],
        'auth': <String>[],
      });

  @override
  Future<void> start() => _runtime.start();

  @override
  Future<void> shutdown() async {
    _endpoint?.close();
    await _runtime.shutdown();
  }

  @override
  Future<Uint8List> call(String operation, Uint8List args) async {
    try {
      final decoded = jsonDecode(utf8.decode(args, allowMalformed: false));
      if (operation == 'add_page' && _onPageAdded != null && decoded is Map<String, dynamic>) {
        return _envelope({'ok': true, 'value': await _onPageAdded(decoded)});
      }
      if (operation == 'endpoint_http') {
        final endpoint = _endpoint;
        if (endpoint == null || decoded is! Map<String, dynamic>) {
          throw const PluginException('Endpoint permission unavailable');
        }
        return _envelope({'ok': true, 'value': await endpoint.send(decoded)});
      }
      final value = await _runtime.invoke(
        operation,
        decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{},
      );
      return _envelope(<String, Object?>{'ok': true, 'value': value});
    } on FormatException {
      return _envelope(<String, Object?>{
        'ok': false,
        'error': <String, Object?>{'code': 'invalid_argument', 'message': 'Host call arguments must be JSON.'},
      });
    } on PluginException catch (error) {
      return _envelope(<String, Object?>{
        'ok': false,
        'error': <String, Object?>{'code': 'plugin_error', 'message': _bounded(error.message)},
      });
    } catch (_) {
      return _envelope(<String, Object?>{
        'ok': false,
        'error': <String, Object?>{'code': 'host_error', 'message': 'Host operation failed.'},
      });
    }
  }

  static Uint8List _envelope(Map<String, Object?> value) {
    final encoded = utf8.encode(jsonEncode(value));
    // Keep the guest-facing contract inside the same message budget as the
    // plugin protocol; oversize host data is an error, not a truncated value.
    if (encoded.length > 256 * 1024) {
      return Uint8List.fromList(
        utf8.encode(
          '{"ok":false,"error":{"code":"too_large","message":"Host result exceeds 256 KiB."}}',
        ),
      );
    }
    return Uint8List.fromList(encoded);
  }

  static String _bounded(String value) =>
      value.length > 300 ? '${value.substring(0, 300)}…' : value;
}
