import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:wasd/wasm.dart' as wasm;

import 'wasm_module_policy.dart';

typedef _Boot = (SendPort, TransferableTypedData, bool);

typedef _HostHandler = Future<Uint8List> Function(
  String operation,
  Uint8List args,
);

/// The calling isolate owns only the worker's handle and its message ports.
final class WasmWorker {
  WasmWorker(this._reply, this._fail, this._hostCall);

  final void Function(Uint8List?) _reply;
  final void Function(Object, StackTrace) _fail;
  final _HostHandler _hostCall;
  final _stopped = Completer<void>();
  Isolate? _isolate;
  ReceivePort? _events;
  SendPort? _commands;
  bool _spawning = false;
  bool _closed = false;
  int _hostRequests = 0;

  Future<void> get settled => _stopped.future;

  void start(Uint8List module, {required bool hasHostCall}) {
    final copy = TransferableTypedData.fromList([module]);
    final events = _events = ReceivePort();
    events.listen(_onEvent);
    _spawning = true;
    unawaited(_spawn((events.sendPort, copy, hasHostCall)));
  }

  Future<void> _spawn(_Boot boot) async {
    try {
      final isolate = _isolate = await Isolate.spawn(
        _runWorker,
        boot,
        // A deadline or close can arrive before spawn returns. Do not let
        // guest code start until we have its kill handle.
        paused: true,
        onExit: boot.$1,
        onError: boot.$1,
        debugName: 'lazer.wasm',
      );
      _spawning = false;
      if (_closed) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        isolate.resume(isolate.pauseCapability!);
      }
    } catch (error, stack) {
      _spawning = false;
      if (!_closed) _fail(error, stack);
      if (_isolate == null) _finish();
    }
  }

  void _onEvent(Object? event) {
    if (event == null) {
      // Only the VM's onExit message acknowledges actual isolate teardown.
      _isolate = null;
      if (!_closed) {
        _fail(StateError('WebAssembly isolate exited.'), StackTrace.current);
      }
      _finish();
      return;
    }
    if (_closed) return;
    try {
      if (event is SendPort) {
        _commands = event;
        _reply(null);
      } else if (event is TransferableTypedData) {
        _reply(event.materialize().asUint8List());
      } else if (event is String) {
        _fail(FormatException(event), StackTrace.current);
      } else if (event is List &&
          event.length == 4 &&
          event.first == 'host' &&
          event[1] is int) {
        unawaited(_serveHostCall(event[1] as int, '${event[2]}', '${event[3]}'));
      } else if (event is List && event.length == 2) {
        // Isolate.spawn's uncaught error/stack pair (not the guest protocol).
        _fail(StateError('${event[0]}'), StackTrace.fromString('${event[1]}'));
      } else {
        _fail(
          StateError('Invalid WebAssembly isolate message.'),
          StackTrace.current,
        );
      }
    } catch (error, stack) {
      _fail(error, stack);
    }
  }

  Future<void> _serveHostCall(int id, String operation, String argsJson) async {
    final commands = _commands;
    if (commands == null || _hostRequests >= 32) return;
    _hostRequests++;
    try {
      final result = await _hostCall(
        operation,
        Uint8List.fromList(utf8.encode(argsJson)),
      );
      commands.send(<String, Object?>{
        'hostResult': id,
        'bytes': TransferableTypedData.fromList(<TypedData>[result]),
      });
    } catch (error) {
      commands.send(<String, Object?>{
        'hostResult': id,
        'error': _reason(error),
      });
    } finally {
      _hostRequests--;
    }
  }

  void call(Uint8List request) =>
      _commands!.send(TransferableTypedData.fromList([request]));

  void close() {
    if (_closed) return;
    _closed = true;
    _commands = null;
    _isolate?.kill(priority: Isolate.immediate);
    if (!_spawning && _isolate == null) _finish();
  }

  void _finish() {
    _events?.close();
    _events = null;
    if (!_stopped.isCompleted) _stopped.complete();
  }
}

