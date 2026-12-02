import 'dart:convert';
import 'dart:typed_data';

const maxWasmModuleBytes = 2 * 1024 * 1024;
const maxWasmMemoryPages = 256; // Wasm pages are 64 KiB.
const maxWasmTableElements = 4096;
const maxWasmMessageBytes = 256 * 1024;

Never _reject(String reason) => throw FormatException('Wasm: $reason');

/// Admission profile shared by both engines. Their native validators still
/// type-check code. Bound declarations *before* either engine can expand a
/// compressed count (locals, initial memory/table, branch vectors, etc.).
void validateWasmPluginModule(Uint8List bytes) {
  if (bytes.length > maxWasmModuleBytes) _reject('module exceeds 2 MiB');
  final r = _Reader(bytes, 0, bytes.length);
  for (final b in const [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]) {
    if (r.byte() != b) _reject('expected a core WebAssembly v1 module');
  }
  final signatures = <int>[];
  final functions = <int>[];
  final exports = <String, (int, int)>{};
  int lastSection = 0, sections = 0, memories = 0, bodies = 0, locals = 0;
  int importedFunctions = 0;
  var hasHostImport = false;
  int codeBytes = 0;
  while (!r.done) {
    if (++sections > 512) _reject('too many sections');
    final id = r.byte();
    final s = r.slice(r.u32());
    if (id == 0) continue; // Custom sections create no Wasm resources.
    // The optional data-count section precedes code, despite its numeric ID.
    final order = switch (id) {12 => 10, 10 => 11, 11 => 12, _ => id};
    if (order <= lastSection) _reject('duplicate or out-of-order section');
    lastSection = order;
    switch (id) {
      case 1:
        final count = s.count(4096);
        for (var i = 0; i < count; i++) {
          if (s.byte() != 0x60) _reject('only scalar function types are supported');
          final arity = s.count(64);
          var i32 = true;
          for (var p = 0; p < arity; p++) {
            if (s.scalar() != 0x7f) i32 = false;
          }
          final n = s.count(16);
          for (var j = 0; j < n; j++) {
            if (s.scalar() != 0x7f) i32 = false;
          }
          signatures.add(i32 && n == 1 ? arity : -1);
        }
      case 2:
        final count = s.count(1);
        if (count > 1) _reject('at most one host import is allowed');
        for (var i = 0; i < count; i++) {
          final module = s.name();
          final field = s.name();
          final kind = s.byte();
          if (kind != 0 || module != 'lazer' || field != 'host_call') {
            _reject('only lazer.host_call may be imported');
          }
          final type = s.u32();
          if (type >= signatures.length || signatures[type] != 6) {
            _reject('lazer.host_call must take six i32 arguments and return i32');
          }
          hasHostImport = true;
          importedFunctions++;
        }
      case 3:
        final count = s.count(4096);
        for (var i = 0; i < count; i++) {
          final type = s.u32();
          if (type >= signatures.length) _reject('invalid function type index');
          functions.add(signatures[type]);
        }
      case 4:
        if (s.count(1) != 0) {
          if (s.byte() != 0x70) _reject('only a funcref table is supported');
          s.limits(maxWasmTableElements);
        }
      case 5:
        memories = s.count(1);
        if (memories != 1) _reject('one defined wasm32 memory is required');
        s.limits(maxWasmMemoryPages);
      case 6:
        final count = s.count(1024);
        for (var i = 0; i < count; i++) {
          s.scalar();
          if (s.byte() > 1) _reject('invalid global mutability');
          s.constant();
        }
      case 7:
        final count = s.count(1024);
        for (var i = 0; i < count; i++) {
          final name = s.name();
          if (exports.containsKey(name)) _reject('duplicate export');
          exports[name] = (s.byte(), s.u32());
        }
      case 8:
        // A start section runs before the host can answer a call: the guest's
        // allocator buffer is not assigned yet at that point.
        if (hasHostImport) _reject('a start section cannot use lazer.host_call');
        s.u32();
      case 9:
        final count = s.count(1024);
        var elements = 0;
        for (var i = 0; i < count; i++) {
          final mode = s.u32();
          if (mode > 3) _reject('unsupported element segment');
          if (mode == 2) s.u32();
          if (mode == 0 || mode == 2) s.constant();
          if (mode != 0 && s.byte() != 0) _reject('invalid element kind');
          final n = s.count(maxWasmTableElements - elements);
          elements += n;
          for (var k = 0; k < n; k++) { s.u32(); }
        }
      case 12:
        s.count(4096);
      case 10:
        bodies = s.count(4096);
        if (bodies != functions.length) _reject('function/code count mismatch');
        for (var i = 0; i < bodies; i++) {
          final size = s.u32();
          codeBytes += size;
          if (codeBytes > 512 * 1024) _reject('code exceeds 512 KiB');
          final body = s.slice(size);
          final groups = body.count(1024);
          var perFunction = 0;
          for (var j = 0; j < groups; j++) {
            perFunction += body.count(1024 - perFunction);
            body.scalar();
          }
          locals += perFunction;
          if (locals > 65536) _reject('too many function locals');
          body.instructions();
        }
      case 11:
        final count = s.count(4096);
        for (var i = 0; i < count; i++) {
          final mode = s.u32();
          if (mode > 2) _reject('invalid data segment');
          if (mode == 2) s.u32();
          if (mode != 1) s.constant();
          s.skip(s.u32());
        }
      default:
        _reject('unsupported core section $id');
    }
    if (!s.done) _reject('trailing section data');
  }
  if (memories != 1 || exports['memory'] != (2, 0)) {
    _reject('missing exported memory');
  }
  if (bodies != functions.length) _reject('missing function bodies');
  for (final (name, arity) in const [
    ('lazer_alloc', 1), ('lazer_call', 2), ('lazer_result_len', 0),
  ]) {
    final e = exports[name];
    final index = e == null ? -1 : e.$2 - importedFunctions;
    if (e == null ||
        e.$1 != 0 ||
        index < 0 ||
        index >= functions.length ||
        functions[index] != arity) {
      _reject('missing or incompatible export: $name');
    }
  }
}

