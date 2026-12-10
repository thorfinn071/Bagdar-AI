// The camera opens at different presets (navigation and reading), so box
// sizes in pixels must not change the distances they imply.
import 'package:bagdar/camera/camera_capture_profile.dart';
import 'package:bagdar/core/core_feature_policy.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/utils/distance_utils.dart';
import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> initSettings(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues({'num_threads': 3, ...prefs});
    await Settings.instance.init();
    loadFocalLength();
  }

  /// Width in pixels of a car [meters] away, for a lens of [ratio].
  double carWidthPx(double ratio, int longSide, double meters) =>
      1.80 * ratio * longSide / meters;

  group('focal length per long side', () {
    // Saving and reading a calibration is research-only; Core ignores it
    // (see no_camera_metres_test.dart).
    setUp(() {
      Settings.instance.debugSetPolicy(
        const CoreFeaturePolicy(BuildProfile.research),
      );
    });
    tearDown(() {
      Settings.instance.debugResetPolicy();
      loadFocalLength();
    });

    test('one scene gives one distance at every preset', () async {
      await initSettings({});
      for (final longSide in [320, 720, 1280]) {
        final f = kDefaultFocalPerLongSide * longSide;
        // A person 2 m away: 1.70 m tall, 0.48 m across the shoulders.
        final dist = focalDistM(
          'person',
          0,
          0,
          0.48 * f / 2,
          1.70 * f / 2,
          frameLongSidePx: longSide,
        );
        expect(dist, closeTo(2.0, 1e-9), reason: 'long side $longSide');
      }
    });

    test('a calibration at one preset holds at another', () async {
      await initSettings({});
      await calibrateFocalLength(
        'car',
        0,
        0,
        carWidthPx(0.6, 320, 2.0),
        10,
        2.0,
        frameLongSidePx: 320,
      );
      expect(focalPerLongSide, closeTo(0.6, 1e-9));
      expect(Settings.instance.focalPerLongSide, closeTo(0.6, 1e-9));

      final at1280 = focalDistM(
        'car',
        0,
        0,
        carWidthPx(0.6, 1280, 3.0),
        10,
        frameLongSidePx: 1280,
      );
      expect(at1280, closeTo(3.0, 1e-9));
    });

    test('a pixel calibration from the 320 px stream is migrated', () async {
      await initSettings({'focal_length': 230.0, 'is_calibrated': true});

      expect(Settings.instance.focalPerLongSide, closeTo(230 / 320, 1e-9));
      expect(focalPerLongSide, closeTo(230 / 320, 1e-9));
      expect(Settings.instance.isCalibrated, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('focal_length'), isFalse);
    });

    test('a legacy value no lens has asks for a new calibration', () async {
      await initSettings({'focal_length': 1006.0, 'is_calibrated': true});

      expect(Settings.instance.focalPerLongSide, isNull);
      expect(Settings.instance.isCalibrated, isFalse);
      expect(focalPerLongSide, kDefaultFocalPerLongSide);
    });

    test('a frame of unknown size gives no metric distance', () async {
      await initSettings({});
      expect(focalDistM('car', 0, 0, 100, 10, frameLongSidePx: 0), -1.0);
    });
  });

  group('CameraCaptureProfile', () {
    test('navigation asks for medium and reading for high', () {
      expect(
        CameraCaptureProfile.forReading(reading: false).preset,
        ResolutionPreset.medium,
      );
      expect(
        CameraCaptureProfile.forReading(reading: true).preset,
        ResolutionPreset.high,
      );
    });
  });
}
