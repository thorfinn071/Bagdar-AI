import 'package:bagdar/camera/alert_phrases.dart';
import 'package:bagdar/models/a11y_prefs.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/feedback_dispatcher.dart';
import 'package:bagdar/safety/planning/safety_action.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    AppStrings.setLanguage(AppLanguage.en);
    AppStrings.setAlertLanguage(null);
  });
  tearDown(() {
    AppStrings.setLanguage(AppLanguage.ru);
    AppStrings.setAlertLanguage(null);
  });

  group('which objects are named', () {
    test('a confident person is named', () {
      expect(
        nameableLabel('person', avgConf: 0.8, reliableFrames: 5),
        'person',
      );
    });

    test('a doubtful detection is only an obstacle', () {
      expect(nameableLabel('person', avgConf: 0.5, reliableFrames: 5), isNull);
      expect(nameableLabel('person', avgConf: 0.9, reliableFrames: 2), isNull);
    });

    test('classes that do not change the response are never named', () {
      expect(nameableLabel('chair', avgConf: 0.95, reliableFrames: 9), isNull);
    });
  });

  group('STOP phrases', () {
    test('put the action first, then side, then what', () {
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'left',
        verbosity: Verbosity.normal,
        label: 'person',
      );
      expect(phrase.text, 'Stop. Person on the left.');
      expect(phrase.speechKey, 'object_stop_left:alert_what_person');
      expect(phrase.commandText, phrase.text);
    });

    test('an unnamed hazard uses the plain obstacle phrase', () {
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'ahead',
        verbosity: Verbosity.normal,
      );
      expect(phrase.speechKey, 'generic_obstacle_stop');
      expect(phrase.text, 'Stop. Obstacle ahead.');
      // A plain phrase is carried by its key, so the same STOP from depth
      // and from the detector is recognised as one.
      expect(phrase.commandText, isNull);
    });

    test('a STOP with no supported side names no direction', () {
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'unplaced',
        verbosity: Verbosity.normal,
        label: 'car',
      );
      expect(phrase.text, 'Stop. Vehicle nearby.');
    });

    test('minimal verbosity says only the action and side', () {
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'left',
        verbosity: Verbosity.minimal,
        label: 'person',
      );
      expect(phrase.text, 'Stop, left.');
    });
  });

  group('warning phrases', () {
    test('a named object starts with its name', () {
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'left',
        verbosity: Verbosity.normal,
        label: 'person',
      );
      expect(phrase.text, 'Person on the left.');
    });

    test('an unplaced warning is said to be ahead', () {
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'unplaced',
        verbosity: Verbosity.normal,
      );
      expect(phrase.speechKey, 'generic_obstacle_ahead');
    });

    test('an approaching object says so', () {
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'ahead',
        verbosity: Verbosity.normal,
        approaching: true,
        label: 'bicycle',
      );
      expect(phrase.text, 'Bicycle approaching ahead.');
    });

    test('an unnamed approaching object is "something"', () {
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'ahead',
        verbosity: Verbosity.normal,
        approaching: true,
      );
      expect(phrase.text, 'Something approaching ahead.');
    });

    test('minimal verbosity keeps "approaching"', () {
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'ahead',
        verbosity: Verbosity.minimal,
        approaching: true,
        label: 'car',
      );
      expect(phrase.text, 'Approaching, ahead.');
    });
  });

  group('capitalisation', () {
    test('a noun after "Stop." starts a sentence in Russian', () {
      AppStrings.setLanguage(AppLanguage.ru);
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'left',
        verbosity: Verbosity.normal,
        label: 'person',
      );
      expect(phrase.text, 'Стоп. Человек слева.');
    });

    test('a noun inside a sentence stays lower case', () {
      AppStrings.setLanguage(AppLanguage.ru);
      final phrase = objectAlertPhrase(
        critical: false,
        side: 'left',
        verbosity: Verbosity.normal,
        label: 'person',
      );
      expect(phrase.text, 'Слева человек.');
    });

    test('phrases follow the alert language, not the UI language', () {
      AppStrings.setLanguage(AppLanguage.kk);
      AppStrings.setAlertLanguage(AppLanguage.ru);
      final phrase = objectAlertPhrase(
        critical: true,
        side: 'left',
        verbosity: Verbosity.normal,
        label: 'person',
      );
      expect(phrase.text, 'Стоп. Человек слева.');
    });
  });

  group('cue when speech fails', () {
    FeedbackCommand command(
      SafetyPriority priority,
      FeedbackCommandSource source,
    ) => FeedbackCommand(
      actionId: 'a',
      sceneRevision: 1,
      speechKey: 'generic_obstacle_ahead',
      earcon: FeedbackEarcon.none,
      hapticPattern: FeedbackHapticPattern.none,
      priority: priority,
      source: source,
      actionKind: null,
      direction: null,
      urgency: 0.5,
      canInterrupt: false,
      replaceKey: 'k',
      createdAt: DateTime.utc(2026, 12, 7),
      expiresAt: DateTime.utc(2026, 12, 7, 0, 0, 5),
      ruleId: 'R',
      hazardIds: const ['h'],
    );

    test('an emergency falls back to STOP', () {
      expect(
        FeedbackDispatcher.fallbackHapticFor(
          command(
            SafetyPriority.p0Emergency,
            FeedbackCommandSource.objectHazard,
          ),
        ),
        FeedbackHapticPattern.immediateStop,
      );
    });

    test('a hazard warning falls back to CAUTION, not PROBLEM', () {
      for (final source in [
        FeedbackCommandSource.objectHazard,
        FeedbackCommandSource.depthHazard,
      ]) {
        expect(
          FeedbackDispatcher.fallbackHapticFor(
            command(SafetyPriority.p1Correction, source),
          ),
          FeedbackHapticPattern.caution,
        );
      }
    });
  });
}
