import 'dart:async';
import 'dart:ui' as ui;

import 'package:bagdar/camera/fall_countdown_controller.dart';
import 'package:bagdar/camera/sos_ui_state.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/services/fall_countdown_notification.dart';
import 'package:bagdar/services/fall_detector.dart';
import 'package:bagdar/services/sos_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/services/voice_command_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MockSos extends SosService {
  _MockSos([this.result = SosResult.sent]);

  final SosResult result;
  var sends = 0;
  @override
  Future<SosResult> sendSos({int retries = kSosRetries}) async {
    sends++;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const notification = MethodChannel('bagdar/fall_countdown');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const sensorChannels = [
    MethodChannel('dev.fluttercommunity.plus/sensors/method'),
    MethodChannel('dev.fluttercommunity.plus/sensors/user_accel'),
  ];

  setUp(() {
    for (final channel in sensorChannels) {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
    }
  });
  tearDown(() {
    for (final channel in [...sensorChannels, notification]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  Future<void> cancelAction(Map<Object?, Object?> arguments) async {
    final receipt = Completer<void>();
    ui.channelBuffers.push(
      notification.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('cancelAction', arguments),
      ),
      (_) => receipt.complete(),
    );
    await receipt.future;
  }

  for (final type in FallClass.values) {
    testWidgets('the entire countdown stays available for ${type.name}', (
      tester,
    ) async {
      final sos = _MockSos();
      final commands = <FeedbackCommand>[];
      final controller = FallCountdownController(
        tts: TtsService.forTesting(),
        sos: sos,
        voice: VoiceCommandService(),
        prepareVoiceInput: () async => false,
        onSafetyFeedback: commands.add,
        clock: tester.binding.clock.now,
      );
      addTearDown(controller.dispose);
      controller.start(fallClass: type);
      expect(controller.secondsLeft, type == FallClass.tumble ? 15 : 30);
      expect(commands.first.earcon, FeedbackEarcon.none);
      expect(commands.first.hapticPattern, FeedbackHapticPattern.sos);
      await tester.pump(Duration(seconds: controller.secondsLeft - 1));
      expect(controller.active, isTrue);
      expect(sos.sends, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(sos.sends, 1);
      expect(controller.uiState.result, SosResult.sent);
      expect(commands.last.hapticPattern, FeedbackHapticPattern.sos);
    });
  }

  for (final (result, pattern) in [
    (SosResult.composerOpened, FeedbackHapticPattern.sos),
    (SosResult.dialerOpened, FeedbackHapticPattern.sos),
    (SosResult.error, FeedbackHapticPattern.sensingDegraded),
  ]) {
    testWidgets('after a fall, ${result.name} has its own vibration', (
      tester,
    ) async {
      final commands = <FeedbackCommand>[];
      final controller = FallCountdownController(
        tts: TtsService.forTesting(),
        sos: _MockSos(result),
        voice: VoiceCommandService(),
        prepareVoiceInput: () async => false,
        onSafetyFeedback: commands.add,
        clock: tester.binding.clock.now,
      )..initForTesting(secondsLeft: 15);
      addTearDown(controller.dispose);
      controller.sendNow();
      await tester.pump();
      expect(commands.map((c) => c.hapticPattern), [
        FeedbackHapticPattern.sos,
        pattern,
      ]);
    });
  }

  testWidgets('a last-second first action reserves three seconds', (
    tester,
  ) async {
    final sos = _MockSos();
    final controller = FallCountdownController(
      tts: TtsService.forTesting(),
      sos: sos,
      voice: VoiceCommandService(),
      clock: tester.binding.clock.now,
      onSafetyFeedback: (_) {},
    )..initForTesting(secondsLeft: 1);
    addTearDown(controller.dispose);
    await tester.pump(const Duration(milliseconds: 900));
    controller.notifyTouch();
    await tester.pump(const Duration(milliseconds: 2950));
    expect(controller.active, isTrue);
    expect(sos.sends, 0);
    controller.notifyTouch();
    expect(controller.uiState.phase, SosUiPhase.cancelled);
  });

  testWidgets(
    'background notification needs two distinct actions for the active incident',
    (tester) async {
      final shown = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(notification, (call) async {
        if (call.method == 'show') shown.add(Map.of(call.arguments as Map));
        return null;
      });
      final sos = _MockSos();
      final controller = FallCountdownController(
        tts: TtsService.forTesting(),
        sos: sos,
        voice: VoiceCommandService(),
        prepareVoiceInput: () async => false,
        notification: FallCountdownNotification(),
        clock: tester.binding.clock.now,
        onSafetyFeedback: (_) {},
      );
      addTearDown(controller.dispose);
      controller.start();
      controller.setForeground(false);
      await tester.pump();
      final first = shown.single;
      await cancelAction(first);
      await tester.pump();
      expect(controller.uiState.cancelConfirmationPending, isTrue);
      await cancelAction(first);
      expect(controller.active, isTrue);
      await cancelAction({...shown.last, 'incident': -1});
      expect(controller.active, isTrue);
      await cancelAction(shown.last);
      expect(controller.uiState.phase, SosUiPhase.cancelled);
      expect(sos.sends, 0);
    },
  );

  testWidgets('returning after an elapsed deadline submits only once', (
    tester,
  ) async {
    var instant = DateTime.utc(2026, 1, 1);
    final sos = _MockSos();
    final controller = FallCountdownController(
      tts: TtsService.forTesting(),
      sos: sos,
      voice: VoiceCommandService(),
      onSafetyFeedback: (_) {},
      clock: () => instant,
    )..initForTesting(secondsLeft: 15);
    addTearDown(controller.dispose);
    controller.setForeground(false);
    instant = instant.add(const Duration(seconds: 25));
    controller.setForeground(true);
    controller.setForeground(false);
    await tester.pump();
    expect(sos.sends, 1);
    expect(controller.uiState.result, SosResult.sent);
  });

  testWidgets(
    'follow-up uncertainty remains visible alongside the primary status',
    (tester) async {
      final controller = FallCountdownController(
        tts: TtsService.forTesting(),
        sos: _MockSos(),
        voice: VoiceCommandService(),
        onSafetyFeedback: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.sendManually();
      controller.reportFollowUp(SosResult.sendUnconfirmed);
      expect(controller.uiState.result, SosResult.sent);
      expect(controller.uiState.followUpProblem, isTrue);
      controller.dismissStatus();
      expect(controller.uiState.phase, SosUiPhase.idle);
    },
  );
}
