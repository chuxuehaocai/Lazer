import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'plugin_manifest.dart';

/// The browser device implementation and kernel image share an upstream ABI.
const wasmConsoleImageSha256 =
    'ac84da0758ac9ad59d1126fd17c76f2d1496e4fa21b0fee22392632fda633759';
const maxConsoleImageBytes = 6 * 1024 * 1024;

void validateConsoleImage(Uint8List? image) {
  if (image == null ||
      image.length > maxConsoleImageBytes ||
      sha256.convert(image).toString() != wasmConsoleImageSha256) {
    throw const FormatException('Invalid unkernel-v1 console image');
  }
}

class WasmConsoleSpec {
  const WasmConsoleSpec(this.cpus, this.memoryMiB);
  final int cpus;
  final int memoryMiB;

  static WasmConsoleSpec? parse(PluginManifest manifest, Object? description) {
    if (manifest.consoleImage == null) return null;
    final spec = description is Map ? description['console'] : null;
    if (spec is! Map ||
        spec['engine'] != 'unkernel-v1' ||
        spec['cpus'] is! int ||
        !const [1, 2, 4, 8].contains(spec['cpus']) ||
        spec['memoryMiB'] is! int ||
        !const [128, 256, 512, 1024, 2048].contains(spec['memoryMiB'])) {
      throw const FormatException('Invalid Wasm console description');
    }
    return WasmConsoleSpec(spec['cpus'] as int, spec['memoryMiB'] as int);
  }

  String fragment(String id, String language) => Uri(
    queryParameters: {
      'id': id,
      'image': wasmConsoleImageSha256,
      'cpus': cpus.toString(),
      'memoryMiB': memoryMiB.toString(),
      'lang': language,
    },
  ).query;
}

/// A console document owned by a single mounted plugin view.
class WasmConsoleSession {
  const WasmConsoleSession(this.uri, {this.close});
  final Uri uri;
  final Future<void> Function()? close;
}