void _runWorker(_Boot boot) {
  final (replies, payload, hasHostCall) = boot;
  try {
    final bytes = payload.materialize();
    validateWasmPluginModule(bytes.asUint8List());
    final module = wasm.Module(bytes);
    final descriptors = wasm.Module.imports(module);
    if (descriptors.isEmpty && hasHostCall) {
      // A host-enabled executor may run compute-only modules too.
    }
    if (descriptors.isNotEmpty &&
        !(descriptors.length == 1 &&
            descriptors.single.module == 'lazer' &&
            descriptors.single.name == 'host_call')) {
      throw const FormatException(
        'WebAssembly plugin imports are restricted to lazer.host_call.',
      );
    }
    final commands = ReceivePort();
    final pendingHost = <int, Completer<Uint8List>>{};
    var nextHost = 0;
    late _Guest guest;
    final imports = <String, wasm.ModuleImports>{
      if (descriptors.isNotEmpty)
        'lazer': <String, wasm.ImportValue>{
          // (opPtr, opLen, argsPtr, argsLen, outPtr, outCapacity) -> written
          'host_call': wasm.ImportExportKind.function((arguments) {
            if (arguments.length != 6) {
              throw const FormatException('lazer.host_call expects 6 i32s.');
            }
            final opPtr = arguments[0]! as int;
            final opLen = arguments[1]! as int;
            final argsPtr = arguments[2]! as int;
            final argsLen = arguments[3]! as int;
            final outPtr = arguments[4]! as int;
            final outCapacity = arguments[5]! as int;
            final operation = utf8.decode(guest.view(opPtr, opLen));
            final argsBytes = Uint8List.fromList(guest.view(argsPtr, argsLen));
            final id = ++nextHost;
            final waiter = pendingHost[id] = Completer<Uint8List>();
            replies.send(<Object?>['host', id, operation, utf8.decode(argsBytes)]);
            return waiter.future.then((out) {
              if (out.length > outCapacity) return -1;
              guest.view(outPtr, out.length).setAll(0, out);
              return out.length;
            });
          }),
        },
    };
    guest = _Guest(wasm.Instance(module, imports).exports);
    replies.send(commands.sendPort);
    commands.listen((Object? request) {
      if (request is Map && request['hostResult'] is int) {
        final waiter = pendingHost.remove(request['hostResult'] as int);
        if (waiter == null) return;
        final error = request['error'];
        if (error != null) {
          waiter.completeError(FormatException('$error'));
        } else {
          waiter.complete(
            (request['bytes'] as TransferableTypedData)
                .materialize()
                .asUint8List(),
          );
        }
        return;
      }
      unawaited(() async {
        try {
          final data = (request as TransferableTypedData)
              .materialize()
              .asUint8List();
          replies.send(await guest.call(data));
        } catch (error) {
          replies.send(_reason(error));
          commands.close();
        }
      }());
    });
  } catch (error) {
    replies.send(_reason(error));
  }
}

String _reason(Object error) {
  final detail = error is FormatException ? error.message : error.toString();
  return detail.length > 256 ? '${detail.substring(0, 256)}...' : detail;
}

final class _Guest {
  _Guest(wasm.Exports exports)
    : _alloc = _function(exports, 'lazer_alloc'),
      _call = _function(exports, 'lazer_call'),
      _resultLen = _function(exports, 'lazer_result_len') {
    final memory = exports['memory'];
    if (memory is! wasm.MemoryImportExportValue ||
        exports.values.whereType<wasm.MemoryImportExportValue>().length != 1) {
      throw const FormatException(
        'Expected exactly one exported WebAssembly memory.',
      );
    }
    _memory = memory.ref;
  }

  final wasm.WasmFunction _alloc, _call, _resultLen;
  late final wasm.Memory _memory;

  static wasm.WasmFunction _function(wasm.Exports exports, String name) {
    final export = exports[name];
    if (export is! wasm.FunctionImportExportValue) {
      throw FormatException('Missing WebAssembly function: $name.');
    }
    return export.ref;
  }

  static int _nonnegativeI32(Object? value, String name) {
    if (value is! int || value < 0 || value > 0x7fffffff) {
      throw FormatException('$name did not return a nonnegative i32.');
    }
    return value;
  }

  static Future<int> _callInt(
    wasm.WasmFunction function,
    List<Object?> arguments,
    String name,
  ) async {
    // `Future.value` flattens a Future returned by an async host import.
    return _nonnegativeI32(await Future<Object?>.value(function(arguments)), name);
  }

  Uint8List view(int pointer, int length) {
    // Guest calls can grow memory (including lazer_result_len). Never cache a
    // ByteBuffer or a view across guest execution.
    final buffer = _memory.buffer;
    final size = buffer.lengthInBytes;
    if (size > maxWasmMemoryPages * 65536 ||
        pointer > size ||
        length > size - pointer) {
      throw const FormatException(
        'WebAssembly buffer lies outside plugin memory.',
      );
    }
    return buffer.asUint8List(pointer, length);
  }

  Future<TransferableTypedData> call(Uint8List request) async {
    utf8.decode(request);
    final length = request.length;
    final input = await _callInt(_alloc, <Object?>[length], 'lazer_alloc');
    view(input, length).setAll(0, request);
    final output = await _callInt(
      _call,
      <Object?>[input, length],
      'lazer_call',
    );
    final count = await _callInt(_resultLen, const <Object?>[], 'lazer_result_len');
    if (count == 0 || count > maxWasmMessageBytes) {
      throw const FormatException('Invalid WebAssembly result length.');
    }
    final result = view(output, count);
    utf8.decode(result);
    // Copies just the result. The guest still owns (and may reuse) its memory.
    return TransferableTypedData.fromList([result]);
  }
}
