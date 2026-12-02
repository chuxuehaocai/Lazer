// i18n:data — runtime error messages are interface keys shown by the plugin UI
// through `context.tr`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:pointycastle/export.dart' as pc;
import 'package:lua_dardo_plus/lua.dart';
import 'package:path/path.dart' as p;

import 'plugin_manifest.dart';
import 'plugin_runtime.dart';
import 'plugin_colors.dart';
import 'plugin_event_scheduler.dart';
import 'plugin_data_access.dart' show pluginFrontendLua;
import 'plugin_sockets_io.dart';
import 'plugin_websockets_io.dart';
import 'drm_host_api.dart';
import 'lua_console_evaluator.dart';
import 'lua_host_pages.dart';
import 'plugin_page_navigation.dart';
import 'lua_vm_probe.dart';
import 'lua_dev_modules.dart';
import 'lua_debug_clock.dart';
import 'lua_vm_debugger.dart';
import '../diagnostics/app_log.dart';
import '../utils/system_http.dart';
import '../state/ui_preferences.dart';

const _pluginFileMaxBytes = 4 * 1024 * 1024;
const _pluginFilesMaxBytes = 16 * 1024 * 1024;
const _pluginFilesMaxEntries = 2048;

/// Each VM has its own isolate, session, serial call queue and time budget.
/// No executable, dynamic library, JIT or platform-specific Lua installation.
class LuaPluginRuntime implements PluginRuntime {
  LuaPluginRuntime({
    required this.manifest,
    required this.sources,
    this.resources = const <String, String>{},
    required this.dataDirectory,
    this.developmentPreview = false,
    this.timeout = const Duration(seconds: 40),
    this.instructionLimit = kLuaVmInstructionLimitDefault,
    this.httpHandler,
    bool? networkGranted,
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
  }) : networkGranted = networkGranted ?? false;
  final PluginManifest manifest;
  final Map<String, String> sources;

  /// Read-only text files shipped in the plugin package.
  final Map<String, String> resources;
  final String dataDirectory;
  final bool developmentPreview;
  final Duration timeout;
  int instructionLimit;

