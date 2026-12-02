import 'dart:typed_data';

void Function() installWorkerBase(String path) =>
    throw UnsupportedError('The browser fixture needs a document.');

Future<Uint8List?> readBrowserConsoleImage(String key) =>
    throw UnsupportedError('The browser fixture needs IndexedDB.');
