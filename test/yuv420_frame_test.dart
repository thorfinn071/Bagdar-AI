import 'dart:typed_data';

import 'package:bagdar/camera/yuv420_frame.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/models/nav_models.dart';
import 'package:bagdar/services/traffic_light_analyzer.dart';
import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Image implements CameraImage {
  @override
  final int width, height;
  @override
  final List<Plane> planes;
  @override
  final ImageFormat format;

  _Image(this.width, this.height, this.planes, {this.format = const _Format()});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Format implements ImageFormat {
  const _Format([this.group = ImageFormatGroup.yuv420]);

  @override
  final ImageFormatGroup group;
  @override
  int get raw => 35;
}

final class _Plane implements Plane {
  @override
  final Uint8List bytes;
  @override
  final int bytesPerRow;
  @override
  final int? bytesPerPixel;

  _Plane(this.bytes, this.bytesPerRow, this.bytesPerPixel);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<Plane> _planes(String layout) {
  final y = Uint8List(3 * 8 + 6)..fillRange(0, 30, 255);
  for (var row = 0; row < 4; row++) {
    for (var col = 0; col < 6; col++) {
      y[row * 8 + col] = row * 6 + col;
    }
  }
  if (layout == 'planar') {
    return [
      _Plane(y, 8, 1),
      _Plane(Uint8List.fromList([32, 224, 40, 255, 255, 48, 56, 64]), 5, 1),
      _Plane(Uint8List.fromList([200, 64, 192, 255, 255, 184, 176, 168]), 5, 1),
    ];
  }
  final vu = layout == 'NV21';
  final chroma = Uint8List(14)..fillRange(0, 14, 255);
  const u = [32, 224, 40, 48, 56, 64];
  const v = [200, 64, 192, 184, 176, 168];
  for (var row = 0; row < 2; row++) {
    for (var col = 0; col < 3; col++) {
      final i = row * 8 + col * 2;
      chroma[i + (vu ? 1 : 0)] = u[row * 3 + col];
      chroma[i + (vu ? 0 : 1)] = v[row * 3 + col];
    }
  }
  return [
    _Plane(y, 8, 1),
    _Plane(Uint8List.sublistView(chroma, vu ? 1 : 0), 8, 2),
    _Plane(Uint8List.sublistView(chroma, vu ? 0 : 1), 8, 2),
  ];
}

List<int> _referencePixels(
  List<int> input,
  int width,
  int height,
  FrameTransform transform, {
  int channels = 1,
}) {
  final output = List<int>.filled(input.length, -1);
  final swap = transform.sensorRotationDeg % 180 != 0;
  final outWidth = swap ? height : width;
  final outHeight = swap ? width : height;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final upright = transform.mapSourcePointToUpright(
        Offset((x + 0.5) / width, (y + 0.5) / height),
      );
      final dst =
          ((upright.dy * outHeight).floor() * outWidth +
              (upright.dx * outWidth).floor()) *
          channels;
      final src = (y * width + x) * channels;
      output.setRange(dst, dst + channels, input, src);
    }
  }
  return output;
}

void main() {
  const expectedVu = [200, 32, 64, 224, 192, 40, 184, 48, 176, 56, 168, 64];
  final expectedY = List<int>.generate(24, (index) => index);

  for (final layout in ['planar', 'NV12', 'NV21']) {
    for (final rotation in [0, 90, 180, 270]) {
      for (final mirrored in [false, true]) {
        test('$layout padding, clockwise $rotation°, mirrored=$mirrored', () {
          final transform = FrameTransform.forSensor(
            sourceSize: const FrameSize(6, 4),
            sensorRotationDeg: rotation,
            mirrored: mirrored,
          );
          final source = Yuv420Frame(_Image(6, 4, _planes(layout)));
          final frame = source.toUpright(transform);
          expect(frame.width, rotation % 180 == 0 ? 6 : 4);
          expect(frame.height, rotation % 180 == 0 ? 4 : 6);
          expect(frame.luma, _referencePixels(expectedY, 6, 4, transform));
          expect(
            frame.chromaVu,
            _referencePixels(expectedVu, 3, 2, transform, channels: 2),
          );
          expect(frame.planes[1].bytes.first, frame.chromaVu[1]);
          expect(frame.planes[2].bytesPerPixel, 2);

          final grid = Uint8List(6);
          source.sampleUprightLumaGrid(
            transform,
            grid,
            gridWidth: 3,
            gridHeight: 2,
          );
          expect(grid, [
            for (var y = 0; y < 2; y++)
              for (var x = 0; x < 3; x++)
                frame.luma[((2 * y + 1) * frame.height ~/ 4) * frame.width +
                    (2 * x + 1) * frame.width ~/ 6],
          ]);
        });
      }
    }
  }

  test('invalid camera layouts are rejected before any model dispatch', () {
    final valid = _planes('NV21');
    for (final image in [
      _Image(6, 4, const []),
      _Image(5, 4, valid),
      _Image(6, 0, valid),
      _Image(6, 4, valid, format: const _Format(ImageFormatGroup.nv21)),
      _Image(6, 4, [_Plane(Uint8List(29), 8, 1), ...valid.skip(1)]),
      _Image(6, 4, [_Plane(Uint8List(30), 5, 1), ...valid.skip(1)]),
      _Image(6, 4, [_Plane(Uint8List(30), 8, 0), ...valid.skip(1)]),
      _Image(6, 4, [valid[0], _Plane(Uint8List(13), 8, null), valid[2]]),
      _Image(6, 4, [valid[0], _Plane(Uint8List(12), 8, 2), valid[2]]),
      _Image(6, 4, [valid[0], valid[1], _Plane(Uint8List(14), 7, 2)]),
    ]) {
      expect(() => Yuv420Frame(image), throwsFormatException);
    }
    expect(() => Yuv420Frame(_Image(6, 4, valid)), returnsNormally);
  });

  test('rear sensor rotation follows Android display rotation', () {
    expect(cameraBufferRotation(90, 0), 90);
    expect(cameraBufferRotation(90, 90), 0);
    expect(cameraBufferRotation(90, 180), 270);
    expect(cameraBufferRotation(90, 270), 180);
    expect(cameraBufferRotation(270, 270), 0);
  });

  test(
    'rotated color analysis reads the same upright ROI and chroma as YOLO',
    () {
      // The sensor sees the bright red band on its left. It belongs at the top
      // of a vertical signal in the 90-degree inference frame.
      final y = Uint8List.fromList([
        for (var row = 0; row < 32; row++)
          for (var col = 0; col < 48; col++) col < 18 ? 200 : 30,
      ]);
      final u = Uint8List.fromList([
        for (var row = 0; row < 16; row++)
          for (var col = 0; col < 24; col++) col < 9 ? 100 : 128,
      ]);
      final v = Uint8List.fromList([
        for (var row = 0; row < 16; row++)
          for (var col = 0; col < 24; col++) col < 9 ? 240 : 128,
      ]);
      final transform = FrameTransform.forSensor(
        sourceSize: const FrameSize(48, 32),
        sensorRotationDeg: 90,
        mirrored: false,
      );
      final frame = Yuv420Frame(
        _Image(48, 32, [_Plane(y, 48, 1), _Plane(u, 24, 1), _Plane(v, 24, 1)]),
      ).toUpright(transform);
      final analyzer = TrafficLightAnalyzer();
      for (var i = 0; i < 5; i++) {
        analyzer.analyze(frame, 4, 4, 24, 44, trackId: 1);
      }
      expect(analyzer.lastKind, TrafficLightKind.pedestrian);
      expect(analyzer.confirmedColor, TrafficLightColor.red);
    },
  );
}
