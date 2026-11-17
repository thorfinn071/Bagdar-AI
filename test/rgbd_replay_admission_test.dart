import 'package:bagdar/research/rgbd_replay_admission.dart';
import 'package:flutter_test/flutter_test.dart';

RgbdFrameIdentity frame(
  int id,
  int stamp, {
  int generation = 1,
  String transform = 'upright-r0',
}) => (
  generation: generation,
  frameId: id,
  timestampUs: stamp,
  transformId: transform,
);

void main() {
  late RgbdReplayAdmission admission;

  setUp(() {
    admission = RgbdReplayAdmission(
      maximumAgeUs: 100000,
      maximumPairSkewUs: 20000,
    )..beginSession(1);
  });

  test(
    'missing depth cannot borrow a previous frame, and fresh depth resumes',
    () {
      final first = frame(1, 1000000);
      final second = frame(2, 1030000);
      final third = frame(3, 1060000);
      expect(
        admission.check(rgb: first, depth: first, nowUs: 1000000),
        RgbdPairStatus.accepted,
      );
      expect(
        admission.check(rgb: second, depth: null, nowUs: 1030000),
        RgbdPairStatus.missingDepth,
      );
      expect(
        admission.check(rgb: second, depth: first, nowUs: 1030000),
        RgbdPairStatus.outOfOrderRgb,
      );
      expect(
        admission.check(rgb: third, depth: third, nowUs: 1060000),
        RgbdPairStatus.accepted,
      );
    },
  );

  test('reprojected and repeated depth do not count as new samples', () {
    final first = frame(1, 1000000);
    final second = frame(2, 1010000);
    final third = frame(3, 1020000);
    expect(
      admission.check(rgb: first, depth: first, nowUs: 1000000),
      RgbdPairStatus.accepted,
    );
    expect(
      admission.check(
        rgb: second,
        depth: second,
        nowUs: 1010000,
        depthReprojected: true,
      ),
      RgbdPairStatus.reprojectedDepth,
    );
    expect(
      admission.check(rgb: third, depth: frame(3, 1000000), nowUs: 1020000),
      RgbdPairStatus.reusedDepth,
    );
  });

  test('age of the oldest sample controls the freshness boundary', () {
    expect(
      admission.check(
        rgb: frame(1, 1010000),
        depth: frame(1, 1000000),
        nowUs: 1100000,
      ),
      RgbdPairStatus.accepted,
    );
    expect(
      admission.check(
        rgb: frame(2, 1040000),
        depth: frame(2, 1030000),
        nowUs: 1130001,
      ),
      RgbdPairStatus.stale,
    );
  });

  test(
    'session restart resets ordering and rejects depth from the old session',
    () {
      final old = frame(1, 1000000);
      expect(
        admission.check(rgb: old, depth: old, nowUs: 1000000),
        RgbdPairStatus.accepted,
      );
      admission.beginSession(2);
      final newFirst = frame(1, 1000000, generation: 2);
      final newSecond = frame(2, 1010000, generation: 2);
      expect(
        admission.check(rgb: old, depth: old, nowUs: 1000000),
        RgbdPairStatus.wrongSession,
      );
      expect(
        admission.check(rgb: newFirst, depth: old, nowUs: 1000000),
        RgbdPairStatus.wrongSession,
      );
      expect(
        admission.check(rgb: newSecond, depth: newSecond, nowUs: 1010000),
        RgbdPairStatus.accepted,
      );
      expect(() => admission.beginSession(1), throwsArgumentError);
    },
  );

  test(
    'clock, frame identity, transform and pair skew have distinct outcomes',
    () {
      expect(
        admission.check(rgb: frame(1, 1000001), depth: null, nowUs: 1000000),
        RgbdPairStatus.clockMismatch,
      );
      expect(
        admission.check(
          rgb: frame(1, 1000000),
          depth: frame(2, 1000000),
          nowUs: 1000000,
        ),
        RgbdPairStatus.mismatchedFrame,
      );
      expect(
        admission.check(
          rgb: frame(2, 1030000),
          depth: frame(2, 1030000, transform: 'upright-r90'),
          nowUs: 1030000,
        ),
        RgbdPairStatus.mismatchedTransform,
      );
      expect(
        admission.check(
          rgb: frame(3, 1060000),
          depth: frame(3, 1039999),
          nowUs: 1060000,
        ),
        RgbdPairStatus.pairSkew,
      );
    },
  );
}
