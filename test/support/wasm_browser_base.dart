import 'dart:js_interop';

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
  return base.remove;
}
