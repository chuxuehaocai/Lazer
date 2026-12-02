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

  // Expose the suspended frame only to the embedding Dart host. The optional
  // hook returns a Future exclusively when a debugger actually stops the VM.
  if (!source.contains('get inspectionStack')) {
    const stackField = 'LuaStack? _stack = LuaStack();';
    source = _replaceOnce(source, stackField, '''$stackField
  LuaStack? get inspectionStack => _stack;
  Future<void>? Function(String, LuaStack)? inspectionHook;''', path);
    const fetchSite = '''      while (true) {
        final instruction = fetch();''';
    source = _replaceOnce(source, fetchSite, '''      while (true) {
        final stop = inspectionHook?.call('instruction', newStack);
        if (stop != null) await stop;
        final instruction = fetch();''', path);
    const returnSite = """        if (opcode.name == 'RETURN') break;
      }
    } finally {""";
    source = _replaceOnce(
      source,
      returnSite,
      """        if (opcode.name == 'RETURN') break;
      }
      inspectionHook?.call('return', newStack);
    } catch (_) {
      inspectionHook?.call('exception', newStack);
      rethrow;
    } finally {""",
      path,
    );
  }

  if (!source.contains('inspectionFailure;')) {
    const hook = 'Future<void>? Function(String, LuaStack)? inspectionHook;';
    source = _replaceOnce(
      source,
      hook,
      '$hook\n  void Function(Object, LuaStack)? inspectionFailure;',
      path,
    );
    const failure = """    } catch (_) {
      inspectionHook?.call('exception', newStack);""";
    source = _replaceOnce(source, failure, """    } catch (error) {
      inspectionFailure?.call(error, newStack);
      inspectionHook?.call('exception', newStack);""", path);
  }

  if (!source.contains('instructionResult = c.dartFunc!.call(this);')) {
    const originalSync = '''    int r = c.dartFunc!.call(this);
    _popLuaStack();''';
    const patchedSync = '''    int instructionResult;
    try {
      instructionResult = c.dartFunc!.call(this);
    } finally {
      // A synchronous host binding may throw. Always restore the caller stack
      // so a protected Lua call can turn that exception into a Lua error.
      _popLuaStack();
    }''';
    source = _replaceOnce(source, originalSync, patchedSync, path);
    source = _replaceFirst(
      source,
      'newStack.popN(r)',
      'newStack.popN(instructionResult)',
      path,
    );
  }

  if (!source.contains(
    'instructionResult = await c.dartFuncAsync!.call(this);',
  )) {
    const originalAsync = '''    int r = await c.dartFuncAsync!.call(this);
    _popLuaStack();''';
    const patchedAsync = '''    int instructionResult;
    try {
      instructionResult = await c.dartFuncAsync!.call(this);
    } finally {
      _popLuaStack();
    }''';
    source = _replaceOnce(source, originalAsync, patchedAsync, path);
    source = _replaceFirst(
      source,
      'newStack.popN(r)',
      'newStack.popN(instructionResult)',
      path,
    );
  }
  file.writeAsStringSync(source);
}

void _patchStringLibrary(String path) {
  final file = File(path);
  final source = file.readAsStringSync();
  if (source.contains("ls.pushString(s.split('').reversed.join());")) return;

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
  file.writeAsStringSync(_replaceOnce(source, original, replacement, path));
}

String _replaceFirst(
  String source,
  String original,
  String replacement,
  String path,
) {
  final first = source.indexOf(original);
  if (first < 0) {
    throw StateError(
      'Expected lua_dardo_plus source block was not found: $path',
    );
  }
  return source.replaceRange(first, first + original.length, replacement);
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
