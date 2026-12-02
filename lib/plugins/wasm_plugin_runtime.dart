import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'plugin_host_bridge.dart';
import 'plugin_manifest.dart';
import 'plugin_runtime.dart';
import 'wasm/wasm_executor.dart';
import 'wasm/wasm_module_policy.dart';

/// Wasm ABI v1: one instance, one in-flight call, UTF-8 JSON data only.
/// Host calls are optional: a module may import `lazer.host_call`, which is
/// routed to [PluginHostBridge] — the same `host.*` implementation Lua uses.
/// No filesystem, network or WASI interface is linked directly.
class WasmPluginRuntime implements PluginRuntime {
  WasmPluginRuntime({
    required Uint8List moduleBytes,
    this.timeout = const Duration(seconds: 3),
    this.startupTimeout = const Duration(seconds: 10),
    this.hostBridge,
  }) : _module = _copyModule(moduleBytes);

  static Uint8List _copyModule(Uint8List bytes) {
    if (bytes.length > maxWasmModuleBytes) throw const FormatException('Wasm module exceeds 2 MiB');
    return Uint8List.fromList(bytes);
  }

  /// Wall-clock budget for one operation after start-up.
  final Duration timeout;

  /// Compiling and instantiating the module once per launch is far slower than
  /// a call on a cold JIT: the shipped example needs ~1.6 s warm and ~2.9 s
  /// under load. Keep a separate, wider ceiling so a slow machine still starts.
  final Duration startupTimeout;

  /// Backs the module's optional `lazer.host_call` import.
  final PluginHostBridge? hostBridge;

  Uint8List? _module;
  final WasmExecutor _engine = WasmExecutor();
  Future<void>? _starting;
  Future<void> _tail = Future.value();
  bool _closed = false;
  int _pending = 0;
  static const _stopped = PluginException('Wasm plugin is stopped');

  @override
  Future<void> start() {
    if (_closed) return Future.error(_stopped);
    return _starting ??= _start();
  }

  Future<void> _start() async {
    try {
      final bridge = hostBridge;
      if (bridge != null) await bridge.start();
      await _engine.start(
        _module!,
        startupTimeout,
        hostCall: bridge?.call,
      );
      if (_closed) throw _stopped;
    } catch (_) {
      close();
      rethrow;
    } finally {
      _module = null;
    }
  }

  /// Whether this instance can still answer calls.
  bool get acceptsCalls => !_closed;

  @override
  Future<Object?> invoke(String operation, [Map<String, dynamic> args = const {}, Duration? budget]) {
    if (_closed) return Future.error(_stopped);
    if (operation.isEmpty || operation.length > 128 || _pending >= 32) {
      return Future.error(const PluginException('Invalid or excessive Wasm plugin calls'));
    }
    final Uint8List request;
    try {
      request = _encodeRequest(operation, args);
    } catch (e, stack) {
      return Future.error(e, stack);
    }
    _pending++;
    final application = budget == null && hostBridge is LuaPluginHostBridge &&
        (hostBridge as LuaPluginHostBridge).supportsUserEndpoints;
    final interactive = application && operation == 'page_event';
    final limit = interactive || (application && operation == 'page_image')
        ? const Duration(seconds: 15) : timeout;
    final deadline = budget != null && budget < limit ? budget : limit;
    final result = _tail.then((_) async {
      if (_closed) throw _stopped;
      await start();
      if (_closed) throw _stopped;
      try {
        var payload = request;
        final elapsed = Stopwatch()..start();
        for (var step = 0; step < 256; step++) {
          final wallLeft = const Duration(minutes: 3) - elapsed.elapsed;
          if (wallLeft <= Duration.zero) throw const PluginException('Plugin page operation timed out');
          final bytes = await _engine.call(payload, deadline,
              endpointWallLimit: interactive ? wallLeft : null);
          if (_closed) throw _stopped;
          if (bytes.isEmpty || bytes.length > maxWasmMessageBytes) {
            throw const FormatException('Invalid Wasm response size');
          }
          final result = _decodeResponse(bytes);
          if (!interactive || result is! Map || result['continuePageEvent'] != true) return result;
          payload = _encodeRequest('page_continue', {'page': args['page'], 'id': args['id']});
        }
        throw const PluginException('Too many page continuations');
      } catch (_) {
        // A trap can leave the guest's own allocator or state inconsistent.
        close();
        rethrow;
      }
    });
    // A failed call must settle, not poison the serial queue or leak a Future.
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result.whenComplete(() => _pending--);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _module = null;
    _engine.close();
    final bridge = hostBridge;
    if (bridge != null) unawaited(bridge.shutdown());
  }

  @override
  Future<void> shutdown() {
    close();
    return settled;
  }

  @override
  Future<void> get settled async {
    await Future.wait<void>([_tail, _engine.settled]);
    await hostBridge?.shutdown();
  }
}

// Refuse oversized messages while encoding, not after retaining a second
// unbounded copy of a large queue. The sink owns at most the wire limit.
class _BoundedBytes implements Sink<List<int>> {
  final output = BytesBuilder(copy: true);
  @override
  void add(List<int> chunk) {
    if (chunk.length > maxWasmMessageBytes - output.length) {
      throw const FormatException('Wasm request exceeds 256 KiB');
    }
    output.add(chunk);
  }

  @override
  void close() {}
}

Uint8List _encodeRequest(String operation, Map<String, dynamic> args) {
  final sink = _BoundedBytes();
  final encoder = JsonUtf8Encoder().startChunkedConversion(sink);
  encoder.add({'operation': operation, 'args': args});
  encoder.close();
  return sink.output.takeBytes();
}

Object? _decodeResponse(Uint8List bytes) {
  // Do not let nested guest JSON exhaust the UI isolate's call stack, or let
  // the JSON decoder's error text copy private provider data into diagnostics.
  var depth = 0;
  var string = false, escaped = false;
  for (final b in bytes) {
    if (string) {
      if (escaped) { escaped = false; }
      else if (b == 0x5c) { escaped = true; }
      else if (b == 0x22) { string = false; }
    } else if (b == 0x22) {
      string = true;
    } else if (b == 0x7b || b == 0x5b) {
      if (++depth > 48) throw const FormatException('Wasm result nested too deeply');
    } else if (b == 0x7d || b == 0x5d) {
      if (--depth < 0) throw const FormatException('Invalid Wasm JSON response');
    }
  }
  try {
    return jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw const FormatException('Invalid UTF-8 JSON from Wasm plugin');
  }
}
