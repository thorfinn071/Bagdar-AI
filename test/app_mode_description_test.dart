// Regression for safety audit 2026-11-12 finding M-04: the Scan description
// promised a spoken scene description every 4 seconds that Core never gives.
import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/models/app_mode.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingTts extends TtsService {
  final List<String> said = [];
  _RecordingTts() : super.forTesting();

  @override
  void say(
    String text,
    SpeechPriority priority, {
    double pan = 0.0,
    int? trackId,
    String? actionId,
    String? hazardId,
    DateTime? expiresAt,
    bool barge = false,
    bool skipHaptic = false,
  }) => said.add(text);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => AppStrings.setLanguage(AppLanguage.ru));

  test('no language promises periodic narration for Scan', () {
    for (final lang in AppLanguage.values) {
      AppStrings.setLanguage(lang);
      final text = AppMode.scan.description;
      expect(text, isNotEmpty, reason: lang.name);
      expect(text, isNot(contains('4')), reason: lang.name);
    }
  });

  test('Scan indeed announces no objects, as its description says', () async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
    final tts = _RecordingTts();
    final person =
        Track(
            id: 1,
            label: 'person',
            cx: 320,
            cy: 240,
            x1: 220,
            y1: 100,
            x2: 420,
            y2: 460,
            dist: 'very close',
            distM: 0.6,
            initialConf: 0.9,
          )
          ..nearFrameCount = 5
          ..reliableFrames = 5
          ..avgConf = 0.9;
    AlertManager(tts: tts, earcon: EarconService()).processFrame(
      tracks: [person],
      imgW: 640,
      imgH: 480,
      now: DateTime(2025, 1, 1, 12),
      mode: AppMode.scan,
      isCalibrated: true,
      frameCount: 1,
    );
    expect(tts.said, isEmpty);
  });
}
