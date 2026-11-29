import 'dart:convert';
import 'dart:io';

const _luaStateFile = 'lib/src/state/lua_state_impl.dart';
const _stringLibraryFile = 'lib/src/stdlib/string_lib.dart';

void main() {
  final packageRoot = _findPackageRoot();
  final luaStatePath = _join(packageRoot, _luaStateFile);
  final stringLibraryPath = _join(packageRoot, _stringLibraryFile);

  _patchLuaState(luaStatePath);
  _patchStringLibrary(stringLibraryPath);
  stdout.writeln('Patched lua_dardo_plus at $packageRoot');
}

String _findPackageRoot() {
  final configFile = File('.dart_tool/package_config.json');
  if (!configFile.existsSync()) {
    throw StateError(
      'Missing .dart_tool/package_config.json; run flutter pub get first.',
    );
  }

  final config =
      jsonDecode(configFile.readAsStringSync()) as Map<String, dynamic>;
  final packages = config['packages'] as List<dynamic>? ?? const [];
  for (final entry in packages) {
    final package = entry as Map<String, dynamic>;
    if (package['name'] != 'lua_dardo_plus') continue;
    final rootUri = package['rootUri'] as String?;
    if (rootUri == null) break;
    final parsedRoot = Uri.parse(rootUri);
    final resolvedRoot = parsedRoot.isAbsolute
        ? parsedRoot
        : configFile.uri.resolveUri(parsedRoot);
    return resolvedRoot.toFilePath(windows: Platform.isWindows);
  }

  throw StateError('lua_dardo_plus is not present in package_config.json.');
}

String _join(String root, String relative) => Directory(
  root,
).uri.resolve(relative).toFilePath(windows: Platform.isWindows);

void _patchLuaState(String path) {
  final file = File(path);
  var source = file.readAsStringSync();

  // The async closure bridge calls the VM's instruction helpers directly.
  // Hosted lua_dardo_plus exposes them from a separate library, so keep the
  // import in the patch itself and make it idempotent for already-patched
  // caches.
  if (!source.contains("import '../vm/instructions.dart';")) {
    const anchor = "import '../vm/opcodes.dart';";
    source = _replaceOnce(
      source,
      anchor,
      "$anchor\nimport '../vm/instructions.dart';",
      path,
    );
    file.writeAsStringSync(source);
  }

  if (!source.contains('Future<void> _callLuaClosureAsync(')) {
    const callSite = '''      if (c.proto != null) {
        _callLuaClosure(nArgs, nResults, c);
      } else if (c.isAsync) {
      ''';
    const patchedCallSite = '''      if (c.proto != null) {
        await _callLuaClosureAsync(nArgs, nResults, c);
      } else if (c.isAsync) {
      ''';
    source = _replaceOnce(source, callSite, patchedCallSite, path);

    const marker = '''  /// Asynchronously call an async Dart closure.
    ''';
    const asyncLuaClosure =
        '''  /// Run a Lua closure through the async interpreter so nested async
  /// Dart calls keep the closure's registers and stack intact.
  Future<void> _callLuaClosureAsync(int nArgs, int nResults, Closure c) async {
    final nRegs = c.proto!.maxStackSize;
    final nParams = c.proto!.numParams!;
    final newStack = LuaStack()..state = this..closure = c;
    final funcAndArgs = _stack!.popN(nArgs + 1);
    newStack.pushN(funcAndArgs.sublist(1), nParams);
    if (nArgs > nParams && c.proto!.isVararg == 1) {
      newStack.varargs = funcAndArgs.sublist(nParams + 1);
    }
    _pushLuaStack(newStack);
    setTop(nRegs);
    try {
      while (true) {
        final instruction = fetch();
        final opcode = Instruction.getOpCode(instruction);
        if (opcode.name == 'CALL' || opcode.name == 'TAILCALL') {
          final a = Instruction.getA(instruction) + 1;
          final b = Instruction.getB(instruction);
          final count =
              opcode.name == 'TAILCALL' ? 0 : Instruction.getC(instruction);
          final args = Instructions.pushFuncAndArgs(a, b, this);
          await callAsync(args, count - 1);
          Instructions.popResults(a, count, this);
        } else if (opcode.name == 'TFORCALL') {
          final a = Instruction.getA(instruction) + 1;
          final count = Instruction.getC(instruction);
          Instructions.pushFuncAndArgs(a, 3, this);
          await callAsync(2, count);
          Instructions.popResults(a + 3, count + 1, this);
        } else {
          opcode.action!.call(instruction, this);
        }
        if (opcode.name == 'RETURN') break;
      }
    } finally {
      _popLuaStack();
    }
    if (nResults != 0) {
      _stack!.pushN(newStack.popN(newStack.top() - nRegs), nResults);
    }
  }

  /// Asynchronously call an async Dart closure.
    ''';
    source = _replaceOnce(source, marker, asyncLuaClosure, path);
    file.writeAsStringSync(source);
  }
}

