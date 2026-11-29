/// The `host.drm` dispatcher, shared by the native and browser runtimes.
///
/// This lives outside both runtime files on purpose. The native and web
/// runtimes have separate copies of several helpers already, and a DRM
/// primitive that behaves differently depending on which build a listener runs
/// is exactly the kind of divergence that is impossible to diagnose from a bug
/// report. One implementation, both hosts.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'drm_primitives.dart';

/// Runs one `host.drm` request.
///
/// Failures are returned as `{error: <message>}`, never thrown. A Dart
/// exception raised inside a synchronous Lua binding tears the interpreter down
/// instead of surfacing as a catchable Lua error, so a plugin passing a short IV
/// would lose the whole runtime. Returning a value keeps the failure
/// recoverable.
Object? handleDrmRequest(Map<String, dynamic> spec) {
  try {
    return _dispatch(spec);
  } on FormatException catch (failure) {
    return {'error': failure.message};
  } on Object catch (failure) {
    // A programming error in a primitive. Report the type only: the payload may
    // be a content key.
    return {'error': '${failure.runtimeType}'};
  }
}

Object? _dispatch(Map<String, dynamic> spec) {
  final operation = spec['operation'] as String? ?? '';
  final primitives = const DrmPrimitives();
  switch (operation) {
    case 'aes_block':
      {
        final cipher = DrmBlockCipher(
          key: drmBytes(spec['key'], 'key'),
          mode: (spec['mode'] as String? ?? 'cbc').toLowerCase(),
          iv: spec['iv'] == null ? null : drmBytes(spec['iv'], 'iv'),
        );
        return drmEncode(cipher.decrypt(drmBytes(spec['data'], 'data')),
            spec['encoding'] as String?);
      }
    case 'aes_samples':
      {
        // One cipher reused across slices: a content key decrypts thousands of
        // samples and re-deriving round keys each time is the difference
        // between usable and not.
        final cipher = DrmBlockCipher(
          key: drmBytes(spec['key'], 'key'),
          mode: (spec['mode'] as String? ?? 'cbc').toLowerCase(),
          iv: spec['iv'] == null ? null : drmBytes(spec['iv'], 'iv'),
        );
        final slices = spec['samples'];
        if (slices is! List) {
          throw const FormatException('samples must be a list');
        }
        final encoding = spec['encoding'] as String? ?? 'base64';
        return [
          for (final slice in slices)
            drmEncode(cipher.decrypt(drmBytes(slice, 'sample')), encoding)
                .toString(),
        ];
      }
    case 'cenc_sample':
      return _cencSample(spec);
    case 'rsa_decrypt':
      {
        final plain = primitives.rsaDecrypt(
          ciphertext: drmBytes(spec['data'], 'data'),
          modulus: BigInt.parse(spec['modulus'] as String, radix: 16),
          privateExponent: BigInt.parse(
            spec['privateExponent'] as String,
            radix: 16,
          ),
          scheme: (spec['scheme'] as String? ?? 'raw').toLowerCase(),
        );
        return drmEncode(plain, spec['encoding'] as String?);
      }
    case 'aes_cmac':
      return base64Encode(
        primitives.aesCmac(
          key: drmBytes(spec['key'], 'key'),
          data: drmBytes(spec['data'], 'data'),
        ),
      );
    case 'constant_time_equals':
      return primitives.constantTimeEquals(
        drmBytes(spec['a'], 'a'),
        drmBytes(spec['b'], 'b'),
      );
    default:
      throw FormatException('Unknown drm operation: $operation');
  }
}

