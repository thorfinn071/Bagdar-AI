// Regression for safety audit 2026-11-12 finding M-03: after a GPU load fails
// and YOLO falls back to CPU, the service must report the backend it runs on.
import 'dart:async';

import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bagdar/yolo');
  final models = ModelService.instance;
  late List<bool> loadRequests;
  late bool gpuFails;
  Completer<void>? closingModel;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
    loadRequests = [];
    gpuFails = true;
    closingModel = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'loadYoloModel') {
        final gpu = (call.arguments as Map)['useGpu'] as bool;
        loadRequests.add(gpu);
        if (gpu && gpuFails) {
          throw PlatformException(code: 'gpu_delegate_failed');
        }
      }
      if (call.method == 'closeYoloModel') await closingModel?.future;
      return 'ok';
    });
  });

  tearDown(() async {
    await models.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('a GPU load that falls back reports CPU and the reason', () async {
    await models.loadYolo(useGpu: true, numThreads: 2);

    expect(loadRequests, [true, false]);
    expect(models.yoloLoaded, isTrue);
    expect(models.yoloOnGpu, isFalse);
    expect(models.yoloGpuFallbackReason, 'gpu_load_failed:gpu_delegate_failed');
  });

  test('a successful GPU load reports GPU and no fallback', () async {
    gpuFails = false;
    await models.loadYolo(useGpu: true, numThreads: 2);

    expect(loadRequests, [true]);
    expect(models.yoloOnGpu, isTrue);
    expect(models.yoloGpuFallbackReason, isNull);
  });

  test('a CPU load reports CPU and no fallback', () async {
    await models.loadYolo(useGpu: false, numThreads: 2);

    expect(models.yoloOnGpu, isFalse);
    expect(models.yoloGpuFallbackReason, isNull);
  });

  test('a reopened camera waits for the previous model to close', () async {
    await models.loadYolo(useGpu: false, numThreads: 2);
    final gate = closingModel = Completer<void>();
    final closing = models.dispose();
    final reopening = models.loadYolo(useGpu: false, numThreads: 2);

    await Future<void>.delayed(Duration.zero);
    expect(models.canInferYolo, isFalse);
    expect(loadRequests, [false]);
    closingModel = null;
    gate.complete();

    await closing;
    await reopening;
    expect(loadRequests, [false, false]);
    expect(models.canInferYolo, isTrue);
  });
}