  /// Optional transport for deterministic HTTP integration tests. The worker
  /// still validates every URL against the manifest before reaching it. The
  /// presence of this callback does not grant network permission.
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>)?
  httpHandler;
  bool networkGranted;
  bool socketGranted;
  bool socketServerGranted;
  bool websocketGranted;
  bool websocketServerGranted;
  bool filesystemGranted;
  final Future<bool> Function(String permission)? permissionRequester;
  final Future<Object?> Function(Map<String, dynamic> spec)? onSettingAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)?
  onPlayerMenuItemAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPageAdded;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPageEdited;
  final PluginPageNavigation? Function()? pageNavigation;
  final Future<Object?> Function(Map<String, dynamic> spec)? onPlayerControl;

  /// Reads or applies the app's accent palette for this plugin.
  ///
  /// The worker refuses a call the manifest did not declare before it becomes a
  /// request, so this callback only ever sees an authorised palette change.
  final Future<Object?> Function(Map<String, dynamic> spec)? onColors;
  final void Function(Map<String, dynamic> record)? onLog;

  /// Reports a VM that died on its own so its owner can rebuild it.
  ///
  /// An isolate error, an isolate that exits without being asked, and an
  /// exhausted instruction budget all leave this object unusable. The runtime
  /// only reports: restarting means re-registering the plugin's gateways,
  /// settings, pages and theme, which the owner already knows how to do from
  /// its own start path. `reason` is `isolate-error`, `isolate-exit`,
  /// `timeout`, `instruction-budget` or `debug`.
  void Function(String reason, Object? error, StackTrace? stack)? onVmCrash;
  late final _scheduler = PluginEventScheduler(
    (event, args) => invoke(event, args),
  );
  Isolate? _isolate;
  ReceivePort? _port;
  SendPort? _commands;
  Future<void>? _starting;
  Future<void> _calls = Future.value();
  final Map<int, Completer<Object?>> _pending = {};

  /// The wall-clock guard for each in-flight call.
  ///
  /// `Future.timeout` cannot be used: it owns a timer of its own that only dies
  /// when the future settles, and `close()` cannot await its teardown. A call
  /// still in flight when the plugin is disabled therefore left a 40 s timer
  /// running past disposal, which is both a leak and - in widget tests - an
  /// "A Timer is still pending even after the widget tree was disposed" failure.
  /// Holding the timer here lets teardown cancel it synchronously.
  final Map<int, LuaDebugClock> _guards = {};
  final debugPause = ValueNotifier<Map<String, dynamic>?>(null);

  Future<Map<String, dynamic>> debugControl(
    String action, [
    Map<String, dynamic> args = const {},
  ]) async {
    await start();
    if (_closed || _commands == null) throw StateError('Closed Lua VM');
    final id = ++_serial;
    final result = _pending[id] = Completer<Object?>();
    try {
      _commands!.send({'id': id, 'debug': action, 'args': args});
      return Map<String, dynamic>.from(
        await result.future.timeout(timeout) as Map,
      );
    } finally {
      _pending.remove(id);
    }
  }

  /// The startup handshake, so teardown can settle a VM that never signalled
  /// ready instead of leaving its guard to expire on its own.
  Completer<void>? _ready;
  int _serial = 0;

  /// Whether the current VM is unusable. Cleared by [_reset], which is how a
  /// timed-out VM comes back: a slow operation used to kill the plugin for the
  /// rest of the session, so one hiccup meant every later stream, lyric and
  /// cover request failed with "插件已停止".
  bool _closed = false;

  /// Whether the plugin was shut down on purpose (disabled, removed, or built
  /// from sources that cannot start). A reset never sets this.
  bool _disposed = false;
  bool get acceptsCalls => !_disposed && !_closed;
  int sessionRevision = 0;

  /// Whether the worker finished its startup handshake.
  ///
  /// A failure before the handshake belongs to [start] and is reported as a
  /// startup error; only a VM that had been answering can crash.
  bool _live = false;

  /// Whether the current VM died on its own instead of being shut down.
  bool get crashed => _crashed;
  bool _crashed = false;

  /// Marks the VM unusable and, once, tells the owner that it crashed.
  ///
  /// The worker is abandoned synchronously: a VM stuck in an instruction loop
  /// still owns a live isolate, and waiting for its 'close' handshake would
  /// keep a spinning worker alive for the whole shutdown budget.
  void _failVm(String reason, Object? error, StackTrace? stack) {
    if (_disposed || _closed) return;
    _closed = true;
    _crashed = true;
    final bool report = _live && onVmCrash != null;
    _live = false;
    AppLog.shared.event('lua.vm', 'crash', <String, Object?>{
      'plugin': manifest.id,
      'reason': reason,
      if (error != null) 'error': '$error',
      if (stack != null) 'stack': '$stack',
      'reported': report,
    });
    _releasePending(const PluginException('插件已崩溃，正在自动重启。'));
    _abandon();
    if (!report) return;
    // Deferred: the caller is this runtime's own port listener, and a restart
    // rebuilds this object behind its back.
    final void Function(String, Object?, StackTrace?)? notify = onVmCrash;
    unawaited(Future<void>.microtask(() => notify?.call(reason, error, stack)));
  }

  /// Releases the worker without the polite shutdown handshake.
  void _abandon() {
    sessionRevision++;
    _scheduler.cancelAll();
    _starting = null;
    final isolate = _isolate;
    final port = _port;
    _isolate = null;
    _commands = null;
    _port = null;
    isolate?.kill(priority: Isolate.immediate);
    // Drop the listener so a late reply from the dead worker can never be read
    // as an answer on the replacement VM.
    port?.close();
  }

  /// Reproduces a worker crash: the VM is abandoned and the owner sees the
  /// same signal an isolate error sends.
  @visibleForTesting
  void debugSimulateCrash([String reason = 'debug']) =>
      _failVm(reason, 'simulated VM crash', StackTrace.current);

  /// Writes one failed host call (HTTP, permission, extension, plugin log).
  void _logHostFailure(String call, Object error, StackTrace stack) {
    AppLog.shared.event('lua.vm', 'host_failed', <String, Object?>{
      'plugin': manifest.id,
      'host': call,
      'error': '$error',
      'stack': '$stack',
    });
  }

  /// Starts the clock for one call; the caller must [Timer.cancel] it.
  void _armGuard(int id, Completer<Object?> result, Duration budget) {
    final guard = LuaDebugClock(debugPause, budget, () {
      _guards.remove(id);
      if (result.isCompleted) return;
      result.completeError(
        TimeoutException('the plugin did not answer in time', budget),
      );
    });
    _guards[id] = guard;
  }

  void _disarmGuard(int id) {
    _guards.remove(id)?.cancel();
  }

  /// Fails every in-flight call and cancels its guard, synchronously.
  ///
  /// Synchronous on purpose: [close] cannot await, and anything still pending
  /// when this returns is a timer the object no longer owns.
  void _releasePending(Object error) {
    for (final guard in _guards.values) {
      guard.cancel();
    }
    _guards.clear();
    debugPause.value = null;
    for (final pending in _pending.values) {
      if (!pending.isCompleted) pending.completeError(error);
    }
    _pending.clear();
    final ready = _ready;
    _ready = null;
    if (ready != null && !ready.isCompleted) ready.completeError(error);
  }

  @override
  Future<void> start() {
    if (_disposed) {
      return Future<void>.error(const PluginException('插件已停止，请重新启用。'));
    }
    return _starting ??= _start();
  }

  Future<void> _start() async {
    if (_disposed || _closed) throw const PluginException('插件已停止。');
    _crashed = false;
    final clock = Stopwatch()..start();
    AppLog.shared.event('lua', 'starting', {'plugin': manifest.id});
    AppLog.shared.event('lua.vm', 'start', <String, Object?>{
      'plugin': manifest.id,
      'instruction_limit': instructionLimit,
      'timeout_ms': timeout.inMilliseconds,
      'entry': manifest.entry,
    });
    final ready = _ready = Completer<void>();
    final port = _port = ReceivePort();
    port.listen((dynamic message) async {
      if (message is SendPort) {
        _commands = message;
        if (!ready.isCompleted) ready.complete();
      } else if (message is Map && message.containsKey('debugPause')) {
        debugPause.value = message['debugPause'] as Map<String, dynamic>?;
      } else if (message is Map && message['hostHttp'] is Map) {
        final reply = message['reply'] as SendPort;
        try {
          final value = await httpHandler!(
            Map<String, dynamic>.from(message['hostHttp'] as Map),
          );
          reply.send({'value': value});
        } catch (error, stack) {
          _logHostFailure('http', error, stack);
          reply.send({'error': true});
        }
      } else if (message is Map && message['hostPermission'] is String) {
        final reply = message['reply'] as SendPort;
        try {
          final granted = permissionRequester == null
              ? false
              : await permissionRequester!(message['hostPermission'] as String);
          if (granted) _grantPermission(message['hostPermission'] as String);
          reply.send({'value': granted});
        } catch (error, stack) {
          _logHostFailure('permission', error, stack);
          reply.send({'error': true});
        }
      } else if (message is Map && message['hostExtension'] is String) {
        final reply = message['reply'] as SendPort;
        try {
          final spec = Map<String, dynamic>.from(
            message['spec'] as Map? ?? const <String, dynamic>{},
          );
          if (_closed) throw const FormatException('Plugin is closed');
          final value = switch (message['hostExtension']) {
            'timer' => _scheduler.configure(spec),
            'setting' =>
              onSettingAdded == null
                  ? throw const FormatException(
                      'Plugin settings are unavailable',
                    )
                  : await onSettingAdded!(spec),
            'playerMenu' =>
              onPlayerMenuItemAdded == null
                  ? throw const FormatException(
                      'Plugin player menu is unavailable',
                    )
                  : await onPlayerMenuItemAdded!(spec),
            'page' =>
              onPageAdded == null
                  ? throw const FormatException('Plugin pages are unavailable')
                  : await onPageAdded!(spec),
            'pageEdit' =>
              onPageEdited == null
                  ? throw const FormatException('Plugin pages are unavailable')
                  : await onPageEdited!(spec),
            'pageNavigation' => await dispatchLuaPageNavigation(
              pageNavigation?.call(),
              spec,
            ),
            'playerControl' =>
              onPlayerControl == null
                  ? throw const FormatException('Player control is unavailable')
                  : await onPlayerControl!(spec),
            'colors' =>
              onColors == null
                  ? throw const FormatException('Color control is unavailable')
                  : await onColors!(spec),
            _ => throw const FormatException('Unknown plugin extension'),
          };
          reply.send({'value': value});
        } catch (error, stack) {
          _logHostFailure('${message['hostExtension']}', error, stack);
          reply.send({'error': true});
        }
      } else if (message is Map && message['hostLog'] is Map) {
        try {
          onLog?.call(Map<String, dynamic>.from(message['hostLog'] as Map));
        } catch (error, stack) {
          _logHostFailure('log', error, stack);
        }
      } else if (message is Map && message['startupError'] != null) {
        // The isolate already reduced the failure to a one-line description.
        // Keep it in the log: "check the Lua source" without the message the
        // interpreter produced leaves the reader with nothing to check. The
        // exception below stays the translated key the UI already carries.
        AppLog.shared.event('lua', 'startup_error', <String, Object?>{
          'plugin': manifest.id,
          'error': '${message['startupError']}',
          if (message['startupStack'] != null)
            'stack': '${message['startupStack']}',
        });
        if (!ready.isCompleted) {
          ready.completeError(
            developmentPreview
                ? PluginException(
                    _boundedDetail('${message['startupError']}', 1500),
                  )
                : const PluginException('插件启动失败，请检查 Lua 源码。'),
          );
        }
        close();
      } else if (message is List) {
        // `Isolate.spawn(onError:)` forwards [error, stackTrace] as one list.
        final Object? error = message.isEmpty ? null : message.first;
        final Object? stack = message.length > 1 ? message[1] : null;
        _failVm(
          'isolate-error',
          error,
          stack is StackTrace ? stack : StackTrace.fromString('$stack'),
        );
      } else if (message == null) {
        // `onExit`: the worker went away without being asked. Something closed
        // or terminated its interpreter, so treat it like a crash instead of
        // leaving a dead VM to answer every later call with a timeout.
        _failVm('isolate-exit', null, null);
      } else if (message is Map) {
        final waiter = _pending.remove(message['id']);
        if (message['error'] == true) {
          final detail = message['detail'] as String? ?? '插件请求失败。';
          if (message['luaStack'] case final List frames
              when frames.isNotEmpty) {
            AppLog.shared.event('lua.vm', 'exception', {
              'plugin': manifest.id,
              'request': message['id'],
              'frames': frames,
            });
          }
          // Interactive chunks carry the frames they died in; plugin
          // operations never do.
          final traceback = message['stack'] as String?;
          waiter?.completeError(
            PluginException(
              traceback == null ? detail : '$detail\n$traceback',
              code: message['code'] as int?,
            ),
          );
        } else {
          waiter?.complete(message['value']);
        }
      } else {
        if (!ready.isCompleted) {
          ready.completeError(const PluginException('插件启动失败。'));
        }
        close();
      }
    });
    try {
      final isolate = await Isolate.spawn(
        _runPlugin,
        {
          'port': port.sendPort,
          'manifest': manifest.toJson(),
          'sources': sources,
          'resources': resources,
          'data': dataDirectory,
          'developmentPreview': developmentPreview,
          'instructionLimit': instructionLimit,
          'externalHttp': httpHandler != null,
          'networkGranted': networkGranted,
          'socketGranted': socketGranted,
          'socketServerGranted': socketServerGranted,
          'websocketGranted': websocketGranted,
          'websocketServerGranted': websocketServerGranted,
          'filesystemGranted': filesystemGranted,
          'permissionRequester': permissionRequester != null,
          'uiExtensions': true,
          'logging': onLog != null,
          'proxyMode': SystemHttpProxy.currentMode.name,
          'proxyEndpoint': SystemHttpProxy.customEndpoint,
          'cachedSystemRules': SystemHttpProxy.cachedSystemRules,
        },
        onError: port.sendPort,
        onExit: port.sendPort,
      );
      if (_disposed || !identical(_port, port)) {
        // A reset or a close replaced this VM while it was spawning.
        isolate.kill(priority: Isolate.immediate);
        return;
      }
      _isolate = isolate;
      // Cancellable, not `Future.timeout`: teardown settles this completer, and a
      // timer this object does not own would outlive the plugin.
      final guard = Timer(timeout, () {
        if (!ready.isCompleted) {
          ready.completeError(
            TimeoutException('the plugin VM did not start in time', timeout),
          );
        }
      });
      try {
        await ready.future;
      } finally {
        guard.cancel();
        if (identical(_ready, ready)) _ready = null;
      }
      _live = true;
      AppLog.shared.event('lua', 'started', {'plugin': manifest.id});
      AppLog.shared.event('lua.vm', 'ready', <String, Object?>{
        'plugin': manifest.id,
        'elapsed_ms': clock.elapsedMilliseconds,
        'revision': sessionRevision,
      });
    } catch (error, stack) {
      AppLog.shared.event('lua', 'startup_failed', {'plugin': manifest.id});
      AppLog.shared.event('lua.vm', 'start-failed', <String, Object?>{
        'plugin': manifest.id,
        'elapsed_ms': clock.elapsedMilliseconds,
        'error': '$error',
        'stack': '$stack',
      });
      close();
      rethrow;
    }
  }

  void _grantPermission(String permission) {
    switch (permission) {
      case 'network':
        networkGranted = true;
      case 'socket':
        socketGranted = true;
      case 'socketServer':
        socketServerGranted = true;
      case 'websocket':
        websocketGranted = true;
      case 'websocketServer':
        websocketServerGranted = true;
      case 'filesystem':
        filesystemGranted = true;
    }
  }

  void updateProxy({required ProxyMode mode, String? endpoint}) {
    _commands?.send({
      'action': 'setProxy',
      'mode': mode.name,
      'endpoint': endpoint,
    });
  }

  void setInstructionLimit(int value) {
    instructionLimit = normalizeLuaVmInstructionLimit(value);
    _commands?.send({
      'action': 'setInstructionLimit',
      'value': instructionLimit,
    });
  }

  /// Runs one plugin operation on the serialized VM queue.
  ///
  /// [budget] overrides the plugin-wide timeout for this call. The queue is
  /// shared by everything the plugin does for the app, so a slow non-essential
  /// call (a scrobble upload, a lyric fetch) must be bounded more tightly than a
  /// track resolve — otherwise it holds the lane every later resolve needs.
  @override
  Future<Object?> invoke(
    String operation, [
    Map<String, dynamic> args = const {},
    Duration? budget,
  ]) {
    final result = Completer<Object?>();
    _calls = _calls.then((_) async {
      try {
        result.complete(await _invoke(operation, args, budget));
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<Object?> _invoke(
    String operation,
    Map<String, dynamic> args,
    Duration? budget,
  ) async {
    await start();
    if (_closed) throw const PluginException('插件已停止，请重新启用。');
    final id = ++_serial;
    final clock = Stopwatch()..start();
    if (operation != 'timer') {
      AppLog.shared.event('lua', 'call', {
        'plugin': manifest.id,
        'operation': operation,
        'request': id,
      });
    }
    final result = Completer<Object?>();
    _pending[id] = result;
    _armGuard(id, result, budget ?? timeout);
    _commands!.send({'id': id, 'operation': operation, 'args': args});
    try {
      final value = await result.future;
      _disarmGuard(id);
      if (operation != 'timer') {
        AppLog.shared.event('lua', 'completed', {
          'plugin': manifest.id,
          'operation': operation,
          'request': id,
          'elapsed_ms': clock.elapsedMilliseconds,
        });
      }
      return value;
    } on TimeoutException {
      // The VM is unresponsive, not gone: drop the isolate and let the next call
      // start a fresh one. The answer to this call is gone, so it reports the
      // timeout and the caller may repeat it once against the new VM.
      _disarmGuard(id);
      _pending.remove(id);
      AppLog.shared.event('lua', 'timeout', {
        'plugin': manifest.id,
        'operation': operation,
        'request': id,
      });
      AppLog.shared.event('lua.vm', 'timeout', <String, Object?>{
        'plugin': manifest.id,
        'operation': operation,
        'request': id,
        'elapsed_ms': clock.elapsedMilliseconds,
        'timeout_ms': (budget ?? timeout).inMilliseconds,
      });
      await _unavailable('timeout');
      throw const PluginException(
        '插件响应超时，已自动重启插件。',
        code: PluginException.timeoutCode,
      );
    } on PluginException catch (error) {
      _disarmGuard(id);
      if (error.code == PluginException.timeoutCode) {
        // Instruction-budget failures leave the Lua stack in the same state as
        // a wall-clock timeout: this VM cannot answer again, so it is replaced
        // instead of reused (see [_unavailable]).
        AppLog.shared.event('lua', 'timeout', {
          'plugin': manifest.id,
          'operation': operation,
          'request': id,
        });
        AppLog.shared.event('lua.vm', 'instruction-budget', <String, Object?>{
          'plugin': manifest.id,
          'operation': operation,
          'request': id,
          'budget': instructionLimit,
          'elapsed_ms': clock.elapsedMilliseconds,
        });
        await _unavailable('instruction-budget');
      } else {
        AppLog.shared.event('lua', 'failed', {
          'plugin': manifest.id,
          'operation': operation,
          'request': id,
          'elapsed_ms': clock.elapsedMilliseconds,
        });
        AppLog.shared.event('lua.vm', 'call-failed', <String, Object?>{
          'plugin': manifest.id,
          'operation': operation,
          'request': id,
          'elapsed_ms': clock.elapsedMilliseconds,
          'error': error.message,
          'code': error.code,
        });
      }
      rethrow;
    } catch (error, stack) {
      _disarmGuard(id);
      AppLog.shared.event('lua', 'failed', {
        'plugin': manifest.id,
        'operation': operation,
        'request': id,
        'elapsed_ms': clock.elapsedMilliseconds,
      });
      AppLog.shared.event('lua.vm', 'call-failed', <String, Object?>{
        'plugin': manifest.id,
        'operation': operation,
        'request': id,
        'elapsed_ms': clock.elapsedMilliseconds,
        'error': '$error',
        'stack': '$stack',
      });
      rethrow;
    }
  }

  /// Retires a VM that a call can no longer use.
  ///
  /// A runtime with an owner (`PluginManager`) reports the failure so the owner
  /// can rebuild the whole plugin, registrations included. A standalone VM —
  /// the developer console's — has nobody to do that, so it rebuilds its own
  /// isolate on the next call, as it always has.
  Future<void> _unavailable(String reason) async {
    if (onVmCrash != null) {
      _failVm(reason, null, null);
      return;
    }
    AppLog.shared.event('lua.vm', 'reset', <String, Object?>{
      'plugin': manifest.id,
      'reason': reason,
    });
    await _reset();
  }

  /// Runs an interactive chunk on the same serial queue as plugin operations.
  Future<List<String>> evaluate(String source) =>
      _debugCommand({'source': source});

  Future<List<String>> reloadModule(String path, String source) =>
      _debugCommand({'modulePath': path, 'source': source});

  Future<List<String>> _debugCommand(Map<String, String> command) async {
    final result = Completer<List<String>>();
    _calls = _calls.then((_) async {
      final clock = Stopwatch()..start();
      try {
        await start();
        if (_closed) throw const PluginException('插件已停止。');
        final id = ++_serial;
        final pending = Completer<Object?>();
        _pending[id] = pending;
        _armGuard(id, pending, timeout);
        try {
          _commands!.send({'id': id, ...command});
          final value = await pending.future;
          final List<String> output = List<String>.from(value as List);
          AppLog.shared.event('lua.vm', 'evaluate', <String, Object?>{
            'plugin': manifest.id,
            'request': id,
            'elapsed_ms': clock.elapsedMilliseconds,
            'output_lines': output.length,
          });
          result.complete(output);
        } finally {
          _disarmGuard(id);
        }
      } catch (error, stack) {
        AppLog.shared.event('lua.vm', 'evaluate-failed', <String, Object?>{
          'plugin': manifest.id,
          'elapsed_ms': clock.elapsedMilliseconds,
          'error': '$error',
          'stack': '$stack',
        });
        // A console chunk that ran into the instruction budget is the other
        // way this VM becomes unusable; name it instead of reporting a timeout.
        if (error is PluginException &&
            error.code == PluginException.timeoutCode) {
          AppLog.shared.event('lua.vm', 'instruction-budget', <String, Object?>{
            'plugin': manifest.id,
            'operation': 'evaluate',
            'budget': instructionLimit,
            'elapsed_ms': clock.elapsedMilliseconds,
          });
        }
        if (error is TimeoutException) close();
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<void>? _closing;

  /// Completes once the worker has released its listeners, or immediately when
  /// the runtime was never started.
  ///
  /// [close] cannot be awaited by its callers, so this is how a test - or a
  /// restart that has to rebind the same port - waits for the teardown to
  /// actually finish instead of guessing a delay.
  @override
  Future<void> get settled => _closing ?? Future<void>.value();

  @override
  void close() {
    unawaited(shutdown());
  }

  /// Wait for the worker to release listener ports before a permission change
  /// or replacement VM can finish. Calls are rejected immediately.
  @override
  Future<void> shutdown() {
    if (_disposed) return _closing ?? Future<void>.value();
    _disposed = true;
    _closed = true;
    // Release callers before the first await. `close()` is synchronous and
    // unawaited by every caller, so anything still waiting here would keep its
    // guard timer alive after the object is gone.
    _releasePending(const PluginException('插件已停止。'));
    return _closing = _teardown();
  }

  Future<void> _reset() async {
    await _teardown();
    _closed = false;
  }

  Future<void> _teardown() async {
    final clock = Stopwatch()..start();
    sessionRevision++;
    _closed = true;
    _live = false;
    _scheduler.cancelAll();
    AppLog.shared.event('lua', 'closed', {'plugin': manifest.id});
    AppLog.shared.event('lua.vm', 'shutdown', <String, Object?>{
      'plugin': manifest.id,
      'revision': sessionRevision,
      'crashed': _crashed,
    });
    final isolate = _isolate;
    final commands = _commands;
    final port = _port;
    _isolate = null;
    _port = null;
    _commands = null;
    // `_releasePending` now rejects a startup handshake that used to hang, and a
    // caller that gave up on `start()` would otherwise leave that rejection
    // unhandled. Own it here instead of letting it reach the zone.
    final starting = _starting;
    _starting = null;
    if (starting != null) unawaited(starting.catchError((Object _) {}));
    _releasePending(const PluginException('插件已停止。'));
    port?.close();
    // The worker closes its own listeners before it exits. Killing it first left
    // the websocket server bound, so a restart on the same port failed to bind.
    if (commands != null) {
      final released = ReceivePort();
      commands.send({'action': 'close', 'reply': released.sendPort});
      try {
        await released.first.timeout(const Duration(seconds: 2));
      } catch (_) {
        /* A stuck interpreter still has a bounded shutdown. */
      } finally {
        released.close();
      }
    }
    isolate?.kill(priority: Isolate.immediate);
    AppLog.shared.event('lua.vm', 'shutdown-complete', <String, Object?>{
      'plugin': manifest.id,
      'elapsed_ms': clock.elapsedMilliseconds,
    });
  }
}

Future<void> _runPlugin(Map<String, dynamic> config) async {
  if (config['proxyMode'] is String) {
    final mode = ProxyMode.values.firstWhere(
      (m) => m.name == config['proxyMode'],
      orElse: () => ProxyMode.system,
    );
    SystemHttpProxy.setMode(
      mode,
      endpoint: config['proxyEndpoint'] as String?,
      initialSystemRules: config['cachedSystemRules'] as String?,
    );
  }
  final output = config['port'] as SendPort;
  final commands = ReceivePort();
  final host = _PluginHost(
    PluginManifest.fromJson(config['manifest'] as Map<String, dynamic>),
    Map<String, String>.from(config['sources'] as Map),
    Map<String, String>.from(config['resources'] as Map? ?? const {}),
    config['data'] as String,
    developmentPreview: config['developmentPreview'] == true,
    instructionLimit:
        (config['instructionLimit'] as int?) ?? kLuaVmInstructionLimitDefault,
    externalHttp: config['externalHttp'] == true
        ? (spec) async {
            final reply = ReceivePort();
            try {
              output.send({'hostHttp': spec, 'reply': reply.sendPort});
              final response = await reply.first as Map;
              if (response['error'] == true) {
                throw const PluginException('插件网络请求失败。');
              }
              return Map<String, dynamic>.from(response['value'] as Map);
            } finally {
              reply.close();
            }
          }
        : null,
    networkGranted: config['networkGranted'] == true,
    socketGranted: config['socketGranted'] == true,
    socketServerGranted: config['socketServerGranted'] == true,
    websocketGranted: config['websocketGranted'] == true,
    websocketServerGranted: config['websocketServerGranted'] == true,
    filesystemGranted: config['filesystemGranted'] == true,
    permissionRequester: config['permissionRequester'] == true
        ? (permission) async {
            final reply = ReceivePort();
            try {
              output.send({
                'hostPermission': permission,
                'reply': reply.sendPort,
              });
              final response = await reply.first as Map;
              return response['error'] != true && response['value'] == true;
            } finally {
              reply.close();
            }
          }
        : null,
    uiExtensions: config['uiExtensions'] == true
        ? (kind, spec) async {
            final reply = ReceivePort();
            try {
              output.send({
                'hostExtension': kind,
                'spec': spec,
                'reply': reply.sendPort,
              });
              final response = await reply.first as Map;
              if (response['error'] == true) {
                throw const PluginException('插件扩展注册失败。');
              }
              return response['value'];
            } finally {
              reply.close();
            }
          }
        : null,
    onLog: config['logging'] == true
        ? (record) => output.send({'hostLog': record})
        : null,
  );
  host.lua.debugger.onPause = (snapshot) =>
      output.send({'debugPause': snapshot});
  try {
    await host.initialize();
    output.send(commands.sendPort);
  } catch (error, stack) {
    await host.closeSockets();
    host.client.close(force: true);
    // The frame list is what turns "null check operator" into a line of Lua the
    // author can open; it carries no request data of its own.
    output.send({'startupError': '$error', 'startupStack': '$stack'});
    commands.close();
    return;
  }
  Future<void> tail = Future.value();
  commands.listen((dynamic request) {
    if (request is! Map) return;
    if (request['debug'] case final String action) {
      try {
        final value = host.lua.debugger.command(
          action,
          Map<String, dynamic>.from(request['args'] as Map),
        );
        output.send({'id': request['id'], 'value': value});
      } catch (e) {
        output.send({
          'id': request['id'],
          'error': true,
          'detail': e.toString(),
        });
      }
      return;
    }
    if (request['action'] == 'close') {
      unawaited(() async {
        await host.closeSockets();
        host.client.close(force: true);
        (request['reply'] as SendPort).send(true);
        commands.close();
      }());
      return;
    }
    if (request['action'] == 'setInstructionLimit') {
      final value = request['value'];
      if (value is int) {
        host.instructionLimit = normalizeLuaVmInstructionLimit(value);
        host.lua.consoleInstructionBudget = host.instructionLimit;
      }
      return;
    }
    if (request['action'] == 'setProxy') {
      final mode = ProxyMode.values.firstWhere(
        (m) => m.name == request['mode'],
        orElse: () => ProxyMode.system,
      );
      SystemHttpProxy.setMode(mode, endpoint: request['endpoint'] as String?);
      return;
    }
    tail = tail.then((_) async {
      try {
        final value = request['modulePath'] is String
            ? await replacePluginModule(
                host.lua,
                host.sources,
                host.manifest.entry,
                request['modulePath'],
                request['source'],
                host.instructionLimit,
              )
            : request['source'] is String
            ? await host.lua.evaluate(request['source'] as String)
            : await host.invoke(
                request['operation'] as String,
                request['args'],
              );
        if (value is Map && value['__error'] is Map) {
          output.send({
            'id': request['id'],
            'error': true,
            'code': value['__error']['code'],
          });
        } else {
          output.send({'id': request['id'], 'value': value});
        }
      } catch (error, stack) {
        // Interpreter errors can include the whole Lua chunk or an upstream
        // body. Neither is safe to expose through app logs or the login UI.
        final code = RegExp(
          r'(?:Gateway code|HTTP) (\d{3,6})',
        ).allMatches('$error').lastOrNull?.group(1);
        // Only an interactive console chunk gets the interpreter's own words:
        // a plugin operation never forwards a body or a chunk to the UI.
        final consoleRequest = request['source'] is String;
        output.send({
          'id': request['id'],
          'error': true,
          'detail': consoleRequest || host.developmentPreview
              ? _boundedDetail('$error')
              : '插件请求失败，请重试或更新插件。',
          // The frames the chunk died in. `lua_dardo_plus` formats its errors
          // as `[chunk:line] message` but has no Lua call stack, so this Dart
          // stack is the only traceback a console session can echo.
          'luaStack': host.lua.debugger.failureFrames(error),
          if (consoleRequest)
            'stack': [
              for (final frame in host.lua.debugger.failureFrames(error))
                "${frame['file']}:${frame['line']}",
              _boundedDetail('$stack'),
            ].join('\n'),
          'code':
              error is LuaInstructionBudgetException ||
                  (error is StateError &&
                      error.message == 'Lua instruction limit exceeded')
              ? PluginException.timeoutCode
              : int.tryParse(code ?? ''),
        });
      }
    });
  });
}

/// Caps one interpreter report before it crosses the isolate port.
String _boundedDetail(String value, [int maximum = 12000]) =>
    value.length <= maximum ? value : '${value.substring(0, maximum)}\n…';

class _PluginHost {
  _PluginHost(
    this.manifest,
    this.sources,
    this.resources,
    this.dataPath, {
    this.developmentPreview = false,
    this.instructionLimit = kLuaVmInstructionLimitDefault,
    this.externalHttp,
    this.networkGranted = false,
    this.socketGranted = false,
    this.socketServerGranted = false,
    this.websocketGranted = false,
    this.websocketServerGranted = false,
    this.filesystemGranted = false,
    this.permissionRequester,
    this.uiExtensions,
    this.onLog,
  });
  final PluginManifest manifest;
  final Map<String, String> sources;
  final Map<String, String> resources;
  final String dataPath;
  final bool developmentPreview;
  int instructionLimit;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>)?
  externalHttp;
  bool networkGranted;
  bool socketGranted, socketServerGranted;
  bool websocketGranted, websocketServerGranted;
  bool filesystemGranted;
  final Future<bool> Function(String permission)? permissionRequester;
  final Future<Object?> Function(String kind, Map<String, dynamic> spec)?
  uiExtensions;
  final void Function(Map<String, dynamic> record)? onLog;
  late final ConsoleCapableLuaState lua = ConsoleCapableLuaState(
    consoleInstructionBudget: instructionLimit,
  );
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..findProxy = SystemHttpProxy.currentFindProxyRule;
  final Random random = Random.secure();
  Map<String, dynamic> storage = {};
  late final PluginSockets _tcpSockets = PluginSockets(
    manifest,
    clientGranted: socketGranted,
    serverGranted: socketServerGranted,
    permissionRequester: permissionRequester,
  );
  late final PluginWebSockets _websockets = PluginWebSockets(
    manifest,
    clientGranted: websocketGranted,
    serverGranted: websocketServerGranted,
    permissionRequester: permissionRequester,
  );
  Future<void> closeSockets() async {
    await _tcpSockets.close();
    await _websockets.close();
  }

  Future<void> initialize() async {
    if (manifest.storage && !developmentPreview) {
      final file = File(p.join(dataPath, 'storage.json'));
      if (await file.exists() && await file.length() <= 1024 * 1024) {
        try {
          storage =
              jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        } catch (_) {}
      }
    }
    lua.openLibs();
    // Remove all standard filesystem/process/module escape routes.
    for (final key in [
      'io',
      'os',
      'package',
      'debug',
      'dofile',
      'loadfile',
      'load',
      'loadstring',
      if (developmentPreview) 'coroutine',
      'require',
      'print',
    ]) {
      lua.pushNil();
      lua.setGlobal(key);
    }
    void sync(String name, Object? Function(LuaState) fn) =>
        lua.register(name, (l) {
          try {
            final value = fn(l);
            _push(l, value);
            return 1;
          } on Object catch (error) {
            // Turn Dart-side validation failures into Lua errors so pcall can
            // catch them and the VM can continue with its stack intact.
            return l.error2('%s', [error.toString()]);
          }
        });
    sync('_json_encode', (l) => jsonEncode(_read(l, 1)));
    sync('_json_decode', (l) => jsonDecode(l.checkString(1)!));
    sync('_now', (_) => DateTime.now().millisecondsSinceEpoch);
    sync('_url_encode', (l) => Uri.encodeComponent(l.checkString(1)!));
    sync('_url_decode', (l) => Uri.decodeComponent(l.checkString(1)!));
    sync('_host_info', (_) => _hostInfo());
    sync('_debug', (state) {
      final action = state.checkString(1)!;
      if (!const {
        'status',
        'stack',
        'trace',
        'events',
        'break',
        'remove',
        'pause',
      }.contains(action)) {
        throw ArgumentError('Unsupported guest debug command');
      }
      final args = state.isNoneOrNil(2)
          ? <String, dynamic>{}
          : Map<String, dynamic>.from(_read(state, 2) as Map);
      return lua.debugger.command(action, args);
    });
    sync('_resource', (l) {
      final path = l.checkString(1)!;
      if (!PluginManifest.safePath(path)) {
        throw const FormatException('Invalid resource path');
      }
      return resources[path];
    });
    sync('_resource_keys', (_) => resources.keys.toList()..sort());
    sync('_cookie_compact', (l) => _compactCookie(l.checkString(1)!));
    sync(
      '_cookie_field',
      (l) => _cookieField(l.checkString(1)!, l.checkString(2)!),
    );
    sync('_cookie_merge', (l) {
      final previous = l.isNoneOrNil(1) ? '' : l.checkString(1)!;
      final updates = l.isNoneOrNil(2) ? '' : l.checkString(2)!;
      final fields = updates
          .split('\n')
          .map((line) => line.split(';').first)
          .join('; ');
      return _compactCookie('$previous; $fields');
    });
    sync('_random_hex', (l) {
      final count = l.checkInteger(1) ?? 16;
      if (count < 1 || count > 1024) throw const FormatException();
      return List.generate(
        count,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
    });
    sync(
      '_crypto',
      (l) => _crypt(Map<String, dynamic>.from(_read(l, 1) as Map)),
    );
    // DRM primitives. Kept off `_crypt` because that table speaks text with
    // PKCS7 padding, while a media payload must never be padded.
    //
    // Failures are returned as `{error: "..."}`, not thrown. A Dart exception
    // raised inside a synchronous host binding cannot be caught by the
    // interpreter: it tears the VM down instead of surfacing as a Lua error, so
    // a plugin passing a short IV would lose the whole runtime. `handleDrmRequest`
    // therefore returns `{error: ...}` instead of throwing.
    sync(
      '_drm',
      (l) => handleDrmRequest(Map<String, dynamic>.from(_read(l, 1) as Map)),
    );
    sync('_module_source', (l) {
      final name = l.checkString(1)!;
      final path = '${name.replaceAll('.', '/')}.lua';
      if (!PluginManifest.safePath(path) || !sources.containsKey(path)) {
        throw const FormatException('Unknown module');
      }
      return sources[path];
    });
    sync(
      '_storage_get',
      (l) => manifest.storage ? storage[l.checkString(1)] : null,
    );
    sync(
      '_storage_keys',
      (_) =>
          manifest.storage ? (storage.keys.toList()..sort()) : const <String>[],
    );
    sync('_storage_set', (l) {
      if (!manifest.storage) {
        throw const FormatException('Storage permission required');
      }
      final key = l.checkString(1)!;
      final value = _read(l, 2);
      final next = {...storage};
      value == null ? next.remove(key) : next[key] = value;
      _saveStorage(next);
      return null;
    });
    sync('_storage_clear', (_) {
      if (!manifest.storage) {
        throw const FormatException('Storage permission required');
      }
      _saveStorage(<String, dynamic>{});
      return null;
    });
    sync('_log', (l) {
      final level = (l.isNoneOrNil(1) ? 'info' : l.checkString(1)!)
          .toLowerCase();
      final message = l.isNoneOrNil(2) ? '' : '${_read(l, 2)}';
      final fields = <String, Object?>{
        'plugin': manifest.id,
        'message': message.length > 2048 ? message.substring(0, 2048) : message,
      };
      final stack = LuaVmDebugger.frames(lua.inspectionStack, locals: false);
      if (stack.isNotEmpty) fields['stack'] = stack;
      final data = l.isNoneOrNil(3) ? null : _read(l, 3);
      if (data is Map) fields['data'] = Map<String, dynamic>.from(data);
      if (onLog != null) {
        onLog!({
          'level': level,
          'message': fields['message'],
          if (stack.isNotEmpty) 'stack': stack,
          if (fields['data'] != null) 'data': fields['data'],
        });
      } else {
        AppLog.shared.event('lua.plugin', level, fields);
      }
      return null;
    });
    lua.registerAsync('_add_setting', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Plugin settings are unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final value = await uiExtensions!('setting', spec);
      _push(l, value);
      return 1;
    });
    lua.registerAsync('_add_player_menu_item', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Plugin player menu is unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final value = await uiExtensions!('playerMenu', spec);
      _push(l, value ?? true);
      return 1;
    });
    lua.registerAsync('_add_page', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Plugin pages are unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final value = await uiExtensions!('page', spec);
      _push(l, value ?? true);
      return 1;
    });
    lua.registerAsync('_page_edit', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Plugin pages are unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      _push(l, await uiExtensions!('pageEdit', spec));
      return 1;
    });
    lua.registerAsync('_timer', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Plugin timers are unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      _push(l, await uiExtensions!('timer', spec));
      return 1;
    });
    lua.registerAsync('_player_control', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final value = await uiExtensions!('playerControl', spec);
      _push(l, value ?? true);
      return 1;
    });
    lua.registerAsync('_player_state', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      final value = await uiExtensions!('playerControl', {'command': 'status'});
      _push(l, value ?? const <String, dynamic>{});
      return 1;
    });
    lua.registerAsync('_player_queue', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      final value = await uiExtensions!('playerControl', {'command': 'queue'});
      _push(l, value ?? const <String, dynamic>{});
      return 1;
    });
    lua.registerAsync('_player_track', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      _push(l, await uiExtensions!('playerControl', {'command': 'track'}));
      return 1;
    });
    lua.registerAsync('_player_lyrics', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      _push(
        l,
        await uiExtensions!('playerControl', {'command': 'lyrics'}) ??
            const <String, dynamic>{},
      );
      return 1;
    });
    lua.registerAsync('_player_recent', (l) async {
      if (uiExtensions == null) {
        throw const FormatException('Player control is unavailable');
      }
      _push(
        l,
        await uiExtensions!('playerControl', {'command': 'recent'}) ??
            const <Object?>[],
      );
      return 1;
    });
    // The palette is app-wide chrome, not plugin-local state, so it crosses the
    // same host-extension lane as player control. `appearance` gates reading as
    // well as writing: which mode the listener chose is their information.
    lua.registerAsync('_colors', (l) async {
      _push(l, await _palette(PluginColors.query));
      return 1;
    });
    lua.registerAsync('_set_colors', (l) async {
      final spec = PluginColors.request(l.isNoneOrNil(1) ? null : _read(l, 1));
      _push(l, await _palette(spec));
      return 1;
    });
    lua.registerAsync('_sleep', (l) async {
      final requested = l.checkInteger(1) ?? 0;
      final milliseconds = requested.clamp(0, 60000);
      await Future<void>.delayed(Duration(milliseconds: milliseconds));
      _push(l, true);
      return 1;
    });
    lua.registerAsync('_file', (l) async {
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      _push(l, await _file(spec));
      return 1;
    });
    lua.registerAsync('_http', (l) async {
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final result = await _http(spec).timeout(const Duration(seconds: 30));
      _push(l, result);
      return 1;
    });
    lua.registerAsync('_http_json', (l) async {
      final spec = Map<String, dynamic>.from(_read(l, 1) as Map);
      final result = await _http(spec).timeout(const Duration(seconds: 30));
      final body = result['body'];
      _push(l, body is String && body.isNotEmpty ? jsonDecode(body) : null);
      return 1;
    });
    lua.registerAsync('_websocket', (l) async {
      _push(
        l,
        await _websockets.client(Map<String, dynamic>.from(_read(l, 1) as Map)),
      );
      return 1;
    });
    lua.registerAsync('_websocket_server', (l) async {
      _push(
        l,
        await _websockets.server(Map<String, dynamic>.from(_read(l, 1) as Map)),
      );
      return 1;
    });
    lua.registerAsync('_socket', (l) async {
      _push(
        l,
        await _tcpSockets.client(Map<String, dynamic>.from(_read(l, 1) as Map)),
      );
      return 1;
    });
    lua.registerAsync('_socket_server', (l) async {
      _push(
        l,
        await _tcpSockets.server(Map<String, dynamic>.from(_read(l, 1) as Map)),
      );
      return 1;
    });
    lua.registerAsync('pcall', (l) async {
      final status = await l.pCallAsync(l.getTop() - 1, luaMultret, 0);
      l.pushBoolean(status == ThreadStatus.luaOk);
      l.insert(1);
      return l.getTop();
    });
    preparePluginModules(lua, sources, manifest.entry);
    final bootstrap =
        '''
local function page_edit(operation, spec)
  local request = {}
  if type(spec) == "table" then
    for key, value in pairs(spec) do request[key] = value end
  elseif spec ~= nil then
    request.page = spec
  end
  request.operation = operation
  return _page_edit(request)
end
host = { json_encode = _json_encode, json_decode = _json_decode,
  now = _now, url_encode = _url_encode, url_decode = _url_decode,
  info = _host_info, plugin_info = _host_info, resource = _resource,
  resource_keys = _resource_keys,
  read_resource = _resource, log = _log, random_hex = _random_hex,
  cookie_compact = _cookie_compact, cookie_field = _cookie_field,
  cookie_merge = _cookie_merge,
  crypto = _crypto, http = _http, http_json = _http_json,
  drm = _drm,
  websocket = _websocket, websocket_server = _websocket_server,
  socket = _socket, socket_server = _socket_server,
  storage_get = _storage_get, storage_set = _storage_set,
  storage_keys = _storage_keys, storage_clear = _storage_clear,
  add_setting = _add_setting, add_player_menu_item = _add_player_menu_item,
  add_page = _add_page,
  page = function(id) return page_edit("get", id) end,
  pages = function() return page_edit("list", nil) end,
  update_page = function(spec) return page_edit("update", spec) end,
  set_page_elements = function(spec) return page_edit("set_elements", spec) end,
  add_page_element = function(spec) return page_edit("add_element", spec) end,
  update_page_element = function(spec) return page_edit("update_element", spec) end,
  remove_page_element = function(spec) return page_edit("remove_element", spec) end,
  move_page_element = function(spec) return page_edit("move_element", spec) end,
  timer = _timer, player_control = _player_control, player_state = _player_state,
  player_status = _player_state, player_queue = _player_queue,
  player_track = _player_track, now_playing = _player_track,
  player_lyrics = _player_lyrics, player_recent = _player_recent,
  colors = _colors, set_colors = _set_colors,
  file = _file, files = _file, sleep = _sleep }
$pluginFrontendLua
$luaDevModules
''';
    if (!await lua.withInstructionBudget(
      instructionLimit,
      () => lua.doStringAsync(bootstrap),
    )) {
      throw const FormatException('Bootstrap failed');
    }
    installLuaHostPages(
      lua,
      navigationAllowed: manifest.navigation,
      uiExtensions: uiExtensions,
    );
    await requireAsyncHostCalls(lua);
    final source = sources[manifest.entry];
    if (source == null) throw const FormatException('Missing entry');
    loadPluginChunk(lua, manifest.entry, source);
    await lua.withInstructionBudget(
      instructionLimit,
      () => lua.callAsync(0, 1),
    );
    if (!lua.isTable(-1)) {
      throw const FormatException('Entry must return a table');
    }
    lua.setGlobal('_plugin');
  }

  Future<Object?> invoke(String operation, Object? args) async {
    return lua.withInstructionBudget(instructionLimit, () async {
      lua.setTop(0);
      try {
        lua.getGlobal('_plugin');
        lua.getField(-1, 'call');
        lua.remove(-2);
        if (!lua.isFunction(-1)) {
          throw const PluginException('插件缺少 call 入口。');
        }
        lua.pushString(operation);
        _push(lua, args);
        await lua.callAsync(2, 1);
        return _read(lua, -1);
      } finally {
        lua.setTop(0);
      }
    });
  }

  /// Sends one palette request to the host that owns the accent.
  ///
  /// Validation happens before this point, so a malformed table never reaches
  /// the app and can never leave the shell half-repainted.
  Future<Object?> _palette(Map<String, dynamic> spec) async {
    if (!manifest.appearance) {
      throw const FormatException('Appearance permission required');
    }
    if (uiExtensions == null) {
      throw const FormatException('Color control is unavailable');
    }
    return await uiExtensions!('colors', spec);
  }

  Map<String, dynamic> _hostInfo() => {
    'runtime': 'native',
    'developmentPreview': developmentPreview,
    'plugin': manifest.id,
    'name': manifest.name,
    'version': manifest.version,
    'apiVersion': manifest.apiVersion,
    'provider': manifest.provider,
    'capabilities': List<String>.of(manifest.capabilities),
    'auth': List<String>.of(manifest.auth),
    'permissions': {
      'network': List<String>.of(manifest.domains),
      'socket': List<String>.of(manifest.socketDomains),
      'socketServer': List<String>.of(manifest.socketServerBindings),
      'websocket': List<String>.of(manifest.websocketDomains),
      'websocketServer': List<String>.of(manifest.websocketServerBindings),
      'data': manifest.dataPermissions,
      'storage': manifest.storage,
      'filesystem': manifest.filesystem,
      'appearance': manifest.appearance,
      'navigation': manifest.navigation,
    },
    'features': [
      'lua_dev_modules_v1',
      'lua_debug_v1',
      'http',
      'crypto',
      'drm',
      'storage',
      'resources',
      'player',
      'player_lyrics',
      'player_recent',
      'frontend_library',
      'frontend_user',
      'data_permissions',
      'native_host_v1',
      'websocket',
      'socket',
      'sleep',
      'pages',
      'page_edit',
      'page_navigation',
      'timer',
      'filesystem',
      'appearance',
    ],
  };

  void _saveStorage(Map<String, dynamic> next) {
    final encoded = jsonEncode(next);
    if (utf8.encode(encoded).length > 1024 * 1024) {
      throw const FormatException('Storage full');
    }
    if (developmentPreview) {
      storage = next;
      return;
    }
    final directory = Directory(dataPath)..createSync(recursive: true);
    final temp = File(p.join(directory.path, 'storage.tmp'));
    temp.writeAsStringSync(encoded, flush: true);
    final target = File(p.join(directory.path, 'storage.json'));
    if (target.existsSync()) target.deleteSync();
    temp.renameSync(target.path);
    storage = next;
  }

  Future<Object?> _file(Map<String, dynamic> spec) async {
    if (!manifest.filesystem) {
      throw const FormatException('Filesystem permission required');
    }
    if (!filesystemGranted) {
      if (permissionRequester != null &&
          await permissionRequester!('filesystem')) {
        filesystemGranted = true;
      } else {
        throw const FormatException('Filesystem permission required');
      }
    }
    final operation = (spec['operation'] as String? ?? 'read')
        .toLowerCase()
        .trim();
    final pathValue = spec['path'] as String? ?? '';
    final allowRoot = operation == 'list';
    final path = _filePath(pathValue, allowRoot: allowRoot);
    await _assertNoSymlink(path);
    switch (operation) {
      case 'exists':
        return (await FileSystemEntity.type(path, followLinks: false)) !=
            FileSystemEntityType.notFound;
      case 'stat':
        return _fileStat(path);
      case 'list':
        return _fileList(path);
      case 'read':
        return _fileRead(path, spec['encoding'] as String?);
      case 'write':
      case 'append':
        if (pathValue.isEmpty) {
          throw const FormatException('File path required');
        }
        return _fileWrite(
          path,
          spec['data'],
          encoding: spec['encoding'] as String?,
          append: operation == 'append',
        );
      case 'mkdir':
        if (pathValue.isEmpty) {
          throw const FormatException('Directory path required');
        }
        await Directory(path).create(recursive: true);
        return true;
      case 'delete':
        if (pathValue.isEmpty) {
          throw const FormatException('File path required');
        }
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) return false;
        if (type == FileSystemEntityType.file) {
          await File(path).delete();
        } else if (type == FileSystemEntityType.directory) {
          await Directory(path).delete(recursive: spec['recursive'] == true);
        } else {
          throw const FormatException('Unsupported filesystem entry');
        }
        return true;
      default:
        throw FormatException('Unsupported file operation: $operation');
    }
  }

  String _filePath(String value, {required bool allowRoot}) {
    if (value.isEmpty && allowRoot) return p.join(dataPath, 'files');
    if (!PluginManifest.safePath(value)) {
      throw const FormatException('Invalid file path');
    }
    final root = p.normalize(p.join(dataPath, 'files'));
    final path = p.normalize(p.join(root, value.replaceAll('/', p.separator)));
    if (path != root && !path.startsWith('$root${p.separator}')) {
      throw const FormatException('Invalid file path');
    }
    return path;
  }

  Future<void> _assertNoSymlink(String path) async {
    final root = p.normalize(p.join(dataPath, 'files'));
    final relative = p.relative(path, from: root);
    if (relative == '.') return;
    var current = root;
    for (final segment in relative.split(p.separator)) {
      current = p.join(current, segment);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const FormatException('Symbolic links are not allowed');
      }
      if (type == FileSystemEntityType.notFound) break;
    }
  }

  Future<Object?> _fileStat(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type == FileSystemEntityType.link) {
      throw const FormatException('Symbolic links are not allowed');
    }
    final stat = await FileStat.stat(path);
    return {
      'path': _fileRelative(path),
      'type': type == FileSystemEntityType.directory ? 'directory' : 'file',
      'size': stat.size,
      'modifiedMs': stat.modified.millisecondsSinceEpoch,
    };
  }

  Future<List<Map<String, dynamic>>> _fileList(String path) async {
    final directory = Directory(path);
    if (!await directory.exists()) return <Map<String, dynamic>>[];
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException('Not a directory');
    }
    final entries = <Map<String, dynamic>>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entries.length >= _pluginFilesMaxEntries) {
        throw const FormatException('Too many files');
      }
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.notFound) {
        continue;
      }
      final item = <String, dynamic>{
        'name': p.basename(entity.path),
        'path': _fileRelative(entity.path),
        'type': type == FileSystemEntityType.directory ? 'directory' : 'file',
      };
      if (type == FileSystemEntityType.file) {
        item['size'] = await File(entity.path).length();
      }
      entries.add(item);
    }
    entries.sort(
      (a, b) => (a['path'] as String).compareTo(b['path'] as String),
    );
    return entries;
  }

  Future<Object?> _fileRead(String path, String? encoding) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw const FormatException('File not found');
    }
    final bytes = await File(path).readAsBytes();
    if (bytes.length > _pluginFileMaxBytes) {
      throw const FormatException('File too large');
    }
    if (encoding == 'binary') return bytes;
    if (encoding == 'base64') return base64Encode(bytes);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<Map<String, dynamic>> _fileWrite(
    String path,
    Object? value, {
    String? encoding,
    required bool append,
  }) async {
    final bytes = _fileBytes(value, encoding);
    if (bytes.length > _pluginFileMaxBytes) {
      throw const FormatException('File too large');
    }
    await _assertNoSymlink(p.dirname(path));
    final file = File(path);
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.directory ||
        type == FileSystemEntityType.link) {
      throw const FormatException('Invalid file target');
    }
    final previous = type == FileSystemEntityType.file
        ? await file.length()
        : 0;
    final usage = await _fileUsage();
    final nextSize = append ? previous + bytes.length : bytes.length;
    if (nextSize > _pluginFileMaxBytes ||
        usage - previous + nextSize > _pluginFilesMaxBytes) {
      throw const FormatException('Filesystem storage full');
    }
    await file.parent.create(recursive: true);
    if (append) {
      await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    } else {
      await file.writeAsBytes(bytes, flush: true);
    }
    return {'path': _fileRelative(path), 'size': nextSize};
  }

  List<int> _fileBytes(Object? value, String? encoding) {
    if (value is String) {
      if (encoding == 'base64') {
        try {
          return base64Decode(value);
        } catch (_) {
          throw const FormatException('Invalid base64 data');
        }
      }
      return utf8.encode(value);
    }
    if (value is List) {
      return [
        for (final item in value)
          if (item is num && item.toInt() >= 0 && item.toInt() <= 255)
            item.toInt()
          else
            throw const FormatException('Binary data must contain bytes'),
      ];
    }
    throw const FormatException('File data must be text or bytes');
  }

  Future<int> _fileUsage() async {
    final root = Directory(p.join(dataPath, 'files'));
    if (!await root.exists()) return 0;
    var total = 0;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (await FileSystemEntity.type(entity.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      total += await File(entity.path).length();
      if (total > _pluginFilesMaxBytes) {
        throw const FormatException('Filesystem storage full');
      }
    }
    return total;
  }

  String _fileRelative(String path) =>
      p.relative(path, from: p.join(dataPath, 'files')).replaceAll('\\', '/');

  Future<Map<String, dynamic>> _http(Map<String, dynamic> spec) async {
    final uri = Uri.parse(spec['url'] as String);
    if (!manifest.permits(uri)) {
      throw const FormatException('Network permission denied');
    }
    if (!networkGranted) {
      if (permissionRequester != null &&
          await permissionRequester!('network')) {
        networkGranted = true;
      } else {
        throw const FormatException('Network permission required');
      }
    }
    if (externalHttp != null) return externalHttp!(spec);
    final method = (spec['method'] as String? ?? 'GET').toUpperCase();
    if (!{'GET', 'POST', 'PUT', 'DELETE', 'PATCH', 'HEAD'}.contains(method)) {
      throw const FormatException('Unsupported HTTP method');
    }
    final request = await client.openUrl(method, uri);
    request.followRedirects = false;
    final headers = spec['headers'];
    if (headers is Map) {
      for (final entry in headers.entries) {
        if ([
          'host',
          'content-length',
          'connection',
        ].contains(entry.key.toString().toLowerCase())) {
          continue;
        }
        request.headers.set(entry.key.toString(), entry.value.toString());
      }
    }
    final body = spec['body'] as String?;
    if (body != null) {
      if (utf8.encode(body).length > 2 * 1024 * 1024) {
        throw const FormatException('Request too large');
      }
      request.add(utf8.encode(body));
    }
    final response = await request.close();
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 8 * 1024 * 1024) {
        throw const FormatException('Response too large');
      }
      bytes.add(chunk);
    }
    final responseHeaders = <String, dynamic>{};
    response.headers.forEach(
      (name, values) => responseHeaders[name] = values.join('\n'),
    );
    return {
      'status': response.statusCode,
      'headers': responseHeaders,
      'body': utf8.decode(bytes.takeBytes(), allowMalformed: true),
    };
  }

  Object _crypt(Map<String, dynamic> spec) {
    final input = (spec['text'] ?? spec['input']) as String? ?? '';
    switch (spec['operation']) {
      case 'md5':
        return crypto.md5.convert(utf8.encode(input)).toString();
      case 'sha256':
        return crypto.sha256.convert(utf8.encode(input)).toString();
      case 'base64':
        return base64Encode(utf8.encode(input));
      case 'base64_decode':
        return utf8.decode(base64Decode(input));
      case 'sha1':
        return crypto.sha1.convert(utf8.encode(input)).toString();
      case 'hmac':
        final key = utf8.encode(spec['key'] as String? ?? '');
        final algorithm = (spec['algorithm'] as String? ?? 'sha256')
            .toLowerCase();
        final hashAlgorithm = switch (algorithm) {
          'sha1' => crypto.sha1,
          'md5' => crypto.md5,
          _ => crypto.sha256,
        };
        return crypto.Hmac(
          hashAlgorithm,
          key,
        ).convert(utf8.encode(input)).toString();
      case 'xor':
        final raw = spec['encoding'] == 'hex'
            ? Uint8List.fromList([
                for (var i = 0; i < input.length; i += 2)
                  int.parse(input.substring(i, i + 2), radix: 16),
              ])
            : base64Decode(input);
        final keyBytes = spec['key'] is List
            ? List<int>.from(spec['key'] as List)
            : utf8.encode(spec['key'] as String? ?? '');
        if (keyBytes.isEmpty) return input;
        final output = Uint8List(raw.length);
        for (var i = 0; i < raw.length; i++) {
          output[i] = raw[i] ^ keyBytes[i % keyBytes.length];
        }
        return spec['outputEncoding'] == 'hex'
            ? output.map((b) => b.toRadixString(16).padLeft(2, '0')).join()
            : (spec['outputEncoding'] == 'utf8'
                  ? utf8.decode(output, allowMalformed: true)
                  : base64Encode(output));
      case 'zlib_inflate':
        try {
          final raw = base64Decode(input);
          return utf8.decode(zlib.decode(raw), allowMalformed: true);
        } catch (_) {
          return '';
        }
      case 'zlib_deflate':
        try {
          return base64Encode(zlib.encode(utf8.encode(input)));
        } catch (_) {
          return '';
        }
      case 'krc_decode':
        try {
          final raw = base64Decode(input);
          if (raw.length <= 4) return '';
          const enKey = [
            64,
            71,
            97,
            119,
            94,
            50,
            116,
            71,
            81,
            54,
            49,
            45,
            206,
            210,
            110,
            105,
          ];
          final payload = Uint8List(raw.length - 4);
          for (var i = 0; i < payload.length; i++) {
            payload[i] = raw[i + 4] ^ enKey[i % enKey.length];
          }
          return utf8.decode(zlib.decode(payload), allowMalformed: true);
        } catch (_) {
          return '';
        }
      case 'rsa_modpow':
        final modulus = BigInt.parse(spec['modulus'] as String, radix: 16);
        final text = spec['reverse'] == true
            ? input.split('').reversed.join()
            : input;
        final hex = spec['inputEncoding'] == 'utf8'
            ? utf8
                  .encode(text)
                  .map((b) => b.toRadixString(16).padLeft(2, '0'))
                  .join()
            : text;
        final value = BigInt.parse(hex, radix: 16);
        return value
            .modPow(BigInt.from(spec['exponent'] as int? ?? 65537), modulus)
            .toRadixString(16)
            .padLeft(spec['width'] as int? ?? 256, '0');
      case 'aes':
        final key = utf8.encode(spec['key'] as String);
        final cbc = spec['mode'] == 'cbc';
        final iv = cbc ? utf8.encode(spec['iv'] as String) : null;
        if (spec['decrypt'] == true) {
          final bytes = spec['encoding'] == 'hex'
              ? Uint8List.fromList([
                  for (var i = 0; i < input.length; i += 2)
                    int.parse(input.substring(i, i + 2), radix: 16),
                ])
              : base64Decode(input);
          final plain = _aes(bytes, key: key, iv: iv, encrypt: false);
          return spec['plainEncoding'] == 'base64' ? base64Encode(plain) : utf8.decode(plain);
        }
        final bytes = _aes(
          spec['plainEncoding'] == 'base64' ? base64Decode(input) : Uint8List.fromList(utf8.encode(input)),
          key: key,
          iv: iv,
        );
        return spec['encoding'] == 'hex'
            ? bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()
            : base64Encode(bytes);
      default:
        throw const FormatException('Unknown crypto operation');
    }
  }

  /// AES-CBC/ECB with PKCS7, the two modes the Lua `crypto` helper exposes.
  /// This used to come from the `encrypt` package; pointycastle is the engine
  /// underneath it and is already in the tree for the network clients.
  Uint8List _aes(
    Uint8List input, {
    required List<int> key,
    List<int>? iv,
    bool encrypt = true,
  }) {
    final pc.PaddedBlockCipher cipher = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      iv == null
          ? pc.ECBBlockCipher(pc.AESEngine())
          : pc.CBCBlockCipher(pc.AESEngine()),
    );
    final pc.CipherParameters parameters = iv == null
        ? pc.PaddedBlockCipherParameters<
            pc.CipherParameters,
            pc.CipherParameters
          >(pc.KeyParameter(Uint8List.fromList(key)), null)
        : pc.PaddedBlockCipherParameters<
            pc.CipherParameters,
            pc.CipherParameters
          >(
            pc.ParametersWithIV(
              pc.KeyParameter(Uint8List.fromList(key)),
              Uint8List.fromList(iv),
            ),
            null,
          );
    cipher.init(encrypt, parameters);
    return cipher.process(input);
  }

  String? _compactCookie(String value) {
    const attributes = {
      'domain',
      'expires',
      'httponly',
      'max-age',
      'path',
      'secure',
      'samesite',
      'priority',
      'partitioned',
    };
    value = value.trim().replaceFirst(
      RegExp(r'^cookie:\s*', caseSensitive: false),
      '',
    );
    final values = <String, String>{};
    for (final segment in value.split(RegExp(r'[;\r\n]+'))) {
      final separator = segment.indexOf('=');
      if (separator <= 0) continue;
      final name = segment.substring(0, separator).trim();
      final cookieValue = segment.substring(separator + 1).trim();
      if (RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$").hasMatch(name) &&
          !attributes.contains(name.toLowerCase()) &&
          !cookieValue.contains(RegExp(r'[\r\n]'))) {
        values[name] = cookieValue;
      }
    }
    if (values.isEmpty) return null;
    return values.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
  }

  String? _cookieField(String value, String field) {
    final compact = _compactCookie(value);
    if (compact == null) return null;
    for (final segment in compact.split(';')) {
      final separator = segment.indexOf('=');
      if (separator > 0 && segment.substring(0, separator).trim() == field) {
        return segment.substring(separator + 1).trim();
      }
    }
    return null;
  }
}

