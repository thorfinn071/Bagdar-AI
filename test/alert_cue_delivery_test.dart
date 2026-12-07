import 'package:bagdar/safety/alerts/alert_cues.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/haptic_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vibration/vibration.dart';

class _RecordingVibration extends VibrationPlatform {
  final List<List<int>> patterns = <List<int>>[];
  bool amplitude = false;

  @override
  Future<bool> hasVibrator() async => true;

  @override
  Future<bool> hasAmplitudeControl() async => amplitude;

  @override
  Future<void> vibrate({
    int duration = 500,
    List<int> pattern = const [],
    int repeat = -1,
    List<int> intensities = const [],
    int amplitude = -1,
  }) async {
    patterns.add(List<int>.of(pattern));
  }

  @override
  Future<void> cancel() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('haptic strength keeps the rhythm', () {
    test('a weaker setting lowers amplitude but keeps gaps silent', () {
      final (pattern, intensities) = HapticService.scalePattern(
        const [0, 180, 60, 180],
        const [0, 255, 0, 255],
        multiplier: 0.6,
        amplitudeControl: true,
      );
      expect(pattern, [0, 180, 60, 180]);
      expect(intensities, [0, 153, 0, 153]);
    });

    test('a stronger setting lengthens pulses, never gaps', () {
      final (pattern, intensities) = HapticService.scalePattern(
        const [0, 100, 80, 100],
        const [0, 150, 0, 150],
        multiplier: 1.3,
        amplitudeControl: true,
      );
      expect(pattern, [0, 130, 80, 130]);
      expect(intensities, [0, 195, 0, 195]);
    });

    test('without amplitude control a pulse is not shortened below 40 ms', () {
      final (pattern, _) = HapticService.scalePattern(
        const [0, 50, 100, 200],
        null,
        multiplier: 0.6,
        amplitudeControl: false,
      );
      expect(pattern, [0, HapticService.kMinPerceptiblePulseMs, 100, 120]);
    });

    test('a pulse already shorter than the floor keeps its length', () {
      final (pattern, _) = HapticService.scalePattern(
        const [0, 25],
        null,
        multiplier: 0.6,
        amplitudeControl: false,
      );
      expect(pattern, [0, 25]);
    });
  });

  group('a critical vibration is not cut short', () {
    late VibrationPlatform original;
    late _RecordingVibration platform;
    var now = DateTime(2026, 12, 7, 12);

    setUp(() async {
      original = VibrationPlatform.instance;
      platform = _RecordingVibration();
      VibrationPlatform.instance = platform;
      HapticService.resetForTest();
      now = DateTime(2026, 12, 7, 12);
      HapticService.clock = () => now;
      await HapticService.init();
    });

    tearDown(() {
      VibrationPlatform.instance = original;
      HapticService.resetForTest();
    });

    test('a beacon tick during a STOP pattern is dropped', () async {
      await HapticService.playCue(AlertCue.stop);
      now = now.add(const Duration(milliseconds: 125));
      await HapticService.playCue(AlertCue.tick);
      expect(platform.patterns, hasLength(1));

      now = now.add(
        Duration(milliseconds: AlertCue.stop.haptic.totalDurationMs),
      );
      await HapticService.playCue(AlertCue.tick);
      expect(platform.patterns, hasLength(2));
    });

    test('cancelling releases the motor at once', () async {
      await HapticService.playCue(AlertCue.stop);
      await HapticService.cancel();
      await HapticService.playCue(AlertCue.done);
      expect(platform.patterns, hasLength(2));
    });

    test('a second critical pattern may replace the first', () async {
      await HapticService.playCue(AlertCue.stop);
      now = now.add(const Duration(milliseconds: 100));
      await HapticService.playCue(AlertCue.sos);
      expect(platform.patterns, hasLength(2));
    });

    test('an urgent PROBLEM is protected like a STOP', () async {
      await HapticService.playCue(AlertCue.problem, urgent: true);
      now = now.add(const Duration(milliseconds: 100));
      await HapticService.playCue(AlertCue.tick);
      expect(platform.patterns, hasLength(1));
    });

    test('an ordinary CAUTION does not block what follows', () async {
      await HapticService.playCue(AlertCue.caution);
      now = now.add(const Duration(milliseconds: 50));
      await HapticService.playCue(AlertCue.stop);
      expect(platform.patterns, hasLength(2));
    });
  });

  group('earcon rate limits', () {
    test('the proximity beacon keeps its own rate', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      for (var i = 0; i < 8; i++) {
        final at = start.add(Duration(milliseconds: 125 * i));
        expect(earcons.debugAdmitAt(Earcon.tick, at), isTrue);
      }
    });

    test('beacon ticks do not hold off other earcons', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.tick, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.done,
          start.add(const Duration(milliseconds: 50)),
        ),
        isTrue,
      );
    });

    test('other earcons are still rate limited', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.done, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.done,
          start.add(const Duration(milliseconds: 300)),
        ),
        isFalse,
      );
    });

    test('a CAUTION right after a STOP is held back', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.stop, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.caution,
          start.add(const Duration(milliseconds: 200)),
        ),
        isFalse,
      );
    });

    test('a STOP right after a CAUTION still sounds', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.caution, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.stop,
          start.add(const Duration(milliseconds: 200)),
        ),
        isTrue,
      );
    });

    test('a PROBLEM report is never held back by another sound', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.stop, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.problem,
          start.add(const Duration(milliseconds: 100)),
        ),
        isTrue,
      );
    });

    test('a STOP does not repeat within its own cooldown', () {
      final earcons = EarconService();
      final start = DateTime(2026, 12, 7, 12);
      expect(earcons.debugAdmitAt(Earcon.stop, start), isTrue);
      expect(
        earcons.debugAdmitAt(
          Earcon.stop,
          start.add(const Duration(milliseconds: 500)),
        ),
        isFalse,
      );
    });
  });
}
