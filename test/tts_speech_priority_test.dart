import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/services/native_tts_bridge.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';

/// Informational speech (status, prompts, text read aloud) must never hold
/// back a warning. See docs/bagdar-speech-policy.md, "Priority".
void main() {
  const channel = MethodChannel('flutter_tts');

  late List<String> spoken;
  late int stops;
  late DateTime now;
  late FlutterTts tts;
  late TtsService service;

  setUp(() {
    spoken = [];
    stops = 0;
    now = DateTime.utc(2026, 12, 7, 10);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    NativeTtsBridge.debugResetInstance();
  });

  void start(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'stop') stops++;
      if (call.method == 'speak') spoken.add(call.arguments as String);
      return 1;
    });
    tts = FlutterTts();
    service = TtsService.forPlaybackTesting(tts: tts, now: () => now);
  }

  Future<void> started() =>
      tts.platformCallHandler(const MethodCall('speak.onStart'));
  Future<void> completed() =>
      tts.platformCallHandler(const MethodCall('speak.onComplete'));

  testWidgets('a warning cuts off information that is playing', (tester) async {
    start(tester);
    service.say('System status. Camera on.', SpeechPriority.info);
    await tester.pump();
    await started();

    service.say('Wipe the lens.', SpeechPriority.warning);
    await tester.pump();

    expect(stops, 1);
    expect(spoken, ['System status. Camera on.', 'Wipe the lens.']);

    await started();
    await completed();
    now = now.add(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 3));
    // The interrupted information is dropped, not repeated.
    expect(spoken, ['System status. Camera on.', 'Wipe the lens.']);
    expect(service.queueSnapshot, isEmpty);
    await service.stop();
  });

  testWidgets('a warning does not cut off another warning', (tester) async {
    start(tester);
    service.say('Battery 15 percent.', SpeechPriority.warning);
    await tester.pump();
    await started();

    service.say('Slow down. You are running.', SpeechPriority.warning);
    await tester.pump();

    expect(stops, 0);
    expect(spoken, ['Battery 15 percent.']);
    expect(service.queueSnapshot.single.text, 'Slow down. You are running.');
    await service.stop();
  });

  testWidgets('a warning waits for a voice-command prompt to finish', (
    tester,
  ) async {
    start(tester);
    final playback = service.speakInteraction('Say a command.');
    await tester.pump();
    await started();

    service.say('Wipe the lens.', SpeechPriority.warning);
    await tester.pump();

    // Cutting the prompt off would end the voice session.
    expect(stops, 0);
    expect(spoken, ['Say a command.']);
    expect(service.queueSnapshot.single.text, 'Wipe the lens.');

    await completed();
    await tester.pump();
    expect(spoken, ['Say a command.', 'Wipe the lens.']);

    await started();
    await completed();
    await tester.pump(const Duration(milliseconds: 50));
    expect(await playback, isTrue);
    await service.stop();
  });

  testWidgets('information does not cut off information', (tester) async {
    start(tester);
    service.say('First line of text.', SpeechPriority.info);
    await tester.pump();
    await started();

    service.say('Second line of text.', SpeechPriority.info);
    await tester.pump();

    expect(stops, 0);
    expect(spoken, ['First line of text.']);
    await service.stop();
  });

  testWidgets('a warning is said without the pause between sentences', (
    tester,
  ) async {
    start(tester);
    service.say('Scanning resumed.', SpeechPriority.info);
    await tester.pump();
    await started();
    await completed();

    service.say('Check the lens.', SpeechPriority.warning);
    await tester.pump();
    expect(spoken, ['Scanning resumed.', 'Check the lens.']);
    await service.stop();
  });

  testWidgets('information still waits for the pause between sentences', (
    tester,
  ) async {
    start(tester);
    service.say('Scanning resumed.', SpeechPriority.info);
    await tester.pump();
    await started();
    await completed();

    service.say('Battery 50 percent.', SpeechPriority.info);
    await tester.pump();
    expect(spoken, ['Scanning resumed.']);

    now = now.add(const Duration(milliseconds: 1000));
    await tester.pump(const Duration(milliseconds: 1000));
    expect(spoken, ['Scanning resumed.', 'Battery 50 percent.']);
    await service.stop();
  });
}
