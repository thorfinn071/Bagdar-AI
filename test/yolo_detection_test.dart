import 'dart:typed_data';
import 'dart:ui';

import 'package:bagdar/camera/yolo_detection.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final decoder = YoloDetectionDecoder(['person', 'bicycle']);
  const size = FrameSize(320, 480);
  final native = {
    'tag': 'person',
    'box': Float32List.fromList([0, 70, 20, 480, 0.875]),
  };

  test(
    'native float32 box maps the class and preserves boundary coordinates',
    () {
      final result = decoder.decode([native], size);
      expect(result.status, YoloDecodeStatus.valid);
      expect(result.complete, isTrue);
      expect(result.detections.single.classId, 0);
      expect(
        result.detections.single.bounds,
        const Rect.fromLTRB(0, 70, 20, 480),
      );
      expect(result.detections.single.confidence, 0.875);
    },
  );

  test('four-element boxes require an explicit finite score', () {
    final row = {
      'tag': 'bicycle',
      'classId': 1,
      'box': [20, 1, 320, 42],
    };
    expect(decoder.decode([row], size).status, YoloDecodeStatus.invalid);
    for (final score in [0, 1]) {
      final decoded = decoder.decode([
        {...row, 'confidence': score},
      ], size);
      expect(decoded.detections.single.confidence, score);
    }
    expect(
      decoder.decode([
        {...native, 'confidence': 0.875},
      ], size).complete,
      isTrue,
    );
  });

  test('empty reply and invalid payload have distinct states', () {
    final empty = decoder.decode([], size);
    expect(empty.status, YoloDecodeStatus.empty);
    expect(empty.complete, isTrue);
    for (final invalid in [null, false, '[]', <String, Object>{}]) {
      final result = decoder.decode(invalid, size);
      expect(result.status, YoloDecodeStatus.invalid);
      expect(result.complete, isFalse);
      expect(result.rejections.single, (
        row: null,
        issue: YoloDecodeIssue.payload,
      ));
    }
  });

  test('malformed rows are diagnosed without losing a valid neighbor', () {
    final cases = <(Object?, YoloDecodeIssue)>[
      (null, YoloDecodeIssue.row),
      (17, YoloDecodeIssue.row),
      ({...native, 'tag': 0}, YoloDecodeIssue.label),
      ({...native, 'tag': 'unmapped'}, YoloDecodeIssue.label),
      ({...native, 'classId': 1}, YoloDecodeIssue.classId),
      ({...native, 'classId': 0.0}, YoloDecodeIssue.classId),
      ({'tag': 'person'}, YoloDecodeIssue.box),
      (
        {
          ...native,
          'box': [0, 70, 20],
        },
        YoloDecodeIssue.box,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, 0.9, 0],
        },
        YoloDecodeIssue.box,
      ),
      (
        {
          ...native,
          'box': ['0', 70, 20, 480, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [0, double.nan, 20, 480, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [0, 70, double.infinity, 480, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [-1, 70, 20, 480, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 481, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [20, 70, 20, 480, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [0, 71, 20, 70, 0.9],
        },
        YoloDecodeIssue.geometry,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, double.nan],
        },
        YoloDecodeIssue.confidence,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, double.infinity],
        },
        YoloDecodeIssue.confidence,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, -0.1],
        },
        YoloDecodeIssue.confidence,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, 1.01],
        },
        YoloDecodeIssue.confidence,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, '0.9'],
        },
        YoloDecodeIssue.confidence,
      ),
      (
        {
          ...native,
          'box': [0, 70, 20, 480, null],
        },
        YoloDecodeIssue.confidence,
      ),
      ({...native, 'confidence': 0.6}, YoloDecodeIssue.confidence),
    ];
    for (final (row, issue) in cases) {
      final rejected = decoder.decode([row], size);
      expect(rejected.status, YoloDecodeStatus.invalid, reason: '$row');
      expect(rejected.rejections.single, (row: 0, issue: issue));
      final mixed = decoder.decode([row, native], size);
      expect(mixed.status, YoloDecodeStatus.partial);
      expect(mixed.complete, isFalse);
      expect(mixed.rejections.single, (row: 0, issue: issue));
      expect(mixed.detections.single.confidence, 0.875);
      expect(decoder.decode([native], size).status, YoloDecodeStatus.valid);
    }
  });
}
