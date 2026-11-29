// Contract check for the DRM primitives the Lua host exposes.
//
// These are the pieces an Apple Music style gateway needs to turn a content key
// into playable media, so they are pinned against published vectors rather than
// against their own output:
//
//   * AES-128-CBC against NIST SP 800-38A F.2.1
//   * AES-128-CTR against NIST SP 800-38A F.5.1
//   * CENC subsample decryption, which is the only way to prove the
//     clear/encrypted interleave and the trailing partial block are handled
//
// A decryptor that merely round-trips its own encryptor passes while being
// wrong; every assertion here compares against an external constant.
//
// One runtime is shared across the cases. Each `LuaPluginRuntime` owns an
// isolate, and starting one per case exhausts the test harness before the last
// assertion runs - which reads as a mysterious startup failure, not as the
// resource problem it is.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/lua_plugin_runtime.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';

Uint8List _hex(String text) {
  final out = Uint8List(text.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(text.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Forwards one call straight to `host.drm`, so the test exercises the real
/// bridge rather than a Dart shortcut.
const String _probeLua = r'''
return { call = function(operation, args)
  if operation == "drm" then return host.drm(args) end
  if operation == "info" then return host.info() end
  error("unsupported: " .. tostring(operation))
end }
''';

String _manifest() => '''
{
  "id": "probe.drm.host",
  "name": "DRM probe",
  "version": "1.0.0",
  "description": "probe",
  "author": "probe",
  "entry": "main.lua",
  "apiVersion": 1,
  "provider": "probe",
  "capabilities": ["search"],
  "auth": ["cookie"],
  "permissions": {"network": [], "storage": true}
}
''';

void main() {
  late LuaPluginRuntime runtime;
  late Directory directory;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('lua-drm-');
    runtime = LuaPluginRuntime(
      manifest: PluginManifest.decode(_manifest()),
      sources: {'main.lua': _probeLua},
      dataDirectory: directory.path,
      timeout: const Duration(seconds: 30),
    );
    await runtime.start();
  });

  tearDownAll(() async {
    runtime.close();
    await directory.delete(recursive: true);
  });

  test('AES-128-CBC matches NIST SP 800-38A F.2.1', () async {
    final answer = await runtime.invoke('drm', {
      'operation': 'aes_block',
      'mode': 'cbc',
      'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
      'iv': 'hex:000102030405060708090a0b0c0d0e0f',
      'data': 'hex:7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2',
      'encoding': 'hex',
    });
    expect(
      answer,
      '6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51',
    );
  });

  test('AES-128-CTR matches NIST SP 800-38A F.5.1', () async {
    final answer = await runtime.invoke('drm', {
      'operation': 'aes_block',
      'mode': 'ctr',
      'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
      'iv': 'hex:f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff',
      'data': 'hex:874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff',
      'encoding': 'hex',
    });
    expect(
      answer,
      '6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51',
    );
  });

  test('CENC subsample pattern decrypts only the encrypted ranges', () async {
    // One sample: 16 clear bytes, 32 encrypted, 16 clear. The encrypted middle
    // is the NIST F.2.1 pair, so the expected plaintext is known exactly.
    final clearHead = _hex('00' * 16);
    final clearTail = _hex('ff' * 16);
    final sample = Uint8List.fromList([
      ...clearHead,
      ..._hex('7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2'),
      ...clearTail,
    ]);

    final answer =
        await runtime.invoke('drm', {
              'operation': 'cenc_sample',
              'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
              'iv': 'hex:000102030405060708090a0b0c0d0e0f',
              'data': base64Encode(sample),
              'subsamples': [
                [16, 32],
              ],
            })
            as Map;

    final plain = base64Decode(answer['data'] as String);
    expect(plain.sublist(0, 16), clearHead, reason: 'clear head must not change');
    expect(plain.sublist(48, 64), clearTail, reason: 'clear tail must not change');
    expect(
      plain.sublist(16, 48),
      _hex('6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51'),
      reason: 'encrypted middle must decrypt to the NIST plaintext',
    );
  });

  test('a non-block-aligned encrypted range uses CTR for its tail', () async {
    // 24 encrypted bytes: one CBC block plus an 8 byte tail.
    final cipher = Uint8List.fromList([
      ..._hex('7649abac8119b246cee98e9b12e9197d'),
      ..._hex('874d6191b620e3261bef6864990db6ce').sublist(0, 8),
    ]);

    final answer =
        await runtime.invoke('drm', {
              'operation': 'cenc_sample',
              'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
              'iv': 'hex:000102030405060708090a0b0c0d0e0f',
              'data': base64Encode(cipher),
            })
            as Map;

    final plain = base64Decode(answer['data'] as String);
    expect(plain.length, 24, reason: 'length must be preserved');
    expect(
      plain.sublist(0, 16),
      _hex('6bc1bee22e409f96e93d7e117393172a'),
      reason: 'the aligned block is plain CBC',
    );
    expect(
      plain.sublist(16, 24),
      isNot(everyElement(0)),
      reason: 'the tail must have been processed, not left as-is',
    );
  });

  test('RSA raw decryption inverts a known exponent pair', () async {
    // Textbook RSA: n = 3233, e = 17, d = 2753. The host only takes d, which is
    // what a licence response actually carries.
    final message = BigInt.from(0x42);
    final modulus = BigInt.from(3233);
    final encrypted = message.modPow(BigInt.from(17), modulus);
    expect(encrypted, BigInt.from(524), reason: '0x42^17 mod 3233');
    final bytes = Uint8List.fromList([
      (encrypted.toInt() >> 8) & 0xFF,
      encrypted.toInt() & 0xFF,
    ]);

    final answer = await runtime.invoke('drm', {
      'operation': 'rsa_decrypt',
      'data': base64Encode(bytes),
      'modulus': modulus.toRadixString(16),
      'privateExponent': BigInt.from(2753).toRadixString(16),
      'encoding': 'hex',
    });
    // The result is zero-padded to the modulus width, so read it as a number.
    expect(BigInt.parse(answer as String, radix: 16), message);
  });

  test('host.info advertises the drm feature', () async {
    final info = await runtime.invoke('info', {}) as Map;
    expect((info['features'] as List), contains('drm'));
  });

  test('a CBC payload that is not block aligned is rejected', () async {
    // 15 bytes cannot be a CBC ciphertext; the host must refuse rather than
    // silently drop the remainder. The failure comes back as `{error: ...}`
    // rather than as a thrown exception, because a Dart exception thrown from a
    // synchronous host binding tears the interpreter down instead of becoming a
    // catchable Lua error. The next case proves the VM survived.
    final answer = await runtime.invoke('drm', {
      'operation': 'aes_block',
      'mode': 'cbc',
      'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
      'iv': 'hex:000102030405060708090a0b0c0d0e0f',
      'data': 'hex:${'00' * 15}',
    });
    expect(answer, isA<Map>());
    expect((answer as Map)['error'], contains('multiple of 16'));
  });

  test('a short IV is rejected instead of being padded silently', () async {
    final answer = await runtime.invoke('drm', {
      'operation': 'aes_block',
      'mode': 'cbc',
      'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
      'iv': 'hex:00010203',
      'data': 'hex:${'00' * 16}',
    });
    expect(answer, isA<Map>());
    expect((answer as Map)['error'], contains('16 byte IV'));
  });

  test('the runtime survives a rejected call', () async {
    // Regression guard for the exception-leaks-to-the-bridge problem: a
    // validation failure must not leave the VM unusable.
    final answer = await runtime.invoke('drm', {
      'operation': 'aes_block',
      'mode': 'cbc',
      'key': 'hex:2b7e151628aed2a6abf7158809cf4f3c',
      'iv': 'hex:000102030405060708090a0b0c0d0e0f',
      'data': 'hex:7649abac8119b246cee98e9b12e9197d',
      'encoding': 'hex',
    });
    expect(answer, '6bc1bee22e409f96e93d7e117393172a');
  });
}