void _push(LuaState lua, Object? value, [int depth = 0]) {
  if (depth > 48) throw const FormatException('Value nesting too deep');
  switch (value) {
    case null:
      lua.pushNil();
    case bool v:
      lua.pushBoolean(v);
    case int v:
      lua.pushInteger(v);
    case num v:
      lua.pushNumber(v.toDouble());
    case String v:
      lua.pushString(v);
    case List values:
      lua.createTable(values.length, 0);
      for (var i = 0; i < values.length; i++) {
        _push(lua, values[i], depth + 1);
        lua.setI(-2, i + 1);
      }
    case Map values:
      lua.createTable(0, values.length);
      for (final entry in values.entries) {
        _push(lua, entry.value, depth + 1);
        lua.setField(-2, entry.key.toString());
      }
    default:
      throw const FormatException('Unsupported plugin value');
  }
}

Object? _read(LuaState lua, int index, [int depth = 0]) {
  if (depth > 48) throw const FormatException('Value nesting too deep');
  final idx = lua.absIndex(index);
  switch (lua.type(idx)) {
    case LuaType.luaNil:
      return null;
    case LuaType.luaBoolean:
      return lua.toBoolean(idx);
    case LuaType.luaNumber:
      return lua.isInteger(idx) ? lua.toInteger(idx) : lua.toNumber(idx);
    case LuaType.luaString:
      return lua.toStr(idx);
    case LuaType.luaTable:
      final values = <Object, Object?>{};
      lua.pushNil();
      while (lua.next(idx)) {
        final key = _read(lua, -2, depth + 1);
        if (key is! String && key is! int) {
          throw const FormatException('Invalid table key');
        }
        values[key!] = _read(lua, -1, depth + 1);
        lua.pop(1);
        if (values.length > 100000) {
          throw const FormatException('Table too large');
        }
      }
      if (values.isNotEmpty &&
          values.keys.every(
            (key) => key is int && key >= 1 && key <= values.length,
          )) {
        return [for (var i = 1; i <= values.length; i++) values[i]];
      }
      return {
        for (final entry in values.entries) entry.key.toString(): entry.value,
      };
    default:
      throw const FormatException('Only data can cross the plugin boundary');
  }
}
