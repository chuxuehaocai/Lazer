import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:zxing2/qrcode.dart' as qr;

import '../l10n/app_localizations.dart';
import '../utils/cover_save.dart';

Future<ui.Image> _decode(Uint8List bytes, {required int maxSide}) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      if (descriptor.width * descriptor.height > 32 * 1024 * 1024) {
        throw const FormatException('Image is too large');
      }
      final scale = math.min(
        1.0,
        maxSide / math.max(descriptor.width, descriptor.height),
      );
      final codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * scale).round()),
        targetHeight: math.max(1, (descriptor.height * scale).round()),
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

Future<String?> pickPluginQr() async {
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(
        label: 'QR',
        extensions: ['png', 'jpg', 'jpeg', 'webp'],
        mimeTypes: ['image/png', 'image/jpeg', 'image/webp'],
        uniformTypeIdentifiers: ['public.image'],
      ),
    ],
  );
  if (file == null) return null;
  if (await file.length() > 12 * 1024 * 1024) {
    throw const FormatException('Image is too large');
  }
  return decodePluginQr(await file.readAsBytes());
}

Future<String> decodePluginQr(Uint8List bytes) async {
  final image = await _decode(bytes, maxSide: 2048);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) throw const FormatException('Invalid QR image');
    final rgb = Int32List(image.width * image.height);
    for (var i = 0; i < rgb.length; i++) {
      rgb[i] =
          (data.getUint8(i * 4) << 16) |
          (data.getUint8(i * 4 + 1) << 8) |
          data.getUint8(i * 4 + 2);
    }
    final source = qr.RGBLuminanceSource(image.width, image.height, rgb);
    return qr.QRCodeReader()
        .decode(qr.BinaryBitmap(qr.HybridBinarizer(source)))
        .text;
  } finally {
    image.dispose();
  }
}

Future<Uint8List> renderPluginPoster(
  Object? spec,
  Map<String, String> resources, {
  Future<Uint8List?> Function(String url)? loadImage,
}) async {
  if (spec is! Map) throw const FormatException('Invalid image description');
  final width = spec['width'], height = spec['height'], layers = spec['layers'];
  final ratio = spec['pixelRatio'] ?? 1;
  if (width is! int ||
      height is! int ||
      width < 1 ||
      height < 1 ||
      width > 2048 ||
      height > 2048 ||
      ratio is! int ||
      ratio < 1 ||
      ratio > 2 ||
      layers is! List ||
      layers.length > 512) {
    throw const FormatException('Invalid image dimensions');
  }
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(ratio.toDouble());
  final images = <String, ui.Image>{};
  final covers = <String, ui.Image>{};
  var assetPixels = 0;
  ui.Picture? picture;
  double number(Map m, String key, double fallback) {
    final v = m[key] ?? fallback;
    if (v is! num || !v.isFinite || v.abs() > 8192) {
      throw const FormatException('Invalid image coordinate');
    }
    return v.toDouble();
  }

  try {
    final urls = {
      for (final layer in layers.whereType<Map>())
        if (layer['url'] is String) layer['url'] as String,
    };
    if (urls.length > 64) throw const FormatException('Too many image URLs');
    if (loadImage != null) {
      final queue = urls.iterator;
      final elapsed = Stopwatch()..start();
      Future<void> fetchNext() async {
        while (elapsed.elapsed < const Duration(seconds: 40) &&
            queue.moveNext()) {
          final url = queue.current;
          try {
            final bytes = await loadImage(url);
            if (bytes != null) covers[url] = await _decode(bytes, maxSide: 256);
          } catch (_) {
            // Missing cover or declined origin leaves the card's placeholder.
          }
        }
      }

      await Future.wait(
        List.generate(math.min(4, urls.length), (_) => fetchNext()),
      );
    }
    for (final layer in layers) {
      if (layer is! Map) throw const FormatException('Invalid image layer');
      final x = number(layer, 'x', 0), y = number(layer, 'y', 0);
      final w = number(layer, 'w', width.toDouble()).clamp(0.0, 8192.0);
      final rect = Rect.fromLTWH(
        x,
        y,
        w,
        number(layer, 'h', 0).clamp(0.0, 8192.0),
      );
      if (layer['url'] case final String url) {
        final image = covers[url];
        final shape = RRect.fromRectAndRadius(
          rect,
          Radius.circular(number(layer, 'radius', 0).clamp(0.0, 1024.0)),
        );
        canvas.drawRRect(shape, Paint()..color = const Color(0x16000000));
        if (image != null) {
          canvas.save();
          canvas.clipRRect(shape);
          paintImage(
            canvas: canvas,
            rect: rect,
            image: image,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
          );
          canvas.restore();
        }
      } else if (layer['asset'] case final String path) {
        final raw = resources[path];
        if (raw == null ||
            raw.length > 2 * 1024 * 1024 ||
            (!images.containsKey(path) && images.length >= 32)) {
          throw const FormatException('Invalid image resource');
        }
        var img = images[path];
        if (img == null) {
          img = await _decode(base64Decode(raw), maxSide: 2048);
          images[path] = img;
          assetPixels += img.width * img.height;
          if (assetPixels > 8 * 1024 * 1024) {
            throw const FormatException('Image resources too large');
          }
        }
        canvas.drawImageRect(
          img,
          Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
          rect,
          Paint()..filterQuality = FilterQuality.medium,
        );
      } else if (layer['text'] case final String words) {
        if (words.length > 1024) {
          throw const FormatException('Image text too long');
        }
        final painter = TextPainter(
          text: TextSpan(
            text: words,
            style: TextStyle(
              fontSize: number(layer, 'size', 20).clamp(1.0, 160.0),
              color: const Color(0xff363446),
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          ellipsis: '…',
        );
        try {
          painter.layout(maxWidth: w);
          painter.paint(canvas, Offset(x, y));
        } finally {
          painter.dispose();
        }
      } else if (layer['fill'] case final String hex) {
        if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(hex)) {
          throw const FormatException('Invalid image color');
        }
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            rect,
            Radius.circular(number(layer, 'radius', 0).clamp(0.0, 1024.0)),
          ),
          Paint()..color = Color(0xff000000 | int.parse(hex, radix: 16)),
        );
      } else {
        throw const FormatException('Unknown image layer');
      }
    }
    picture = recorder.endRecording();
    final image = await picture.toImage(width * ratio, height * ratio);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw const FormatException('PNG encoding failed');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  } finally {
    (picture ?? recorder.endRecording()).dispose();
    for (final image in [...images.values, ...covers.values]) {
      image.dispose();
    }
  }
}

Future<void> showPluginPoster(
  BuildContext context,
  Object? spec,
  Map<String, String> resources,
  String title, {
  Future<Uint8List?> Function(String url)? loadImage,
}) async {
  final bytes = await renderPluginPoster(spec, resources, loadImage: loadImage);
  if (!context.mounted) return;
  final save = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 640,
        child: InteractiveViewer(
          child: Image.memory(bytes, fit: BoxFit.contain),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: Text(context.tr('关闭')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: Text(context.tr('保存')),
        ),
      ],
    ),
  );
  if (save == true) {
    if (kIsWeb) {
      await XFile.fromData(
        bytes,
        mimeType: 'image/png',
        name: 'poster.png',
      ).saveTo('poster.png');
    } else {
      await saveCoverBytes(bytes, title);
    }
  }
}
