import 'dart:async';
import 'dart:typed_data';

import 'package:bagdar/camera/inspection_observation_warnings.dart';
import 'package:bagdar/camera/yolo_detection.dart';
import 'package:bagdar/core/performance/observation_freshness.dart';
import 'package:bagdar/core/performance/perception_performance.dart';
import 'package:bagdar/core/performance/perception_scheduler.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/services/fall_detector.dart' show MotionState;
import 'package:bagdar/services/thermal_monitor.dart';
import 'package:bagdar/utils/blur_detector.dart';
import 'package:bagdar/utils/performance_throttler.dart';
import 'package:flutter_test/flutter_test.dart';

const rgb = ObservationSource.rgb;
const yolo = ObservationSource.semantic;
const depth = ObservationSource.relativeDepth;
const metric = ObservationSource.metricDepth;
const geometry = ObservationSource.geometry;
const ready = ObservationReadiness.ready;
const degraded = ObservationReadiness.degraded;
const unavailable = ObservationReadiness.unavailable;

class _Timeline {
  int nowUs = 0;
  int generation = 1;
  int frameNumber = 0;
  late final observations = ObservationFreshness(() => nowUs);
  late final warnings = InspectionObservationWarnings(observations);

  _Timeline() {
    for (final source in [rgb, yolo, depth, geometry]) {
      observations.configure(
        source,
        freshness: source == geometry
            ? const Duration(milliseconds: 900)
            : perceptionResultDeadline,
        missingAfter: switch (source) {
          yolo => const Duration(milliseconds: 2140),
          depth => const Duration(milliseconds: 2500),
          geometry => const Duration(milliseconds: 1400),
          _ => perceptionResultDeadline,
        },
      );
    }
    observations.configure(
      metric,
      freshness: const Duration(milliseconds: 900),
      missingAfter: const Duration(milliseconds: 900),
      unavailableReason: 'no_aligned_metric_source',
    );
    observations.beginSession(generation);
  }

  void advanceMs(int ms) => nowUs += ms * 1000;

  PerceptionFrameIdentity frame({
    int yoloRevision = 0,
    int depthRevision = 0,
  }) => PerceptionFrameIdentity(
    generation: generation,
    transformRevision: observations.transformRevision,
    yoloBackendRevision: yoloRevision,
    depthBackendRevision: depthRevision,
    frameNumber: ++frameNumber,
    width: 32,
    height: 32,
    rotationDegrees: 0,
    mirrored: false,
    timing: CallbackFrameTiming.onClock(
      callbackTimestampUs: 1700000000000000 + nowUs,
      receivedUs: nowUs,
      nowUs: () => nowUs,
    ),
  );

  ObservationStatus status(ObservationSource source) =>
      observations.status(source);

  void rgbFrame({bool usable = true}) {
    observations.callbackReceived(nowUs);
    note(rgb, usable: usable, reason: usable ? 'rgb_ok' : 'blur');
  }

  void note(
    ObservationSource source, {
    bool usable = true,
    String reason = 'ok',
  }) => observations.record(
    source,
    frame(),
    usable ? ObservationValidation.usable : ObservationValidation.invalid,
    reason,
  );
}

