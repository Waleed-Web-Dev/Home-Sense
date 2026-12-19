import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// Phase 3: on-device photo privacy. Runs BEFORE any photo leaves the phone.
///  * bakes in EXIF rotation, then drops ALL metadata (GPS, device, time)
///  * downsizes to <=1024px (models use 224px input, so nothing useful is lost)
///  * blurs the background, keeping a feathered centre ellipse (the plant) sharp
///
/// NOTE: the blur is a geometric centre-focus mask, not true segmentation.
/// TODO (later): swap [_blurBackground]'s mask for a plant-segmentation model
/// (e.g. a TFLite DeepLab/subject-segmentation model) running on-device.
class PhotoPrivacy {
  PhotoPrivacy._();

  /// Set false to upload un-blurred (metadata is still stripped).
  /// Re-test species/disease accuracy before shipping with this on.
  static const bool blurBackgroundEnabled = true;

  /// Returns the path of a sanitized temp copy. Caller should delete it
  /// after upload. Throws if the image cannot be decoded (fail closed:
  /// we never fall back to uploading the original).
  static Future<String> prepareForUpload(String originalPath) {
    return compute(_processPhoto, <Object>[originalPath, blurBackgroundEnabled]);
  }
}

String _processPhoto(List<Object> args) {
  final path = args[0] as String;
  final blur = args[1] as bool;

  final decoded = img.decodeImage(File(path).readAsBytesSync());
  if (decoded == null) throw const FormatException('Unreadable image');

  var src = img.bakeOrientation(decoded);
  const maxSide = 1024;
  if (src.width > maxSide || src.height > maxSide) {
    src = src.width >= src.height
        ? img.copyResize(src, width: maxSide)
        : img.copyResize(src, height: maxSide);
  }

  final w = src.width;
  final h = src.height;
  final blurred = blur ? img.gaussianBlur(img.Image.from(src), radius: 14) : src;

  // Fresh image object => carries no EXIF/metadata from the original.
  final out = img.Image(width: w, height: h);
  final cx = w / 2.0, cy = h / 2.0;
  final rx = w * 0.42, ry = h * 0.46;

  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final s = src.getPixel(x, y);
      double weight = 0.0; // 0 = sharp original, 1 = fully blurred
      if (blur) {
        final dx = (x - cx) / rx, dy = (y - cy) / ry;
        final d = math.sqrt(dx * dx + dy * dy);
        final t = ((d - 0.8) / 0.5).clamp(0.0, 1.0).toDouble();
        weight = t * t * (3 - 2 * t); // smoothstep feather
      }
      if (weight <= 0.0) {
        out.setPixelRgb(x, y, s.r, s.g, s.b);
      } else {
        final b = blurred.getPixel(x, y);
        out.setPixelRgb(
          x,
          y,
          (s.r * (1 - weight) + b.r * weight).round(),
          (s.g * (1 - weight) + b.g * weight).round(),
          (s.b * (1 - weight) + b.b * weight).round(),
        );
      }
    }
  }

  final outFile = File(
    '${Directory.systemTemp.path}/upload_${DateTime.now().microsecondsSinceEpoch}.jpg',
  );
  outFile.writeAsBytesSync(img.encodeJpg(out, quality: 90));
  return outFile.path;
}
