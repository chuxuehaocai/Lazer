/// Raw block-cipher operations for DRM payloads.
///
/// The Lua `crypto` helper deliberately speaks in text: keys are UTF-8
/// strings, payloads are base64 or hex, and AES always applies PKCS7. That is
/// the right shape for the request signing most providers need, and the wrong
/// shape for everything a DRM layer does:
///
///   * keys are binary, and a content key is exactly 16 raw bytes
///   * payloads are byte ranges inside a media file, not text
///   * PKCS7 must never be applied: content is already block aligned, and
///     stripping or adding padding corrupts every sample after it
///   * CTR needs a 128 bit counter block the caller constructs (Widevine
///     builds it from the sample IV plus a block index)
///
/// So this exposes the primitives directly, over bytes, with no padding and no
/// encoding opinions.
library;

import 'dart:typed_data';

import 'package:pointycastle/export.dart' as pc;

/// Ceiling for one call. Callers stream large payloads in slices instead of
/// asking for one huge buffer, which keeps a plugin from pinning a gigabyte in
/// the isolate.
const int kDrmMaxBytes = 8 * 1024 * 1024;

/// AES key sizes that are accepted without guessing.
const Set<int> _kAesKeySizes = {16, 24, 32};

/// A cipher bound to one key, reusable across calls.
///
/// A content key decrypts thousands of 16 byte blocks, so re-deriving the round
/// keys per call is the difference between usable and not.
class DrmBlockCipher {
  DrmBlockCipher({required this.key, required this.mode, this.iv})
    : _cipher = _build(mode) {
    if (!_kAesKeySizes.contains(key.length)) {
      throw FormatException(
        'AES key must be 16, 24 or 32 bytes, got ${key.length}',
      );
    }
    final start = iv;
    if (mode != 'ecb') {
      if (start == null || start.length != 16) {
        throw FormatException('$mode needs a 16 byte IV, got ${start?.length}');
      }
      _cipher.init(
        false,
        pc.ParametersWithIV(pc.KeyParameter(key), start),
      );
    } else {
      _cipher.init(false, pc.KeyParameter(key));
    }
  }

  final Uint8List key;
  final String mode;
  final Uint8List? iv;
  final pc.BlockCipher _cipher;

  /// pointycastle 4 names CTR by block size and expects the *stream* cipher as
  /// its underlying primitive: `CTRBlockCipher(16, CTRStreamCipher(AES))`.
  static pc.BlockCipher _build(String mode) {
    switch (mode) {
      case 'ecb':
        return pc.AESEngine();
      case 'cbc':
        return pc.CBCBlockCipher(pc.AESEngine());
      case 'ctr':
        return pc.CTRBlockCipher(16, pc.CTRStreamCipher(pc.AESEngine()));
      default:
        throw FormatException('Unknown block cipher mode: $mode');
    }
  }

  int get blockSize => _cipher.blockSize;

  /// Decrypts and returns the plaintext.
  ///
  /// ECB/CBC require a block-aligned input. CTR is a stream mode and accepts
  /// any length, which is why CENC uses it for the trailing partial block.
  Uint8List decrypt(Uint8List input) {
    if (input.length > kDrmMaxBytes) {
      throw const FormatException('Payload too large for one call');
    }
    if (mode != 'ctr' && input.length % blockSize != 0) {
      throw FormatException(
        'CBC/ECB payload must be a multiple of $blockSize bytes, '
        'got ${input.length}',
      );
    }
    final out = Uint8List(input.length);
    if (mode == 'ctr') {
      // StreamCipherAsBlockCipher still processes whole blocks, so the tail is
      // zero-padded, processed, and sliced back to length.
      final padded = Uint8List((input.length + blockSize - 1) ~/ blockSize * blockSize)
        ..setRange(0, input.length, input);
      final processed = Uint8List(padded.length);
      for (var offset = 0; offset < padded.length; offset += blockSize) {
        _cipher.processBlock(padded, offset, processed, offset);
      }
      out.setRange(0, input.length, processed);
      return out;
    }
    for (var offset = 0; offset < input.length; offset += blockSize) {
      _cipher.processBlock(input, offset, out, offset);
    }
    return out;
  }
}

/// The narrow slice of a CDM a content decryptor needs.
///
/// This is intentionally **not** a Widevine client. A real CDM issues a licence
/// challenge, hands it to a server, and only then has a usable key; the
/// challenge signature depends on a device certificate whose private key lives
/// outside any plugin. What this exposes is the arithmetic part, which is safe
/// to run in the sandbox:
///
///   * RSA raw-exponent decryption (no CRT factors required)
///   * AES-CMAC and constant-time compare for licence envelope checks
class DrmPrimitives {
  const DrmPrimitives();

  /// RSA decryption as `c^d mod n`.
  ///
  /// Done with `BigInt.modPow` rather than a pointycastle RSA key because a
  /// content decryptor typically holds only `n` and `d` - the prime factors
  /// `p`/`q` that `RSAPrivateKey` demands are not part of a licence response.
  /// PKCS#1 v1.5 unpadding is applied when `scheme` is `pkcs1`.
  Uint8List rsaDecrypt({
    required Uint8List ciphertext,
    required BigInt modulus,
    required BigInt privateExponent,
    String scheme = 'raw',
  }) {
    if (ciphertext.length > kDrmMaxBytes) {
      throw const FormatException('Payload too large for one call');
    }
    final value = _bytesToBigInt(ciphertext);
    if (value >= modulus) {
      throw const FormatException('Ciphertext is not smaller than the modulus');
    }
    final plain = value.modPow(privateExponent, modulus);
    final width = (modulus.bitLength + 7) ~/ 8;
    final bytes = _bigIntToBytes(plain, width);
    if (scheme == 'pkcs1') return _stripPkcs1(bytes);
    return bytes;
  }

  Uint8List _stripPkcs1(Uint8List block) {
    // 0x00 0x02 <nonzero padding> 0x00 <message>
    if (block.length < 11 || block[0] != 0 || block[1] != 2) {
      throw const FormatException('Not a PKCS#1 v1.5 block');
    }
    var at = 2;
    while (at < block.length && block[at] != 0) {
      at++;
    }
    at++;
    if (at >= block.length) {
      throw const FormatException('PKCS#1 padding is unterminated');
    }
    return Uint8List.sublistView(block, at);
  }

  /// AES-CMAC over `data`, used by some licence envelopes.
  Uint8List aesCmac({required Uint8List key, required Uint8List data}) {
    if (!_kAesKeySizes.contains(key.length)) {
      throw FormatException('CMAC key must be 16, 24 or 32 bytes, got ${key.length}');
    }
    final mac = pc.CMac(pc.AESEngine(), 128)..init(pc.KeyParameter(key));
    mac.update(data, 0, data.length);
    final out = Uint8List(mac.macSize);
    mac.doFinal(out, 0);
    return out;
  }

  /// Constant-time comparison for licence tags.
  bool constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static BigInt _bytesToBigInt(Uint8List bytes) {
    var value = BigInt.zero;
    for (final byte in bytes) {
      value = (value << 8) | BigInt.from(byte);
    }
    return value;
  }

  static Uint8List _bigIntToBytes(BigInt value, int width) {
    final out = Uint8List(width);
    var remaining = value;
    for (var i = width - 1; i >= 0; i--) {
      out[i] = (remaining & BigInt.from(0xFF)).toInt();
      remaining = remaining >> 8;
    }
    return out;
  }
}