void main() {
  test('01 active RGB does not keep silent YOLO ready', () {
    final clock = _Timeline()..note(yolo);
    clock.advanceMs(2000);
    clock.rgbFrame();
    expect(clock.status(yolo).readiness, degraded);
    clock.advanceMs(140);
    expect(clock.status(yolo).readiness, unavailable);
    expect(clock.status(rgb).readiness, ready);
    expect(clock.warnings.keyFor(yolo), 'observation_objects_unavailable');
  });

  test('02 hung depth leaves RGB and YOLO usable', () {
    final clock = _Timeline()..note(depth);
    final call = clock.frame();
    clock.advanceMs(2000);
    clock.rgbFrame();
    clock.note(yolo);
    clock.observations.record(
      depth,
      call,
      ObservationValidation.timeout,
      'worker_timeout',
    );
    expect(clock.status(depth).readiness, unavailable);
    expect(clock.status(depth).reason, 'worker_timeout');
    expect(clock.status(yolo).readiness, ready);
    expect(clock.status(rgb).readiness, ready);
    expect(clock.warnings.keyFor(depth), 'observation_depth_unavailable');
  });

  test('03 blurry callbacks do not renew usable RGB or model evidence', () {
    final score = BlurDetector.sharpnessScore(
      Uint8List(32 * 32)..fillRange(0, 32 * 32, 110),
      width: 32,
      height: 32,
      rowStride: 32,
      stride: 8,
    );
    expect(BlurDetector.isBlurry(score), isTrue);
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo);
    for (var index = 0; index < 9; index++) {
      clock.advanceMs(250);
      clock.rgbFrame(usable: false);
    }
    expect(clock.observations.callbackAgeUs, 0);
    expect(clock.status(rgb).readiness, unavailable);
    expect(clock.status(rgb).reason, 'blur');
    expect(clock.status(yolo).readiness, unavailable);
    expect(clock.warnings.keyFor(rgb), 'observation_camera_image_unavailable');
    expect(clock.warnings.keyFor(yolo), isNull);
  });

  test('04 repeated invalid depth never becomes ready', () {
    final clock = _Timeline()
      ..note(depth)
      ..note(geometry);
    clock.advanceMs(500);
    clock.note(depth, usable: false, reason: 'nan_inf');
    expect(clock.status(depth).readiness, degraded);
    clock.advanceMs(2000);
    clock.rgbFrame();
    clock.note(depth, usable: false, reason: 'degenerate');
    expect(clock.status(depth).readiness, unavailable);
    expect(clock.status(geometry).readiness, unavailable);
    expect(clock.status(depth).reason, 'degenerate');
  });

  test('05 a completed empty YOLO reply only affects semantic readiness', () {
    final clock = _Timeline()..rgbFrame();
    final value = YoloDetectionDecoder([
      'person',
    ]).decode([], const FrameSize(32, 32));
    expect(value.complete, isTrue);
    expect(value.detections, isEmpty);
    clock.note(yolo, usable: value.complete);
    expect(clock.status(yolo).readiness, ready);
    expect(clock.status(geometry).readiness, unavailable);
    expect(clock.status(metric).readiness, unavailable);
    expect(clock.warnings.keyFor(yolo), isNull);
  });

  test('06 after TTL only a fresh frame recovers, with age and counters', () {
    final clock = _Timeline()..note(yolo);
    final delayed = clock.frame();
    clock.advanceMs(2200);
    expect(clock.status(yolo).readiness, unavailable);
    clock.observations.record(
      yolo,
      delayed,
      ObservationValidation.usable,
      'late',
    );
    expect(clock.status(yolo).readiness, unavailable);
    clock.advanceMs(100);
    clock.note(yolo);
    expect(clock.status(yolo).readiness, ready);
    final sources = clock.observations.takeWindow()['sources'] as Map;
    final data = sources[yolo.name] as Map;
    expect(data['ageUs'], 0);
    expect(data['acceptedCount'], 2);
    expect(data['acceptedHz'], closeTo(2 / 2.3, 0.0001));
    expect(data['staleCount'], 1);
    expect(data['lastRecoveryUs'], 100000);
  });

  test(
    '07 a late previous generation cannot degrade or restore the current one',
    () async {
      final clock = _Timeline();
      final old = clock.frame();
      final native = Completer<void>();
      final deliver = native.future.then((_) {
        clock.observations.record(
          yolo,
          old,
          ObservationValidation.usable,
          'old',
        );
      });
      clock.observations.beginSession(++clock.generation);
      expect(clock.status(yolo).awaitingFirstObservation, isTrue);
      clock.note(yolo, reason: 'new');
      native.complete();
      await deliver;
      expect(clock.status(yolo).reason, 'new');
      expect(clock.status(yolo).readiness, ready);
    },
  );

  test('08 reset retains the running lane and fences the old result', () {
    final clock = _Timeline();
    final scheduler = PerceptionScheduler()..beginSession(clock.generation);
    final old = scheduler.tryStart(
      frame: clock.frame(),
      yoloDue: true,
      depthDue: false,
    )!;
    scheduler.beginSession(++clock.generation);
    clock.observations.beginSession(clock.generation);
    expect(
      scheduler.tryStart(frame: clock.frame(), yoloDue: true, depthDue: false),
      isNull,
    );
    expect(
      scheduler.rejectionFor(
        old,
        generation: clock.generation,
        width: 32,
        height: 32,
        rotationDegrees: 0,
        mirrored: false,
      ),
      'session_or_ownership_mismatch',
    );
    scheduler.finish(old);
    expect(
      scheduler.tryStart(frame: clock.frame(), yoloDue: true, depthDue: false),
      isNotNull,
    );
    expect(clock.status(yolo).readiness, unavailable);
  });

  test('09 backend switch fences the old reply while depth stays ready', () {
    final clock = _Timeline()
      ..note(yolo)
      ..note(depth);
    final scheduler = PerceptionScheduler()..beginSession(clock.generation);
    final old = scheduler.tryStart(
      frame: clock.frame(),
      yoloDue: true,
      depthDue: false,
    )!;
    clock.observations.configure(
      yolo,
      freshness: perceptionResultDeadline,
      missingAfter: perceptionResultDeadline,
      backendRevision: 1,
    );
    expect(
      scheduler.rejectionFor(
        old,
        generation: clock.generation,
        width: 32,
        height: 32,
        rotationDegrees: 0,
        mirrored: false,
        yoloBackendRevision: 1,
      ),
      'backend_mismatch',
    );
    clock.observations.record(
      yolo,
      old.frame,
      ObservationValidation.usable,
      'old_backend',
    );
    expect(clock.status(yolo).readiness, unavailable);
    expect(clock.status(depth).readiness, ready);
    clock.observations.record(
      yolo,
      clock.frame(yoloRevision: 1),
      ObservationValidation.usable,
      'ok',
      backendRevision: 1,
    );
    expect(clock.status(yolo).readiness, ready);
  });

  test('10 missing depth at cold start is unavailable with usable YOLO', () {
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo);
    clock.observations.configure(
      depth,
      freshness: perceptionResultDeadline,
      missingAfter: perceptionResultDeadline,
      unavailableReason: 'no_depth_provider',
    );
    expect(clock.status(depth).awaitingFirstObservation, isFalse);
    expect(clock.status(depth).readiness, unavailable);
    expect(clock.status(metric).reason, 'no_aligned_metric_source');
    expect(clock.warnings.keyFor(depth), 'observation_depth_unavailable');
    expect(clock.warnings.keyFor(yolo), isNull);
  });

  test('11 release from quarantine needs an independent fresh result', () {
    final clock = _Timeline()..note(depth);
    clock.observations.record(
      depth,
      clock.frame(),
      ObservationValidation.timeout,
      'worker_timeout',
    );
    void configure(String? reason) => clock.observations.configure(
      depth,
      freshness: perceptionResultDeadline,
      missingAfter: perceptionResultDeadline,
      unavailableReason: reason,
    );
    configure('depth_native_quarantined');
    expect(clock.status(depth).readiness, unavailable);
    configure(null);
    expect(clock.status(depth).readiness, unavailable);
    clock.note(depth);
    expect(clock.status(depth).readiness, ready);
  });

  test('12 power and thermal policy changes actual dispatch eligibility', () {
    final now = DateTime.utc(2026, 11, 17);
    final policy = PerformanceThrottler()
      ..setMotionState(MotionState.stationary, now: now);
    final clock = _Timeline();
    final scheduler = PerceptionScheduler()..beginSession(clock.generation);
    expect(
      policy.depthCadence(500, now: now, stationaryInspection: true).interval,
      const Duration(milliseconds: 500),
    );
    policy.setThermal(
      const ThermalReadings(
        batteryTempC: 44,
        thermalStatus: 4,
        severity: ThermalSeverity.critical,
      ),
      now: now,
    );
    final sparse = policy.depthCadence(
      500,
      now: now,
      stationaryInspection: true,
    );
    expect(sparse.interval, const Duration(seconds: 5));
    expect(sparse.reason, 'depth_thermal_sparse');
    clock.observations.configure(
      depth,
      freshness: perceptionResultDeadline,
      missingAfter: const Duration(seconds: 4),
      limitedReason: sparse.reason,
    );
    clock.note(depth);
    expect(clock.status(depth).readiness, degraded);
    policy.setMemoryPressure(MemoryPressureLevel.critical);
    final paused = policy.depthCadence(
      500,
      now: now,
      stationaryInspection: true,
    );
    expect(paused.interval, isNull);
    expect(paused.reason, 'depth_paused_memory');
    expect(
      scheduler.tryStart(
        frame: clock.frame(),
        yoloDue: false,
        depthDue: paused.interval != null,
      ),
      isNull,
    );
    expect(
      scheduler
          .tryStart(
            frame: clock.frame(),
            yoloDue: true,
            depthDue: paused.interval != null,
          )
          ?.lane,
      PerceptionLane.yolo,
    );
  });

  test(
    '13 a completed invalid semantic result leaves relative depth ready',
    () {
      final clock = _Timeline()
        ..rgbFrame()
        ..note(yolo)
        ..note(depth);
      clock.note(yolo, usable: false, reason: 'partial_decode');
      expect(clock.status(yolo).readiness, degraded);
      expect(clock.status(depth).readiness, ready);
      expect(clock.warnings.keyFor(yolo), 'observation_objects_limited');
      expect(clock.warnings.keyFor(depth), isNull);
    },
  );

  test('14 flapping readiness is immediate in status and quiet in speech', () {
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo);
    final notices = <String>[];
    bool Function()? isCurrent;
    void publish() => clock.warnings.publish((key, current, _) {
      notices.add(key);
      if (key.startsWith('observation_objects')) isCurrent = current;
    }, speechAvailable: true);
    for (var index = 0; index < 3; index++) {
      clock.note(yolo, usable: false);
      expect(clock.status(yolo).readiness, degraded);
      publish();
      clock.advanceMs(100);
      clock.note(yolo);
      publish();
    }
    expect(notices, isEmpty);
    clock.advanceMs(2200);
    clock.rgbFrame();
    publish();
    clock.advanceMs(750);
    publish();
    publish();
    expect(notices, [
      'observation_objects_unavailable',
      'observation_depth_unavailable',
    ]);
    expect(isCurrent?.call(), isTrue);
    clock.note(yolo);
    expect(isCurrent?.call(), isFalse);
    publish();
  });

  test('a one-off warning gets one retry after audio comes back', () {
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo)
      ..note(depth);
    final notices = <String>[];
    late bool Function() current;
    late void Function() started;
    void publish({required bool audio}) {
      clock
        ..rgbFrame()
        ..note(depth)
        ..note(geometry);
      clock.warnings.publish((key, isCurrent, onSpeechStarted) {
        notices.add(key);
        current = isCurrent;
        started = onSpeechStarted;
      }, speechAvailable: audio);
    }

    clock.advanceMs(2500);
    publish(audio: false);
    clock.advanceMs(750);
    publish(audio: false);
    expect(notices, ['observation_objects_unavailable']);
    clock.advanceMs(32000);
    publish(audio: true);
    expect(notices, List.filled(2, 'observation_objects_unavailable'));
    expect(current(), isTrue);

    clock.advanceMs(32000);
    publish(audio: false);
    publish(audio: true);
    expect(notices, hasLength(2));
    clock.note(yolo);
    expect(current(), isFalse);
    started();
  });

  test('audio recovery leaves a warning alone after speech started', () {
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo)
      ..note(depth);
    var notices = 0;
    void publish(bool audio) {
      clock
        ..rgbFrame()
        ..note(depth)
        ..note(geometry);
      clock.warnings.publish((_, _, started) {
        notices++;
        started();
      }, speechAvailable: audio);
    }

    clock.advanceMs(2500);
    publish(true);
    clock.advanceMs(750);
    publish(true);
    publish(false);
    clock.advanceMs(32000);
    publish(true);
    expect(notices, 1);
  });

  group('while the app cannot warn at all', () {
    /// Runs [ms] of 10 Hz callbacks, publishing every 500 ms, and returns
    /// the (time ms, key) of every warning.
    List<(int, String)> run(
      _Timeline clock,
      int ms, {
      required void Function() perFrame,
      bool audio = true,
      List<(int, String)>? into,
      void Function(bool Function() isCurrent)? onCurrent,
    }) {
      final notices = into ?? <(int, String)>[];
      for (var t = 0; t < ms; t += 100) {
        clock.advanceMs(100);
        perFrame();
        if (clock.nowUs ~/ 1000 % 500 == 0) {
          clock.warnings.publish((key, isCurrent, _) {
            notices.add((clock.nowUs ~/ 1000, key));
            onCurrent?.call(isCurrent);
          }, speechAvailable: audio);
        }
      }
      return notices;
    }

    void darkFrame(_Timeline clock) {
      clock.observations.callbackReceived(clock.nowUs);
      clock.note(
        rgb,
        usable: false,
        reason: InspectionObservationWarnings.darkImageReason,
      );
    }

    test('a covered or dark lens says to check the lens every 15 s', () {
      final clock = _Timeline()..rgbFrame();
      bool Function()? current;
      final notices = run(
        clock,
        40000,
        perFrame: () => darkFrame(clock),
        onCurrent: (c) => current = c,
      );
      expect(clock.status(rgb).readiness, unavailable);
      expect(notices.map((n) => n.$2).toSet(), {'observation_camera_dark'});
      expect(notices, hasLength(3));
      expect(notices[1].$1 - notices[0].$1, 15000);
      expect(notices[2].$1 - notices[1].$1, 15000);
      expect(current!(), isTrue);
      clock.rgbFrame();
      expect(current!(), isFalse);
      expect(clock.warnings.keyFor(rgb), isNull);
    });

    test('the repeat also plays when speech is unavailable', () {
      final clock = _Timeline();
      final notices = run(clock, 40000, perFrame: () {}, audio: false);
      expect(notices.map((n) => n.$2).toSet(), {
        'observation_camera_unavailable',
      });
      expect(notices, hasLength(3));
    });

    test('lost depth repeats; a one-off message does not', () {
      final clock = _Timeline()
        ..rgbFrame()
        ..note(yolo)
        ..note(depth);
      final notices = run(clock, 40000, perFrame: clock.rgbFrame);
      final depthTimes = [
        for (final (t, key) in notices)
          if (key == 'observation_depth_unavailable') t,
      ];
      expect(depthTimes, hasLength(3));
      expect(depthTimes[1] - depthTimes[0], 15000);
      expect(
        notices.where((n) => n.$2 == 'observation_objects_unavailable'),
        hasLength(1),
      );
    });

    test('a lens covered again soon after is said within 15 s, not 30', () {
      final clock = _Timeline()..rgbFrame();
      final notices = run(clock, 5000, perFrame: () => darkFrame(clock));
      expect(notices, hasLength(1));
      void goodFrame() => clock
        ..rgbFrame()
        ..note(yolo)
        ..note(depth)
        ..note(geometry);
      run(clock, 3000, perFrame: goodFrame, into: notices);
      expect(notices, hasLength(1));
      run(clock, 20000, perFrame: () => darkFrame(clock), into: notices);
      expect(notices, hasLength(2));
      expect(notices[1].$2, 'observation_camera_dark');
      expect(notices[1].$1 - notices[0].$1, 15000);
    });
  });

  test('18 background and rotate-away-and-back cannot reuse evidence', () {
    final clock = _Timeline()
      ..rgbFrame()
      ..note(yolo);
    final old = clock.frame();
    clock.observations.suspend();
    expect(clock.warnings.keyFor(yolo), isNull);
    clock.advanceMs(3000);
    clock.observations.beginSession(++clock.generation);
    clock.observations.record(
      yolo,
      old,
      ObservationValidation.usable,
      'old_session',
    );
    expect(clock.status(yolo).awaitingFirstObservation, isTrue);
    final wrongTransform = clock.frame();
    clock.observations.invalidateTransform();
    clock.observations.invalidateTransform();
    clock.observations.record(
      yolo,
      wrongTransform,
      ObservationValidation.usable,
      'old_transform',
    );
    expect(clock.status(yolo).readiness, unavailable);
    clock.note(yolo);
    expect(clock.status(yolo).readiness, ready);
  });
}
