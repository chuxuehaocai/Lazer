import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/plugins/wasm/wasm_executor.dart';
import 'package:lazer_nextgen/plugins/wasm_plugin_runtime.dart';

import 'wasm_module.dart';

const _long = Duration(seconds: 8);
final _ping = utf8.encode('{"operation":"ping","args":{}}');

void wasmExecutionTests() {
  late WasmExecutor executor;
  setUp(() => executor = WasmExecutor());
  tearDown(() async {
    executor.close();
    await executor.settled.timeout(_long);
  });

  test('JSON calls carry the actual operation and Unicode arguments', () async {
    final runtime = WasmPluginRuntime(
      moduleBytes: wasmModule(),
      timeout: _long,
    );
    addTearDown(runtime.shutdown);
    await runtime.start();
    for (final (operation, args) in [
      ('search', {'query': 'harbor', 'limit': 3}),
      (
        'song',
        {
          'id': '\u591c\u66f2',
          'options': [true, null],
        },
      ),
    ]) {
      expect(await runtime.invoke(operation, args), {
        'operation': operation,
        'args': args,
      });
    }
  });

  test(
    'guest reuse of address zero does not mutate an earlier response',
    () async {
      await executor.start(wasmModule(inputPointer: 0), _long);
      final first = await executor.call(_ping, _long);
      final second = utf8.encode('{"query":"different"}');
      expect(await executor.call(second, _long), second);
      expect(first, _ping);
    },
  );

  for (final stage in WasmGrowth.values) {
    test(
      'memory.grow in ${stage.name} is visible before the next host copy',
      () async {
        await executor.start(wasmModule(growth: stage), _long);
        final value = await executor.call(_ping, _long);
        expect(value, stage == WasmGrowth.alloc ? _ping : utf8.encode('7'));
      },
    );
  }

  for (final (label, bytes) in [
    ('invalid UTF-8', wasmModule(output: [0xc3, 0x28])),
    ('negative output address', wasmModule(outputPointer: -1, outputLength: 1)),
    (
      'output past linear memory',
      wasmModule(outputPointer: 65535, outputLength: 2),
    ),
    ('empty response', wasmModule(outputLength: 0)),
    (
      'response over 256 KiB',
      wasmModule(
        minPages: 5,
        maxPages: 5,
        outputPointer: 0,
        outputLength: 256 * 1024 + 1,
      ),
    ),
  ]) {
    test(
      '$label ends the instance rather than returning partial bytes',
      () async {
        await executor.start(bytes, _long);
        await expectLater(executor.call(_ping, _long), throwsFormatException);
        await executor.settled.timeout(_long);
        await expectLater(executor.call(_ping, _long), throwsStateError);
      },
    );
  }

  test(
    'valid UTF-8 with malformed JSON never becomes a plugin result',
    () async {
      final runtime = WasmPluginRuntime(
        moduleBytes: wasmModule(output: utf8.encode('{')),
        timeout: _long,
      );
      addTearDown(runtime.shutdown);
      await runtime.start();
      await expectLater(runtime.invoke('search'), throwsFormatException);
      await runtime.settled.timeout(_long);
      await expectLater(
        runtime.invoke('search'),
        throwsA(isA<PluginException>()),
      );
    },
  );

  test(
    'the 256 KiB request limit is inclusive even when memory has room',
    () async {
      await executor.start(
        wasmModule(minPages: 5, maxPages: 5, output: utf8.encode('0')),
        _long,
      );
      const limit = 256 * 1024;
      final bytes = Uint8List(limit + 1)..fillRange(0, limit + 1, 0x20);
      expect(
        await executor.call(Uint8List.sublistView(bytes, 0, limit), _long),
        utf8.encode('0'),
      );
      await expectLater(executor.call(bytes, _long), throwsFormatException);
    },
  );

  test(
    'a looping call times out, its worker exits and a new instance can run',
    () async {
      await executor.start(wasmModule(loop: true), _long);
      const deadline = Duration(milliseconds: 150);
      final call = executor.call(_ping, deadline);
      await expectLater(
        call,
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'deadline',
            deadline,
          ),
        ),
      ).timeout(_long);
      // Native settled is the VM's onExit acknowledgement, not the earlier timeout.
      await executor.settled.timeout(_long);
      await expectLater(executor.call(_ping, _long), throwsStateError);
      final next = WasmExecutor();
      try {
        await next.start(wasmModule(), _long);
        expect(await next.call(_ping, _long), _ping);
      } finally {
        next.close();
        await next.settled.timeout(_long);
      }
    },
  );

  test(
    'close rejects the in-flight call without waiting for its long deadline',
    () async {
      await executor.start(wasmModule(loop: true), _long);
      final pending = expectLater(
        executor.call(_ping, const Duration(minutes: 1)),
        throwsStateError,
      );
      await expectLater(executor.call(_ping, _long), throwsStateError);
      executor.close();
      executor.close();
      await pending.timeout(_long);
      await executor.settled.timeout(_long);
    },
  );
}
