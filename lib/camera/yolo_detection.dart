import 'dart:math' as math;
import 'dart:ui';

import '../models/constants.dart';
import '../models/frame_packet.dart';
import '../tracker/appearance.dart';
import '../tracker/raw_det.dart';
import '../tracker/tracker.dart' show isVehicle;
import '../utils/distance_utils.dart';
import 'yuv420_frame.dart';

/// Pixel-edge coordinates on the full upright inference image, before any
/// depth crop or preview scaling. These axes are also used by the tracker.
final class YoloDetection {
  final String label;
  final int classId;
  final Rect bounds;
  final double confidence;

  const YoloDetection._(this.label, this.classId, this.bounds, this.confidence);

  Map<String, Object> toDiagnosticMap() => {
    'tag': label,
    'box': [bounds.left, bounds.top, bounds.right, bounds.bottom, confidence],
  };
}

enum YoloDecodeStatus { empty, valid, partial, invalid }

enum YoloDecodeIssue { payload, row, label, classId, box, confidence, geometry }

typedef YoloDecodeRejection = ({int? row, YoloDecodeIssue issue});

final class YoloDecodeResult {
  final YoloDecodeStatus status;
  final List<YoloDetection> detections;
  final List<YoloDecodeRejection> rejections;

  YoloDecodeResult._(
    this.status,
    List<YoloDetection> detections,
    List<YoloDecodeRejection> rejections,
  ) : detections = List.unmodifiable(detections),
      rejections = List.unmodifiable(rejections);

  bool get complete => rejections.isEmpty;
}

/// Wire contract of the pinned Android flutter_vision YOLOv8 implementation.
/// The native score is the fifth box element. A four-element box requires an
/// explicit confidence, and two supplied scores must agree.
final class YoloDetectionDecoder {
  final Map<String, int> _classIds;

  YoloDetectionDecoder(List<String> labels)
    : _classIds = {for (var i = 0; i < labels.length; i++) labels[i]: i} {
    if (labels.isEmpty ||
        _classIds.containsKey('') ||
        _classIds.length != labels.length) {
      throw const FormatException('Invalid YOLO label catalog');
    }
  }

  YoloDecodeResult decode(Object? payload, FrameSize size) {
    if (payload is! List<Object?>) {
      return YoloDecodeResult._(YoloDecodeStatus.invalid, const [], const [
        (row: null, issue: YoloDecodeIssue.payload),
      ]);
    }
    final detections = <YoloDetection>[];
    final rejections = <YoloDecodeRejection>[];
    for (var i = 0; i < payload.length; i++) {
      final (detection, issue) = _decodeRow(payload[i], size);
      if (detection != null) {
        detections.add(detection);
      } else {
        rejections.add((row: i, issue: issue!));
      }
    }
    final status = switch ((detections.isEmpty, rejections.isEmpty)) {
      (true, true) => YoloDecodeStatus.empty,
      (false, true) => YoloDecodeStatus.valid,
      (false, false) => YoloDecodeStatus.partial,
      (true, false) => YoloDecodeStatus.invalid,
    };
    return YoloDecodeResult._(status, detections, rejections);
  }

  (YoloDetection?, YoloDecodeIssue?) _decodeRow(Object? row, FrameSize size) {
    if (row is! Map<Object?, Object?>) return (null, YoloDecodeIssue.row);
    final label = row['tag'];
    final classId = _classIds[label];
    if (label is! String || classId == null) {
      return (null, YoloDecodeIssue.label);
    }
    if (row.containsKey('classId') &&
        (row['classId'] is! int || row['classId'] != classId)) {
      return (null, YoloDecodeIssue.classId);
    }
    final box = row['box'];
    if (box is! List<Object?> || (box.length != 4 && box.length != 5)) {
      return (null, YoloDecodeIssue.box);
    }
    final x1 = _finite(box[0]);
    final y1 = _finite(box[1]);
    final x2 = _finite(box[2]);
    final y2 = _finite(box[3]);
    if (x1 == null ||
        y1 == null ||
        x2 == null ||
        y2 == null ||
        x1 < 0 ||
        y1 < 0 ||
        x2 > size.width ||
        y2 > size.height ||
        x1 >= x2 ||
        y1 >= y2) {
      return (null, YoloDecodeIssue.geometry);
    }
    final confidence = _finite(box.length == 5 ? box[4] : row['confidence']);
    if (confidence == null || confidence < 0 || confidence > 1) {
      return (null, YoloDecodeIssue.confidence);
    }
    if (box.length == 5 && row.containsKey('confidence')) {
      final explicit = _finite(row['confidence']);
      if (explicit == null ||
          explicit < 0 ||
          explicit > 1 ||
          (explicit - confidence).abs() > 1e-6) {
        return (null, YoloDecodeIssue.confidence);
      }
    }
    return (
      YoloDetection._(
        label,
        classId,
        Rect.fromLTRB(x1, y1, x2, y2),
        confidence,
      ),
      null,
    );
  }

  static double? _finite(Object? value) =>
      value is num && value.isFinite ? value.toDouble() : null;
}

/// Applies the existing app class, confidence, and distance rules in the
/// shared upright frame. Appearance uses the same luma pixels as inference.
List<RawDet> buildYoloRawDetections(
  List<YoloDetection> detections,
  UprightYuv420Frame frame, {
  required bool lowLight,
}) {
  final out = <RawDet>[];
  for (final detection in detections) {
    final label = detection.label;
    if (!kAlertClassWhitelist.contains(label)) continue;
    final conf = detection.confidence;
    final floor = minConfFor(label);
    final safetyClass = isVehicle(label) || label == 'person';
    final confFloor = lowLight && safetyClass
        ? math.max(0.20, floor - kLowLightClassMinConfReduction)
        : floor;
    if (conf < confFloor) continue;

    final box = detection.bounds;
    final distM = focalDistM(
      label,
      box.left,
      box.top,
      box.right,
      box.bottom,
      frameLongSidePx: math.max(frame.width, frame.height),
    );
    final boxCat = distByBox(
      box.width * box.height / frame.size.area,
      box.height / frame.height,
      box.bottom / frame.height,
    );
    final dist = distMToCategory(distM, boxCat);
    if (label == 'person' && dist == 'far' && conf < 0.50) continue;

    out.add(
      RawDet(
        label: label,
        x1: box.left,
        y1: box.top,
        x2: box.right,
        y2: box.bottom,
        cx: box.center.dx,
        cy: box.center.dy,
        conf: conf,
        dist: dist,
        distM: distM,
        appearance: Appearance.extractFromYPlane(
          yPlane: frame.luma,
          rowStride: frame.width,
          imgW: frame.width,
          imgH: frame.height,
          x1: box.left,
          y1: box.top,
          x2: box.right,
          y2: box.bottom,
        ),
      ),
    );
  }
  return out;
}
