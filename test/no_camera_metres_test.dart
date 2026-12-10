// A single camera and MiDaS relative depth cannot state metres, so no alert
// built from them may say or show a distance in metres (CLAUDE.md, speech
// policy). The "stand a person 2 m away" calibration is research-only (H-10).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/core/core_feature_policy.dart';
import 'package:bagdar/models/a11y_prefs.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/models/external_hazard.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/bazaar_livestock_service.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:bagdar/utils/decision_engine.dart';
import 'package:bagdar/utils/distance_utils.dart';

class _RecordingTts extends TtsService {
  final List<String> spoken = [];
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
  }) {
    spoken.add(text);
  }
}

/// Every metre phrase was a `toStringAsFixed(1)` number, often after `~`.
final _metrePattern = RegExp(r'\d[.,]\d|~');

void _expectNoMetres(String text, String where) {
  expect(
    _metrePattern.hasMatch(text),
    isFalse,
    reason: '$where says a distance: "$text"',
  );
}

Track _track({
  required int id,
  required String label,
  required String dist,
  required double distM,
  bool approaching = false,
  bool fastTrack = false,
}) =>
    Track(
        id: id,
        label: label,
        cx: 320,
        cy: 240,
        x1: 250,
        y1: 160,
        x2: 390,
        y2: 330,
        dist: dist,
        distM: distM,
        initialConf: 0.9,
      )
      ..nearFrameCount = 5
      ..reliableFrames = 5
      ..avgConf = 0.9
      ..approaching = approaching
      ..fastTrack = fastTrack;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    Settings.instance.debugResetPolicy();
    AppStrings.setLanguage(AppLanguage.ru);
  });

  group('object alerts carry no metres', () {
    for (final language in AppLanguage.values) {
      test(
        'very close, close, far and approaching: ${language.name}',
        () async {
          SharedPreferences.setMockInitialValues({});
          await Settings.instance.init();
          await Settings.instance.setVerbosity(Verbosity.detailed);
          AppStrings.setLanguage(language);

          final tts = _RecordingTts();
          final mgr = AlertManager(tts: tts, earcon: EarconService());
          final built = <String>[];
          final distances = <double?>[];
          mgr.onObjectAlertCandidate = (candidate, _) {
            built.add(candidate.text);
            distances.add(candidate.distanceM);
          };

          final t0 = DateTime(2026, 12, 10, 12);
          for (var frame = 0; frame < 4; frame++) {
            mgr.processObjectFrame(
              tracks: [
                _track(
                  id: 1,
                  label: 'person',
                  dist: 'very close',
                  distM: 0.5,
                  fastTrack: true,
                ),
                _track(id: 2, label: 'car', dist: 'close', distM: 1.8),
                _track(
                  id: 3,
                  label: 'car',
                  dist: 'far',
                  distM: 6.2,
                  approaching: true,
                ),
              ],
              imgW: 640,
              imgH: 480,
              now: t0.add(Duration(seconds: 10 * frame)),
              frameCount: frame,
            );
          }

          expect(built, isNotEmpty, reason: 'no alert text was built');
          expect(tts.spoken, isNotEmpty, reason: 'nothing was spoken');
          for (final text in built) {
            _expectNoMetres(text, 'built alert');
          }
          for (final text in tts.spoken) {
            _expectNoMetres(text, 'spoken alert');
          }
          // The distance still reaches the filter for escalation; it is only
          // never put into words.
          expect(distances, contains(0.5));
        },
      );
    }
  });

  test('a narrow corridor is reported without its width', () {
    AppStrings.setLanguage(AppLanguage.en);
    final decision = DecisionEngine().evaluate((0.9, 'left'));
    expect(decision, isNotNull);
    expect(
      decision!.text,
      '${S.get('narrow')} ${S.get('deviate')} ${S.get('nav_left')}.',
    );
    _expectNoMetres(decision.text, 'corridor hint');
  });

  test(
    'a livestock announcement keeps its distance out of the words',
    () async {
      SharedPreferences.setMockInitialValues({});
      Settings.instance.debugSetPolicy(
        const CoreFeaturePolicy(BuildProfile.research),
      );
      await Settings.instance.init();
      await Settings.instance.setLivestockAwareness(true);
      AppStrings.setLanguage(AppLanguage.en);

      final service = BazaarLivestockService.instance..reset();
      final events = <ExternalHazardEvent>[];
      service.onHazard = events.add;
      addTearDown(() {
        service.onHazard = null;
        service.reset();
      });

      service.feedLabels(['cow'], trackDistances: {'cow': 2.3});

      expect(events, hasLength(1));
      expect(events.single.text, S.alert('livestock_cow'));
      _expectNoMetres(events.single.text, 'livestock');
      expect(events.single.distanceM, 2.3);
    },
  );

  group('focal calibration is research-only (H-10)', () {
    const saved = <String, Object>{
      'num_threads': 3,
      'focal_per_long_side': 0.6,
      'is_calibrated': true,
    };

    test('Core ignores a saved calibration and cannot save one', () async {
      SharedPreferences.setMockInitialValues(saved);
      await Settings.instance.init();
      expect(BuildProfile.current, BuildProfile.core);

      expect(Settings.instance.isCalibrated, isFalse);
      expect(Settings.instance.focalPerLongSide, isNull);
      loadFocalLength();
      expect(focalPerLongSide, kDefaultFocalPerLongSide);

      await Settings.instance.setFocalPerLongSide(0.7);
      await Settings.instance.setIsCalibrated(true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('focal_per_long_side'), 0.6);
      expect(Settings.instance.isCalibrated, isFalse);
    });

    test('research reads and saves the calibration', () async {
      SharedPreferences.setMockInitialValues(saved);
      Settings.instance.debugSetPolicy(
        const CoreFeaturePolicy(BuildProfile.research),
      );
      // The loaded focal length is a global; give later tests the default.
      addTearDown(() {
        Settings.instance.debugResetPolicy();
        loadFocalLength();
      });
      await Settings.instance.init();

      expect(Settings.instance.isCalibrated, isTrue);
      expect(Settings.instance.focalPerLongSide, 0.6);
      await Settings.instance.setFocalPerLongSide(0.7);
      expect(Settings.instance.focalPerLongSide, 0.7);
      loadFocalLength();
      expect(focalPerLongSide, 0.7);
    });
  });

  test('only measured ranges may use the metre word', () {
    // The smart-cane pod measures its range; navigation distances come from
    // GPS. Neither is a single-camera or MiDaS estimate.
    const allowed = {
      'lib/services/oscp_service.dart',
      'lib/widgets/nav_hud.dart',
    };
    final users = <String>{};
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (path == 'lib/models/strings.dart') continue;
      if (entity.readAsStringSync().contains("'approx_meters'")) {
        users.add(path);
      }
    }
    expect(users, allowed);
  });
}
