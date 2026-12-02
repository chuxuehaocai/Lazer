import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:web/web.dart' as web;

import 'wasm_console.dart';

// Keep large images outside localStorage. A committed IDB transaction survives
// the WebKit process swap when the terminal enters cross-origin isolation.
Future<web.IDBDatabase> _database() {
  final ready = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open('lazer-console-images-v1', 1);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('images');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    ready.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    ready.completeError(
      StateError(request.error?.message ?? 'Cannot open kernel storage'),
    );
  }).toJS;
  return ready.future;
}

Future<void> _write(String id, Uint8List? image) async {
  final db = await _database();
  try {
    final tx = db.transaction('images'.toJS, 'readwrite');
    final store = tx.objectStore('images');
    final key = '$id/$wasmConsoleImageSha256'.toJS;
    final done = Completer<void>();
    tx.oncomplete = ((web.Event _) => done.complete()).toJS;
    tx.onabort = ((web.Event _) {
      done.completeError(
        StateError(tx.error?.message ?? 'Could not save kernel image'),
      );
    }).toJS;
    if (image == null) {
      store.delete(key);
    } else {
      store.put(image.toJS, key);
    }
    await done.future;
  } finally {
    db.close();
  }
}

Future<void> storeConsoleImage(String id, Uint8List image) => _write(id, image);
Future<void> removeConsoleImage(String id) => _write(id, null);

WasmConsoleSession prepareWasmConsole(
  String id,
  WasmConsoleSpec spec,
  String language,
) {
  final uri = Uri.parse(web.document.baseURI)
      .resolve('assets/assets/wasm_console/index.html')
      .replace(fragment: spec.fragment(id, language));
  return WasmConsoleSession(uri);
}
