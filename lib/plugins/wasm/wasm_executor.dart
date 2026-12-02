import 'dart:async';
import 'dart:typed_data';

import 'wasm_executor_io.dart'
    if (dart.library.js_interop) 'wasm_executor_web.dart'
    as platform;
import 'wasm_module_policy.dart';

/// Host side of the optional `lazer.host_call` import.
///
/// [operation] is a `host.*` name (`http`, `storage_get`, `add_setting`, ...);
/// [args] is the UTF-8 JSON object the guest passed. The returned bytes are the
/// UTF-8 JSON value the guest receives.
typedef WasmHostCall = Future<Uint8List> Function(
  String operation,
  Uint8List args,
);

enum _Phase { fresh, starting, ready, calling, closed }

/// Owns one plugin instance. A trap, deadline, or [close] ends its lifetime.
final class WasmExecutor {
  late final _worker = platform.WasmWorker(_reply, _failure, _hostCall);
  final _clock = Stopwatch();
  Stopwatch? _endpointWall;
  Duration _endpointWallLimit = Duration.zero;
  _Phase _phase = _Phase.fresh;
  Completer<Uint8List?>? _pending;
  Timer? _guard;
  Duration _budget = Duration.zero;
  WasmHostCall? _hostHandler;

  /// Completes after shutdown, including a native isolate still being spawned.
  Future<void> get settled => _worker.settled;

  Future<void> start(
    Uint8List module,
    Duration timeout, {
    WasmHostCall? hostCall,
  }) async {
    if (_phase != _Phase.fresh) {
      throw StateError('A WasmExecutor can only be started once.');
    }
    _phase = _Phase.starting;
    _hostHandler = hostCall;
    await _dispatch(timeout, () {
      if (module.isEmpty || module.length > maxWasmModuleBytes) {
        throw const FormatException('Invalid WebAssembly module size.');
      }
      _worker.start(module, hasHostCall: hostCall != null);
    });
  }

  Future<Uint8List> call(Uint8List request, Duration timeout, {Duration? endpointWallLimit}) async {
    if (_phase != _Phase.ready) {
      throw StateError('The WebAssembly instance is not ready for a call.');
    }
    _phase = _Phase.calling;
    _endpointWallLimit = endpointWallLimit ?? Duration.zero;
    _endpointWall = endpointWallLimit == null ? null : (Stopwatch()..start());
    final limit = endpointWallLimit != null && endpointWallLimit < timeout ? endpointWallLimit : timeout;
    return (await _dispatch(limit, () {
      if (request.length > maxWasmMessageBytes) {
        throw const FormatException('WebAssembly request is too large.');
      }
      _worker.call(request);
    }))!;
  }

  Future<Uint8List> _hostCall(String operation, Uint8List args) async {
    final handler = _hostHandler;
    if (handler == null) {
      throw const FormatException('This module has no host bridge.');
    }
    final wall = _endpointWall;
    if (wall == null || operation != 'endpoint_http') return handler(operation, args);
    if (_clock.elapsed >= _budget || wall.elapsed >= _endpointWallLimit) {
      _timeOut();
      throw TimeoutException('WebAssembly operation exceeded its deadline.');
    }
    // The guest is suspended on I/O or an origin confirmation. Keep both a
    // cumulative guest execution limit and an absolute wall-clock limit.
    _clock.stop();
    _guard?.cancel();
    _guard = Timer(_endpointWallLimit - wall.elapsed, _timeOut);
    try {
      return await handler(operation, args);
    } finally {
      if (_phase == _Phase.calling && identical(wall, _endpointWall)) {
        _clock.start();
        _guard?.cancel();
        final guestLeft = _budget - _clock.elapsed;
        final wallLeft = _endpointWallLimit - wall.elapsed;
        _guard = Timer(guestLeft < wallLeft ? guestLeft : wallLeft, _timeOut);
      }
    }
  }

  Future<Uint8List?> _dispatch(Duration timeout, void Function() send) {
    final pending = _pending = Completer<Uint8List?>();
    _budget = timeout;
    _clock
      ..reset()
      ..start();
    if (timeout <= Duration.zero) {
      _timeOut();
    } else {
      _guard = Timer(timeout, _timeOut);
      try {
        send();
        if (_clock.elapsed >= timeout) _timeOut();
      } catch (error, stack) {
        _failure(error, stack);
      }
    }
    return pending.future;
  }

  void _reply(Uint8List? bytes) {
    if (_phase == _Phase.closed) return;
    // A reply may have been queued before the timer got CPU time.
    final wall = _endpointWall;
    if (_clock.elapsed >= _budget || (wall != null && wall.elapsed >= _endpointWallLimit)) {
      return _timeOut();
    }
    if (!((_phase == _Phase.starting && bytes == null) ||
        (_phase == _Phase.calling &&
            bytes != null &&
            bytes.isNotEmpty &&
            bytes.length <= maxWasmMessageBytes))) {
      return _stop(
        StateError('Invalid WebAssembly worker reply.'),
        StackTrace.current,
      );
    }
    _clearDeadline();
    _phase = _Phase.ready;
    final pending = _pending!;
    _pending = null;
    pending.complete(bytes);
  }

  void _failure(Object error, StackTrace stack) {
    if (_clock.isRunning && _clock.elapsed >= _budget) return _timeOut();
    _stop(error, stack);
  }

  void _timeOut() => _stop(
    TimeoutException('WebAssembly operation exceeded its deadline.', _budget),
    StackTrace.current,
  );

  void _clearDeadline() {
    _endpointWall?.stop();
    _endpointWall = null;
    _guard?.cancel();
    _guard = null;
    _clock.stop();
  }

  void _stop(Object error, StackTrace stack) {
    if (_phase == _Phase.closed) return;
    _phase = _Phase.closed;
    _clearDeadline();
    final pending = _pending;
    _pending = null;
    try {
      _worker.close();
    } finally {
      pending?.completeError(error, stack);
    }
  }

  /// Immediately cancels a pending start or call. Idempotent.
  void close() =>
      _stop(StateError('WebAssembly executor closed.'), StackTrace.current);
}
