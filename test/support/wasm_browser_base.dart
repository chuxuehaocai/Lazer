import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

@JS('document')
external _Document get _document;

extension type _Document(JSObject _) implements JSObject {
  external _Element? get head;
  external String get baseURI;
  external _Element createElement(String tag);
}

extension type _Element(JSObject _) implements JSObject {
  external void setAttribute(String name, String value);
  external void prepend(_Element element);
  external void remove();
}

void Function() installWorkerBase(String path) {
  final now = Uri.parse(_document.baseURI);
  final uri = now.resolve(path);
  if (uri.origin != now.origin || !uri.path.endsWith('/')) {
    throw ArgumentError('The Worker fixture must be a same-origin directory.');
  }
  final base = _document.createElement('base')
    ..setAttribute('href', uri.toString());
  _document.head!.prepend(base);
  return () => base.remove();
}

Future<Uint8List?> readBrowserConsoleImage(String key) async {
  final ready = Completer<web.IDBDatabase>();
  final open = web.window.indexedDB.open('lazer-console-images-v1', 1);
  open.onsuccess = ((web.Event _) => ready.complete(
    open.result as web.IDBDatabase,
  )).toJS;
  open.onerror = ((web.Event _) => ready.completeError(
    StateError('Open failed'),
  )).toJS;
  final db = await ready.future;
  try {
    final read = Completer<JSUint8Array?>();
    final request = db
        .transaction('images'.toJS)
        .objectStore('images')
        .get(key.toJS);
    request.onsuccess = ((web.Event _) => read.complete(
      request.result as JSUint8Array?,
    )).toJS;
    request.onerror = ((web.Event _) => read.completeError(
      StateError('Read failed'),
    )).toJS;
    return (await read.future)?.toDart;
  } finally {
    db.close();
  }
}