class _Reader {
  _Reader(this.bytes, this.pos, this.end);
  final Uint8List bytes;
  int pos;
  final int end;
  bool get done => pos == end;
  int byte() {
    if (pos >= end) _reject('truncated module');
    return bytes[pos++];
  }

  void skip(int n) {
    if (n > end - pos) _reject('truncated payload');
    pos += n;
  }

  _Reader slice(int n) {
    final start = pos;
    skip(n);
    return _Reader(bytes, start, pos);
  }

  int u32() {
    var value = 0, weight = 1;
    for (var i = 0; i < 5; i++, weight *= 128) {
      final b = byte();
      if (i == 4 && b > 15) _reject('invalid u32');
      value += (b & 127) * weight;
      if (b < 128) return value;
    }
    _reject('invalid u32');
  }

  int count(int max) {
    final n = u32();
    if (n > max) _reject('declaration exceeds plugin limits');
    return n;
  }

  void leb(int maxBytes) {
    for (var i = 0; i < maxBytes; i++) {
      if (byte() < 128) return;
    }
    _reject('invalid integer');
  }

  int scalar() {
    final t = byte();
    if (t < 0x7c || t > 0x7f) _reject('non-scalar value type');
    return t;
  }

  String name() {
    final n = count(1024), start = pos;
    skip(n);
    return utf8.decode(Uint8List.sublistView(bytes, start, pos));
  }

  void limits(int max) {
    if (u32() != 1) _reject('expected explicit non-shared 32-bit limits');
    final min = count(max), declaredMax = count(max);
    if (min > declaredMax) _reject('invalid limits');
  }

  void constant() {
    switch (byte()) {
      case 0x41: leb(5);
      case 0x42: leb(10);
      case 0x43: skip(4);
      case 0x44: skip(8);
      default: _reject('unsupported initializer');
    }
    if (byte() != 0x0b) _reject('unterminated initializer');
  }

  // Walk immediate boundaries, not raw byte patterns: constants and data can
  // contain any byte. Only allow scalar core code and bounded bulk operations;
  // e.g. GC allocations are not charged to the module's linear-memory limit.
  void instructions() {
    var depth = 1;
    while (!done) {
      final op = byte();
      switch (op) {
        case 0x02 || 0x03 || 0x04:
          if (++depth > 256) _reject('control nesting exceeds limit');
          leb(5);
        case 0x0b:
          if (--depth == 0 && !done) _reject('invalid function end');
        case 0x0c || 0x0d || 0x10 || >= 0x20 && <= 0x26 || 0x3f || 0x40:
          u32();
        case 0x0e:
          final n = count(4096);
          for (var i = 0; i <= n; i++) { u32(); }
        case 0x11:
          u32(); u32();
        case >= 0x28 && <= 0x3e:
          u32(); u32();
        case 0x41: leb(5);
        case 0x42: leb(10);
        case 0x43: skip(4);
        case 0x44: skip(8);
        case 0xfc:
          switch (u32()) {
            case <= 7: break; // Saturating numeric conversions.
            case 8 || 10 || 12 || 14: u32(); u32();
            case 9 || 11 || 13 || 15 || 16 || 17: u32();
            default: _reject('unsupported bulk instruction');
          }
        case 0x00 || 0x01 || 0x05 || 0x0f || 0x1a || 0x1b || >= 0x45 && <= 0xc4:
          break;
        default: _reject('instruction outside Wasm plugin ABI v1');
      }
    }
    if (depth != 0) _reject('unterminated function');
  }
}
