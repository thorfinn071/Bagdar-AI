import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/voice/inspection_voice_commands.dart';
import 'package:bagdar/services/voice/inspection_voice_coordinator.dart';
import 'package:bagdar/services/voice/voice_input.dart';
import 'support/fake_onboarding_voice_input.dart';

Future<void> drain() async {
  for (var i = 0; i < 25; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// The privacy notice is said before the first microphone permission
/// request, and again only when that permission has to be asked again.
void main() {
  late FakeOnboardingVoiceInput input;
  late List<String> speech;
  late bool heard;
  late int recorded;
  late bool played;
  late InspectionVoiceCoordinator voice;
  final privacy = inspectionVoiceText(
    InspectionVoiceCopy.privacy,
    AppLanguage.en,
  );
  final prompt = inspectionVoiceText(
    InspectionVoiceCopy.prompt,
    AppLanguage.en,
  );

  setUp(() {
    input = FakeOnboardingVoiceInput();
    speech = [];
    heard = false;
    recorded = 0;
    played = true;
    voice = InspectionVoiceCoordinator(
      input: input,
      language: () => AppLanguage.en,
      canInteract: () => true,
      speak: (text) async {
        speech.add(text);
        return played;
      },
      execute: (_) async => 'status',
      privacyNoticeHeard: () => heard,
      onPrivacyNoticeHeard: () {
        heard = true;
        recorded++;
      },
    );
  });
  tearDown(() async {
    voice.dispose();
    await drain();
  });

  test(
    'the first use says the notice before asking for the microphone',
    () async {
      unawaited(voice.start());
      await drain();
      expect(speech, [privacy, prompt]);
      expect(input.permissionRequests, [true]);
      expect(recorded, 1);
    },
  );

  test('a later use goes straight to the prompt', () async {
    heard = true;
    unawaited(voice.start());
    await drain();
    expect(speech, [prompt]);
    expect(input.permissionRequests, [false]);
    expect(recorded, 0);
  });

  test(
    'the notice returns when the microphone must be asked for again',
    () async {
      heard = true;
      input.availability = VoiceInputAvailability.permissionDenied;
      unawaited(voice.start());
      await drain();
      expect(speech.first, privacy);
      expect(input.permissionRequests, [false, true]);
    },
  );

  test('a notice that did not play is not recorded as heard', () async {
    played = false;
    await voice.start();
    expect(speech, [privacy]);
    expect(recorded, 0);
    expect(input.permissionRequests, isEmpty);
  });

  test('the notice no longer promises a future wake word', () {
    for (final lang in AppLanguage.values) {
      final text = inspectionVoiceText(InspectionVoiceCopy.privacy, lang);
      expect(text, isNot(contains('Wake word')));
      expect(text, isNot(contains('Багдар')));
      expect(text, isNot(contains('Бағдар')));
    }
  });
}
