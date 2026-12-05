import 'dart:typed_data';

import 'package:camera/camera.dart';

import '../models/frame_packet.dart';

/// Clockwise rotation from rear/external sensor axes to the Android preview.
/// CameraX sends analysis planes in sensor order and orients its preview
/// using the display's Surface rotation, including when auto-rotate is off.
int cameraBufferRotation(int sensorDegrees, int displayDegrees) =>
    FrameTransform.normalizeRotation(sensorDegrees - displayDegrees);

/// An Android YUV_420_888 image whose planes can safely be read. Plane order
/// is Y, Cb, Cr even when the two chroma buffers overlap (NV12 or NV21 layout).
final class Yuv420Frame {
  final CameraImage _image;

  Yuv420Frame(CameraImage image) : _image = image {
    if (image.format.group != ImageFormatGroup.yuv420 ||
        image.planes.length != 3) {
      throw const FormatException('Expected three YUV420 planes');
    }
    final w = image.width;
    final h = image.height;
    if (w < 2 || h < 2 || w.isOdd || h.isOdd) {
      throw const FormatException('NV21 input requires even frame dimensions');
    }
    final [y, u, v] = image.planes;
    if (y.bytesPerPixel != 1 ||
        u.bytesPerRow != v.bytesPerRow ||
        u.bytesPerPixel != v.bytesPerPixel) {
      throw const FormatException('Invalid YUV420 plane strides');
    }
    _validatePlane(y, w, h, 'Y');
    _validatePlane(u, w ~/ 2, h ~/ 2, 'U');
    _validatePlane(v, w ~/ 2, h ~/ 2, 'V');
  }

  static void _validatePlane(Plane plane, int width, int height, String name) {
    final pixelStride = plane.bytesPerPixel;
    if (pixelStride == null || pixelStride <= 0) {
      throw FormatException('Invalid $name pixel stride');
    }
    final usedRowBytes = (width - 1) * pixelStride + 1;
    final rowStride = plane.bytesPerRow;
    if (rowStride < usedRowBytes ||
        plane.bytes.length < (height - 1) * rowStride + usedRowBytes) {
      throw FormatException('Truncated or mis-strided $name plane');
    }
  }

  void _validateTransformSize(FrameTransform transform) {
    if (transform.sourceSize.width != _image.width ||
        transform.sourceSize.height != _image.height) {
      throw ArgumentError('Transform does not match the YUV420 source size');
    }
  }

  /// Sample the center of each grid cell in the full upright image, using
  /// the same rotated and mirrored luma as [toUpright].
  void sampleUprightLumaGrid(
    FrameTransform transform,
    Uint8List output, {
    required int gridWidth,
    required int gridHeight,
  }) {
    _validateTransformSize(transform);
    if (gridWidth <= 0 ||
        gridHeight <= 0 ||
        output.length != gridWidth * gridHeight) {
      throw ArgumentError('Output does not match the luma grid size');
    }
    final y = _image.planes[0];
    final size = transform.uprightSize;
    final order = _sampleOrder(y, _image.width, _image.height, transform);
    final bytes = y.bytes;
    final cellWidth = size.width / gridWidth;
    final cellHeight = size.height / gridHeight;
    var offset = 0;
    for (var gy = 0; gy < gridHeight; gy++) {
      final py = ((gy + 0.5) * cellHeight).toInt();
      final row = order.first + py * order.rowStep;
      for (var gx = 0; gx < gridWidth; gx++) {
        final px = ((gx + 0.5) * cellWidth).toInt();
        output[offset++] = bytes[row + px * order.pixelStep];
      }
    }
  }