/// Decrypts one CENC sample.
///
/// CENC does not encrypt a whole sample: `senc` describes, per sample, either a
/// full-block encryption or a list of `(clearBytes, encryptedBytes)` subsamples.
/// The IV is per sample from `senc`, or constant from `tenc`.
///
/// A subsample whose encrypted length is not a multiple of 16 is partially
/// encrypted, so the tail goes through CTR: CENC specifies CTR for the trailing
/// partial block.
Map<String, Object?> _cencSample(Map<String, dynamic> spec) {
  final key = drmBytes(spec['key'], 'key');
  final iv = drmBytes(spec['iv'], 'iv');
  final data = drmBytes(spec['data'], 'data');
  if (iv.length != 8 && iv.length != 16) {
    throw FormatException('CENC IV must be 8 or 16 bytes, got ${iv.length}');
  }
  // CENC IVs are 8 or 16 bytes; CBC needs a full block, so an 8 byte IV is the
  // block IV followed by a zero counter.
  final blockIv = iv.length == 16
      ? iv
      : Uint8List.fromList([...iv, 0, 0, 0, 0, 0, 0, 0, 0]);

  final out = Uint8List.fromList(data);
  final subsamples = spec['subsamples'];
  if (subsamples is List && subsamples.isNotEmpty) {
    var cursor = 0;
    for (final entry in subsamples) {
      if (entry is! List || entry.length < 2) {
        throw const FormatException('subsample must be [clear, encrypted]');
      }
      final clear = (entry[0] as num).toInt();
      final encrypted = (entry[1] as num).toInt();
      if (clear < 0 || encrypted < 0) {
        throw const FormatException('subsample sizes must not be negative');
      }
      cursor += clear;
      if (cursor + encrypted > out.length) {
        throw const FormatException('subsample runs past the sample');
      }
      if (encrypted > 0) {
        _decryptRange(out, cursor, encrypted, key, blockIv);
        cursor += encrypted;
      }
    }
  } else {
    final whole = out.length - (out.length % 16);
    if (whole > 0) _decryptRange(out, 0, whole, key, blockIv);
  }
  return {'data': base64Encode(out), 'encryptedBytes': out.length};
}

/// Decrypts `length` bytes at `offset`, using CBC for the aligned prefix and CTR
/// for a trailing partial block.
void _decryptRange(
  Uint8List buffer,
  int offset,
  int length,
  Uint8List key,
  Uint8List blockIv,
) {
  final cbcLength = length - (length % 16);
  if (cbcLength > 0) {
    final cipher = DrmBlockCipher(key: key, mode: 'cbc', iv: blockIv);
    final slice = Uint8List.sublistView(buffer, offset, offset + cbcLength);
    buffer.setRange(offset, offset + cbcLength, cipher.decrypt(slice));
  }
  final tail = length - cbcLength;
  if (tail > 0) {
    final counter = Uint8List.fromList(blockIv);
    _addToCounter(counter, cbcLength ~/ 16);
    final cipher = DrmBlockCipher(key: key, mode: 'ctr', iv: counter);
    final slice = Uint8List.sublistView(
      buffer,
      offset + cbcLength,
      offset + length,
    );
    buffer.setRange(
      offset + cbcLength,
      offset + length,
      cipher.decrypt(slice),
    );
  }
}

/// Adds `value` to the low 64 bits of a 128 bit big-endian counter.
void _addToCounter(Uint8List counter, int value) {
  var carry = value;
  for (var i = counter.length - 1; i >= 8 && carry > 0; i--) {
    final sum = counter[i] + (carry & 0xFF);
    counter[i] = sum & 0xFF;
    carry = (carry >> 8) + (sum >> 8);
  }
}

/// Reads a binary field given as base64 or hex.
///
/// An explicit `hex:` / `b64:` prefix always wins. An unprefixed value is read
/// as hex when it is a run of hex digits long enough that base64 is implausible
/// (`2b7e1516…`), and as base64 otherwise.
///
/// The length threshold matters: a zero-filled buffer encodes to `AAAA…`, which
/// is also a valid hex string. Guessing hex there halves the payload, and the
/// corruption only surfaces later as a truncated decrypt.
Uint8List drmBytes(Object? value, String field) {
  if (value is Uint8List) return value;
  if (value is List) return Uint8List.fromList(value.cast<int>());
  if (value is! String) {
    throw FormatException('$field must be base64 or hex');
  }
  if (value.isEmpty) return Uint8List(0);
  if (value.startsWith('hex:')) return _hexToBytes(value.substring(4));
  if (value.startsWith('b64:')) return base64Decode(value.substring(4));
  final isHex = value.length.isEven && RegExp(r'^[0-9a-fA-F]+$').hasMatch(value);
  // 32 hex chars is 16 bytes, the smallest AES input worth calling hex; a
  // shorter all-hex string is far more likely to be base64.
  if (isHex && value.length >= 32) return _hexToBytes(value);
  return base64Decode(value);
}

Uint8List _hexToBytes(String text) {
  if (text.length.isOdd) {
    throw const FormatException('hex payload must have an even length');
  }
  final out = Uint8List(text.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(text.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Object drmEncode(Uint8List bytes, String? encoding) {
  switch (encoding) {
    case 'hex':
      return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    case 'list':
      return bytes.toList();
    default:
      return base64Encode(bytes);
  }
}
