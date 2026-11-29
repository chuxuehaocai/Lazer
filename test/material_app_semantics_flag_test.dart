import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Every MaterialApp in this project — app entry points, secondary windows,
// harnesses and widget tests — draws with `showSemanticsDebugger: false`. The
// debug overlay paints the semantics rectangles over the real interface, and
// with only one of several windows opting in, the app looks different per
// window. Keep the flag explicit instead of relying on the framework default:
// one forgotten constructor is enough to reintroduce the overlay on a window
// nobody exercised by hand.
const List<String> _roots = <String>['lib', 'test', 'tool'];

const String _constructor = 'MaterialApp(';

final RegExp _disabled = RegExp(r'showSemanticsDebugger\s*:\s*false\b');

/// Positions of `MaterialApp(` in [source] that the compiler would see: the
/// scanner skips comments and string literals, so prose and this test's own
/// fixtures never count as constructors.
List<int> _constructorOffsets(String source) {
  final List<int> offsets = <int>[];
  var index = 0;
  while (index < source.length) {
    if (source.startsWith('//', index)) {
      final int newline = source.indexOf('\n', index);
      if (newline == -1) break;
      index = newline + 1;
      continue;
    }
    if (source.startsWith('/*', index)) {
      final int close = source.indexOf('*/', index + 2);
      if (close == -1) break;
      index = close + 2;
      continue;
    }
    final bool raw =
        source[index] == 'r' &&
        index + 1 < source.length &&
        (source[index + 1] == "'" || source[index + 1] == '"');
    final int quoteAt = raw ? index + 1 : index;
    if (source[quoteAt] == "'" || source[quoteAt] == '"') {
      index = _skipLiteral(source, quoteAt, raw: raw);
      continue;
    }
    if (source.startsWith(_constructor, index)) {
      final bool member = index > 0 && _isIdentifierChar(source[index - 1]);
      final bool selector = index > 0 && source[index - 1] == '.';
      if (!member && !selector) offsets.add(index);
      index += _constructor.length;
      continue;
    }
    index += 1;
  }
  return offsets;
}

/// Index just past the string literal that opens at [quoteAt].
int _skipLiteral(String source, int quoteAt, {required bool raw}) {
  final String quote = source[quoteAt];
  final bool triple = source.startsWith(quote * 3, quoteAt);
  final String delimiter = triple ? quote * 3 : quote;
  var index = quoteAt + delimiter.length;
  while (index < source.length) {
    if (!raw && source[index] == r'\') {
      index += 2;
      continue;
    }
    if (source.startsWith(delimiter, index)) {
      return index + delimiter.length;
    }
    // An unterminated single-line literal ends with its line.
    if (!triple && source[index] == '\n') return index;
    index += 1;
  }
  return source.length;
}

bool _isIdentifierChar(String ch) {
  final int unit = ch.codeUnitAt(0);
  return (unit >= 0x30 && unit <= 0x39) ||
      (unit >= 0x41 && unit <= 0x5a) ||
      (unit >= 0x61 && unit <= 0x7a) ||
      unit == 0x5f ||
      unit == 0x24;
}

/// The argument list of the constructor at [offset], bounded by its matching
/// `)` so a flag in a sibling widget is never credited to this one.
String _argumentList(String source, int offset) {
  final int open = source.indexOf('(', offset);
  var index = open;
  var depth = 0;
  while (index < source.length) {
    if (source.startsWith('//', index)) {
      final int newline = source.indexOf('\n', index);
      if (newline == -1) break;
      index = newline + 1;
      continue;
    }
    if (source.startsWith('/*', index)) {
      final int close = source.indexOf('*/', index + 2);
      if (close == -1) break;
      index = close + 2;
      continue;
    }
    final bool raw =
        source[index] == 'r' &&
        index + 1 < source.length &&
        (source[index + 1] == "'" || source[index + 1] == '"');
    final int quoteAt = raw ? index + 1 : index;
    if (source[quoteAt] == "'" || source[quoteAt] == '"') {
      index = _skipLiteral(source, quoteAt, raw: raw);
      continue;
    }
    if (source[index] == '(') {
      depth += 1;
    } else if (source[index] == ')') {
      depth -= 1;
      if (depth == 0) return source.substring(open, index + 1);
    }
    index += 1;
  }
  return source.substring(open);
}

void main() {
  test('every MaterialApp keeps the semantics debugger disabled', () {
    final List<String> violations = <String>[];
    var inspected = 0;
    for (final String root in _roots) {
      final Directory directory = Directory(root);
      if (!directory.existsSync()) continue;
      for (final FileSystemEntity entity in directory.listSync(
        recursive: true,
      )) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final String source = entity.readAsStringSync();
        if (!source.contains(_constructor)) continue;
        for (final int offset in _constructorOffsets(source)) {
          inspected += 1;
          if (_disabled.hasMatch(_argumentList(source, offset))) continue;
          final int line =
              '\n'.allMatches(source.substring(0, offset)).length + 1;
          final String relative = entity.path.replaceAll(r'\', '/');
          violations.add('$relative:$line');
        }
      }
    }
    expect(
      inspected,
      greaterThan(0),
      reason: 'the scan found no MaterialApp at all; the walker is broken',
    );
    expect(
      violations,
      isEmpty,
      reason:
          'These MaterialApp constructors omit `showSemanticsDebugger: false`, '
          'so the semantics rectangle overlay can appear over the interface:\n'
          '${violations.join('\n')}',
    );
  });

  test('the constructor walker ignores comments and string literals', () {
    const String source = '''
// MaterialApp(
/// MaterialApp(
const String label = 'MaterialApp(';
final Widget a = MaterialApp(home: const SizedBox());
final Widget b = MaterialApp(
  showSemanticsDebugger: false,
  home: const Text(')'),
);
''';
    final List<int> offsets = _constructorOffsets(source);
    expect(offsets, hasLength(2));
    expect(_argumentList(source, offsets[0]), isNot(contains('showSemantics')));
    expect(
      _argumentList(source, offsets[1]),
      contains('showSemanticsDebugger: false'),
    );
  });
}
