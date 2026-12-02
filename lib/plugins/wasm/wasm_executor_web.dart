import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'wasm_module_policy.dart';

typedef _HostHandler = Future<Uint8List> Function(
  String operation,
  Uint8List args,
);

@JS('document.baseURI')
external String get _documentBase;

@JS('Worker')
extension type _Worker._(JSObject _) implements JSObject {
  external factory _Worker(String scriptURL);
  external set onmessage(JSFunction? callback);
  external set onerror(JSFunction? callback);
  external set onmessageerror(JSFunction? callback);
  external void postMessage(JSArray<JSAny?> data, JSArray<JSObject> transfer);
  external void terminate();
}

extension type _MessageEvent._(JSObject _) implements JSObject {
  external JSAny? get data;
}

final class WasmWorker {
  WasmWorker(this._reply, this._fail, this._hostCall);

  final void Function(Uint8List?) _reply;
  final void Function(Object, StackTrace) _fail;
  final _HostHandler _hostCall;
  final _stopped = Completer<void>();
  _Worker? _worker;

  Future<void> get settled => _stopped.future;

  void start(Uint8List module, {required bool hasHostCall}) {
    // Validate the exact private bytes we transfer. Browser reflection does not
    // expose a memory's declared maximum or portable function result types.
    final copy = Uint8List.fromList(module);
    validateWasmPluginModule(copy);
    // web/ files are shipped next to index.html, even when CanvasKit and
    // Flutter assets live in separate content-hashed directories.
    final url = Uri.parse(_documentBase).resolve('lazer_wasm_worker.js');
    final worker = _worker = _Worker(url.toString());
    worker.onmessage = _onMessage.toJS;
    worker.onerror = _onError.toJS;
    worker.onmessageerror = _onError.toJS;
    _post('start', copy);
  }

  void call(Uint8List request) => _post('call', Uint8List.fromList(request));

  void _post(String operation, Uint8List owned) {
    // Only detach our own exact-length buffer, never the caller's backing store.
    final buffer = owned.buffer.toJS;
    _worker!.postMessage(
      <JSAny?>[operation.toJS, buffer].toJS,
      <JSObject>[buffer].toJS,
    );
  }

  void _replyHostResult(int id, Uint8List? bytes, String? error) {
    final buffer = bytes?.buffer.toJS;
    _worker!.postMessage(
      <JSAny?>[
        'hostResult'.toJS,
        id.toJS,
        (bytes != null).toJS,
        bytes != null ? buffer! : error!.toJS,
      ].toJS,
      bytes != null ? <JSObject>[buffer!].toJS : <JSObject>[].toJS,
    );
  }

  void _onMessage(_MessageEvent event) {
    if (_worker == null) return;
    try {
      final data = event.data;
      if (data == null) {
        _reply(null); // Ready.
      } else if (data.isA<JSArrayBuffer>()) {
        _reply((data as JSArrayBuffer).toDart.asUint8List());
      } else if (data.isA<JSString>()) {
        _fail(FormatException((data as JSString).toDart), StackTrace.current);
      } else if (data.isA<JSArray>()) {
        final list = (data as JSArray).toDart;
        if (list.length == 4 &&
            list[0].isA<JSString>() &&
            (list[0]! as JSString).toDart == 'host') {
          final id = (list[1] as JSNumber).toDartInt;
          final operation = (list[2] as JSString).toDart;
          final argsJson = (list[3] as JSString).toDart;
          unawaited(_serveHostCall(id, operation, argsJson));
          return;
        }
        _fail(
          StateError('Invalid WebAssembly worker message.'),
          StackTrace.current,
        );
      } else {
        _fail(
          StateError('Invalid WebAssembly worker message.'),
          StackTrace.current,
        );
      }
    } catch (error, stack) {
      _fail(error, stack);
    }
  }

  Future<void> _serveHostCall(int id, String operation, String argsJson) async {
    try {
      final result = await _hostCall(
        operation,
        Uint8List.fromList(utf8.encode(argsJson)),
      );
      _replyHostResult(id, result, null);
    } catch (error) {
      final text = '$error';
      _replyHostResult(
        id,
        null,
        text.length > 256 ? '${text.substring(0, 256)}...' : text,
      );
    }
  }

  void _onError(JSObject event) {
    _fail(
      StateError('Could not load or communicate with the WebAssembly worker.'),
      StackTrace.current,
    );
  }

  void close() {
    final worker = _worker;
    _worker = null;
    if (worker != null) {
      worker.onmessage = null;
      worker.onerror = null;
      worker.onmessageerror = null;
      worker.terminate(); // DedicatedWorker has no exit acknowledgement event.
    }
    if (!_stopped.isCompleted) _stopped.complete();
  }
}