void _patchStringLibrary(String path) {
  final file = File(path);
  var source = file.readAsStringSync();
  var changed = false;

  if (!source.contains("ls.pushString(s.split('').reversed.join());")) {
    const original = '''    var strLen = s.length;
    if (strLen > 1) {
      var a = [];
      for (var i = 0; i < strLen; i++) {
        a[i] = s[strLen - 1 - i];
      }
      ls.pushString(a.join());
    }
    ''';
    const replacement = '''    ls.pushString(s.split('').reversed.join());
    ''';
    source = _replaceOnce(source, original, replacement, path);
    changed = true;
  }

  // The hosted gmatch advances `s` with `lastIndexOf(last) + length + 1`.
  // That walks past the end for values like "6:30" (it yields "6", then tries
  // to read past "30"), throwing RangeError inside the Lua call. Lazer wraps
  // that as a plugin failure, so every plugin parsing durations or lyric lines
  // with gmatch breaks. Pre-compute the matches once with Dart's RegExp and
  // hand them out in order instead.
  if (!source.contains('Pre-compute every match once.')) {
    const gmatchOriginal = '''  static int _strGmatch(LuaState ls) {
    var s = ls.checkString(1);
    var pattern = ls.checkString(2);

    Function gmatchAux = (LuaState ls) {
      var captures = match(s, pattern!, 1);
      if (captures != null) {
        String? last;
        for (var i = 0; i < captures.length; i++) {
          ls.pushString(captures[i]);
          if (i == captures.length - 1) {
            last = captures[i];
          }
        }
        s = s!.substring(s!.lastIndexOf(last!) + last.length + 1);
        return captures.length;
      } else {
        return 0;
      }
    };

    ls.pushDartFunction(gmatchAux as int Function(LuaState));
    return 1;
  }''';
    const gmatchReplacement = '''  static int _strGmatch(LuaState ls) {
    final s = ls.checkString(1);
    final pattern = ls.checkString(2);

    // Pre-compute every match once. The upstream implementation advanced `s`
    // with lastIndexOf(last) + length + 1, which walks past the end for values
    // like "6:30" and throws RangeError inside the Lua call.
    final matches = RegExp(pattern!).allMatches(s!).toList();
    var index = 0;

    Function gmatchAux = (LuaState ls) {
      if (index >= matches.length) return 0;
      final match = matches[index++];
      final groups = match.groupCount;
      if (groups == 0) {
        ls.pushString(match.group(0)!);
        return 1;
      }
      for (var i = 1; i <= groups; i++) {
        final group = match.group(i);
        if (group == null) {
          ls.pushNil();
        } else {
          ls.pushString(group);
        }
      }
      return groups;
    };

    ls.pushDartFunction(gmatchAux as int Function(LuaState));
    return 1;
  }''';
    source = _replaceOnce(source, gmatchOriginal, gmatchReplacement, path);
    changed = true;
  }

  if (changed) file.writeAsStringSync(source);
}

String _replaceOnce(
  String source,
  String original,
  String replacement,
  String path,
) {
  final needle = original.trimRight();
  final replacementText = replacement.trimRight();
  final first = source.indexOf(needle);
  if (first < 0) {
    throw StateError(
      'Expected lua_dardo_plus source block was not found: $path',
    );
  }
  final second = source.indexOf(needle, first + needle.length);
  if (second >= 0) {
    throw StateError('Expected source block occurs more than once: $path');
  }
  return source.replaceRange(first, first + needle.length, replacementText);
}