  UprightYuv420Frame toUpright(FrameTransform transform) {
    _validateTransformSize(transform);
    final w = _image.width;
    final h = _image.height;
    final [y, u, v] = _image.planes;
    final size = transform.uprightSize;
    final packed = Uint8List(size.area * 3 ~/ 2);
    final yOrder = _sampleOrder(y, w, h, transform);
    final yBytes = y.bytes;
    var offset = 0;
    var row = yOrder.first;
    for (var py = 0; py < size.height; py++, row += yOrder.rowStep) {
      if (yOrder.pixelStep == 1) {
        packed.setRange(offset, offset + size.width, yBytes, row);
        offset += size.width;
      } else {
        var source = row;
        for (var px = 0; px < size.width; px++, source += yOrder.pixelStep) {
          packed[offset++] = yBytes[source];
        }
      }
    }

    // Both chroma planes have the same strides. Rotate their half-resolution
    // sample grid with the same transform, then interleave V and U for NV21.
    final uvOrder = _sampleOrder(u, w ~/ 2, h ~/ 2, transform);
    final uBytes = u.bytes;
    final vBytes = v.bytes;
    row = uvOrder.first;
    for (var py = 0; py < size.height ~/ 2; py++, row += uvOrder.rowStep) {
      var source = row;
      for (
        var px = 0;
        px < size.width ~/ 2;
        px++, source += uvOrder.pixelStep
      ) {
        packed[offset++] = vBytes[source];
        packed[offset++] = uBytes[source];
      }
    }
    return UprightYuv420Frame._(_image, size, packed);
  }

  static ({int first, int pixelStep, int rowStep}) _sampleOrder(
    Plane plane,
    int width,
    int height,
    FrameTransform transform,
  ) {
    final px = plane.bytesPerPixel!;
    final row = plane.bytesPerRow;
    final lastX = (width - 1) * px;
    final lastY = (height - 1) * row;
    // Walk the source plane in the order of the output rows and pixels.
    final (
      first,
      pixelStep,
      rowStep,
      outputWidth,
    ) = switch (transform.sensorRotationDeg) {
      90 => (lastY, -row, px, height),
      180 => (lastY + lastX, -px, -row, width),
      270 => (lastX, row, -px, height),
      _ => (0, px, row, width),
    };
    return transform.mirrored
        ? (
            first: first + (outputWidth - 1) * pixelStep,
            pixelStep: -pixelStep,
            rowStep: rowStep,
          )
        : (first: first, pixelStep: pixelStep, rowStep: rowStep);
  }
}

/// Full upright, optionally mirrored pixels shared by inference, appearance
/// extraction, and color analysis. Bounding boxes use this full image size.
final class UprightYuv420Frame implements CameraImage {
  final CameraImage _source;
  final FrameSize size;
  final Uint8List _nv21;

  UprightYuv420Frame._(this._source, this.size, this._nv21);

  @override
  int get width => size.width;
  @override
  int get height => size.height;
  @override
  ImageFormat get format => _source.format;
  @override
  double? get lensAperture => _source.lensAperture;
  @override
  int? get sensorExposureTime => _source.sensorExposureTime;
  @override
  double? get sensorSensitivity => _source.sensorSensitivity;

  /// The whole frame as packed NV21: [size.width]-byte rows of luma, then
  /// interleaved V and U, already upright (rotation 0).
  Uint8List get nv21 => _nv21;

  late final Uint8List luma = Uint8List.sublistView(_nv21, 0, size.area);
  late final Uint8List chromaVu = Uint8List.sublistView(_nv21, size.area);

  @override
  late final List<Plane> planes = List<Plane>.unmodifiable([
    _PackedPlane(luma, width, 1),
    _PackedPlane(Uint8List.sublistView(chromaVu, 1), width, 2),
    _PackedPlane(chromaVu, width, 2),
  ]);
}

final class _PackedPlane implements Plane {
  @override
  final Uint8List bytes;
  @override
  final int bytesPerRow, bytesPerPixel;

  const _PackedPlane(this.bytes, this.bytesPerRow, this.bytesPerPixel);

  @override
  int? get width => null;
  @override
  int? get height => null;
}
