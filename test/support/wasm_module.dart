import 'dart:convert';
import 'dart:typed_data';

enum WasmGrowth { alloc, resultLength }

/// A real MVP module, with no compiler dependency. Normally `call` echoes its
/// input and `result_len` returns the byte count saved in its mutable global.
Uint8List wasmModule({
  WasmGrowth? growth,
  int inputPointer = 256,
  List<int>? output,
  int? outputPointer,
  int? outputLength,
  int minPages = 1,
  int? maxPages = 2,
  bool wrongAllocType = false,
  bool hostImport = false,
  bool loop = false,
}) {
  List<int> section(int id, List<int> bytes) => [
    id,
    ..._u(bytes.length),
    ...bytes,
  ];
  List<int> name(String text) => [..._u(text.length), ...ascii.encode(text)];
  List<int> entry(String text, int kind, int index) => [
    ...name(text),
    kind,
    index,
  ];
  List<int> body(List<int> opcodes) => [
    ..._u(opcodes.length + 2),
    0,
    ...opcodes,
    0x0b,
  ];
  List<int> constant(int n) => [0x41, ..._i(n)];
  final grow = [
    ...constant(1),
    0x40,
    0,
  ]; // memory.grow(1) returns previous pages.
  final first = hostImport ? 1 : 0;
  return Uint8List.fromList([
    0,
    97,
    115,
    109,
    1,
    0,
    0,
    0,
    ...section(1, [
      3,
      0x60, 1, 0x7f, 1, 0x7f, // (i32) -> i32
      0x60, 2, 0x7f, 0x7f, 1, 0x7f, // (i32, i32) -> i32
      0x60, 0, 1, 0x7f, // () -> i32
    ]),
    if (hostImport)
      ...section(2, [1, ...name('fixture'), ...name('clock'), 0, 2]),
    ...section(3, [3, wrongAllocType ? 1 : 0, 1, 2]),
    ...section(5, [
      1,
      if (maxPages == null) ...[
        0,
        ..._u(minPages),
      ] else ...[
        1,
        ..._u(minPages),
        ..._u(maxPages),
      ],
    ]),
    ...section(6, [1, 0x7f, 1, ...constant(0), 0x0b]),
    ...section(7, [
      4,
      ...entry('memory', 2, 0),
      ...entry('lazer_alloc', 0, first),
      ...entry('lazer_call', 0, first + 1),
      ...entry('lazer_result_len', 0, first + 2),
    ]),
    ...section(10, [
      3,
      ...body(
        growth == WasmGrowth.alloc
            ? [...grow, ...constant(16), 0x74]
            : constant(inputPointer),
      ),
      ...body([
        if (loop) ...[0x03, 0x40, 0x0c, 0, 0x0b], // loop { br 0 }
        0x20, 1, 0x24, 0, // global[0] = input byte length
        if (growth == WasmGrowth.resultLength)
          ...constant(65536)
        else if (outputPointer != null || output != null)
          ...constant(outputPointer ?? 16)
        else ...[
          0x20,
          0,
        ],
      ]),
      ...body(
        growth == WasmGrowth.resultLength
            ? [
                ...grow,
                0x1a,
                ...constant(65536),
                ...constant(55),
                0x3a,
                0,
                0, // Store ASCII '7' on the new page.
                ...constant(1),
              ]
            : outputLength != null || output != null
            ? constant(outputLength ?? output!.length)
            : [0x23, 0],
      ),
    ]),
    if (output != null)
      ...section(11, [
        1,
        0,
        ...constant(16),
        0x0b,
        ..._u(output.length),
        ...output,
      ]),
  ]);
}

List<int> _u(int value) {
  final bytes = <int>[];
  do {
    final part = value & 127;
    value >>= 7;
    bytes.add(part | (value != 0 ? 128 : 0));
  } while (value != 0);
  return bytes;
}

List<int> _i(int value) {
  final bytes = <int>[];
  while (true) {
    final part = value & 127;
    // Preserve the sign on dart2js as well as on the Dart VM.
    value = value >= 0 ? value ~/ 128 : -((-value + 127) ~/ 128);
    final done =
        (value == 0 && part & 64 == 0) || (value == -1 && part & 64 != 0);
    bytes.add(part | (done ? 0 : 128));
    if (done) return bytes;
  }
}
