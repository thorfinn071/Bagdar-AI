import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import '../camera/yolo_detection.dart';
import '../camera/yuv420_frame.dart';
import '../core/build_profile.dart';
import '../core/performance/perception_scheduler.dart';
import '../models/constants.dart';
import '../models/model_bakeoff_contract.dart';
import 'settings_service.dart';
import 'depth_provider.dart';
import 'ncnn_depth_provider.dart';
import 'device_capability.dart';
import 'thermal_monitor.dart';

enum YoloInputTier { small, standard }

class ModelService {
  static final ModelService instance = ModelService._();
  ModelService._();

  // Safety audit 2026-06 fix A-1: callback when YOLO cannot be recovered
  void Function()? onYoloUnavailable;

  YoloDetectionDecoder? _yoloDecoder;
  Future<Object?>? _yoloInFlight;
  Future<void>? _yoloLifecycle;
  Future<void>? _disposal;
  int _disposeGeneration = 0;
  bool _yoloInferenceTimedOut = false;
  bool _yoloLifecycleTimedOut = false;
  int _yoloLateReplies = 0;
  int _yoloBackendRevision = 0;
  DepthProvider? _depthProvider;
  Future<bool>? _depthLoading;
  int _depthGeneration = 0;

  bool _yoloLoaded = false;
  bool _midasLoaded = false;
  YoloInputTier _currentYoloTier = YoloInputTier.standard;
  Set<String>? _availableAssets;
  int _lastLoadThreads = 2;

  /// Backend the loaded interpreter actually runs on, not the one asked for.
  bool _lastLoadGpu = false;
  String? _yoloGpuFallbackReason;
  bool _yoloReloadBusy = false;

  static const String _standardYoloAsset = 'assets/yolov8n_int8.tflite';
  static const String _smallYoloAsset = 'assets/yolov8n_320_int8.tflite';
  static const String _yoloLabels = 'assets/labels.txt';
  static MethodChannel get _yoloChannel =>
      defaultTargetPlatform == TargetPlatform.android
      ? const MethodChannel('bagdar/yolo')
      : const MethodChannel('flutter_vision');

  DepthProvider? get depthProvider => _depthProvider;
  YoloInputTier get currentYoloTier => _currentYoloTier;

  bool get yoloLoaded => _yoloLoaded;

  /// Whether the loaded YOLO interpreter runs on the GPU delegate.
  bool get yoloOnGpu => _yoloLoaded && _lastLoadGpu;

  /// Why a requested GPU load fell back to CPU; null when it did not.
  String? get yoloGpuFallbackReason => _yoloGpuFallbackReason;
  int get yoloBackendRevision => _yoloBackendRevision;
  int get yoloLateReplies => _yoloLateReplies;
  bool get yoloLoading => _yoloLifecycle != null;
  bool get yoloQuarantined => _yoloInferenceTimedOut || _yoloLifecycleTimedOut;
  bool get canInferYolo =>
      _yoloLoaded && _yoloInFlight == null && !yoloLoading && _disposal == null;
  bool get midasLoaded => _midasLoaded;
  bool get depthLoading => _depthLoading != null;
  ProductionModelSelection get productionSelection =>
      BagdarModelCatalog.productionSelection;
  List<ModelArtifactContract> get detectorExperiments =>
      BagdarModelCatalog.detectorExperiments;

  /// ARCore currently owns a second camera session and cannot be aligned to
  /// the Flutter image stream. Core therefore always keeps it disabled.
  /// Research builds require both a compile-time profile and explicit opt-in.
  static bool independentHardwareCameraAllowed({
    required BuildProfile profile,
    required bool userRequested,
  }) => profile.isResearch && userRequested;

  Future<void> init() async {}

  Future<bool> hasSmallYoloAsset() async {
    final assets = await _loadAssetManifest();
    return assets.contains(_smallYoloAsset);
  }

  Future<Set<String>> _loadAssetManifest() async {
    if (_availableAssets != null) return _availableAssets!;
    try {
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      _availableAssets = manifest.listAssets().toSet();
    } catch (e) {
      debugPrint('ModelService: AssetManifest load failed ($e)');
      _availableAssets = <String>{};
    }
    return _availableAssets!;
  }

  Future<String> _resolveYoloModelPath(YoloInputTier tier) async {
    if (tier == YoloInputTier.small) {
      final haveSmall = await hasSmallYoloAsset();
      if (haveSmall) return _smallYoloAsset;
    }
    return _standardYoloAsset;
  }

  Future<YoloInputTier> _desiredTierForDevice() async {
    try {
      final caps = DeviceCapabilityProbe.cached;
      if (caps.isLowEnd) return YoloInputTier.small;
    } catch (_) {}
    return YoloInputTier.standard;
  }

  Future<void> loadYolo({
    bool? useGpu,
    int? numThreads,
    ThermalSeverity thermalSeverity = ThermalSeverity.normal,
  }) {
    final closing = _disposal;
    if (closing != null) {
      final generation = _disposeGeneration;
      return closing.timeout(_modelLifecycleWait).then<void>((_) async {
        if (generation != _disposeGeneration) return;
        await loadYolo(
          useGpu: useGpu,
          numThreads: numThreads,
          thermalSeverity: thermalSeverity,
        );
      });
    }
    final gpu = useGpu ?? Settings.instance.useGpu;
    final threads = numThreads ?? Settings.instance.numThreads;
    return _changeYoloBackend((revision) async {
      final tier = _heatRequestsSmall(thermalSeverity)
          ? YoloInputTier.small
          : await _desiredTierForDevice();
      await _loadYoloAtTier(
        tier: tier,
        gpu: gpu,
        threads: threads,
        revision: revision,
      );
    });
  }

  static const _modelLifecycleWait = Duration(seconds: 30);

  Future<void> _changeYoloBackend(Future<void> Function(int) change) {
    if (yoloLoading || _disposal != null) {
      return Future.error(PlatformException(code: 'YOLO_LIFECYCLE_BUSY'));
    }
    final revision = ++_yoloBackendRevision;
    _yoloLoaded = false;
    final lifecycle = Future<void>.microtask(() => change(revision))
        .whenComplete(() {
          _yoloLifecycle = null;
          _yoloLifecycleTimedOut = false;
        });
    _yoloLifecycle = lifecycle;
    // The host may proceed, while the lifecycle retains exclusive ownership.
    return lifecycle.timeout(
      _modelLifecycleWait,
      onTimeout: () {
        _yoloLifecycleTimedOut = true;
        throw PlatformException(code: 'YOLO_LIFECYCLE_TIMEOUT');
      },
    );
  }

  Future<YoloDecodeResult> inferYolo(UprightYuv420Frame frame) async {
    final decoder = _yoloDecoder;
    if (!_yoloLoaded || decoder == null) {
      throw PlatformException(code: 'MODEL_NOT_LOADED');
    }
    if (!canInferYolo) {
      throw PlatformException(code: 'YOLO_INFERENCE_IN_FLIGHT');
    }
    // flutter_vision 2.0.0 Android concatenates chunks [0], [2], [1]
    // before NV21 conversion. Supply packed Y and interleaved VU here.
    // Read the untyped reply so one malformed row cannot prevent decoding
    // valid neighbors in the same native batch.
    final elapsed = Stopwatch()..start();
    final response = _yoloChannel
        .invokeMethod<Object?>('yoloOnFrame', {
          'bytesList': [frame.luma, Uint8List(0), frame.chromaVu],
          'imageHeight': frame.height,
          'imageWidth': frame.width,
          'iouThreshold': 0.45,
          'confThreshold': kDetConfThreshold,
          'classThreshold': kDetConfThreshold,
        })
        .whenComplete(() {
          if (_yoloInferenceTimedOut) _yoloLateReplies++;
          _yoloInFlight = null;
          _yoloInferenceTimedOut = false;
        });
    _yoloInFlight = response;
    final reply = await response.timeout(
      perceptionResultDeadline,
      onTimeout: () {
        _yoloInferenceTimedOut = true;
        throw PlatformException(code: 'YOLO_INFERENCE_TIMEOUT');
      },
    );
    if (elapsed.elapsed >= perceptionResultDeadline) {
      _yoloLateReplies++;
      throw PlatformException(code: 'YOLO_INFERENCE_TIMEOUT');
    }
    return decoder.decode(reply, frame.size);
  }

  Future<void> _closeYoloModel() async {
    // The Dart gate also covers transitions between camera screens and model
    // reloads, where the plugin's busy response would otherwise look empty.
    try {
      await _yoloInFlight;
    } catch (_) {
      // A settled failure still releases the owner; closing is safe now.
    }
    await _yoloChannel.invokeMethod<Object?>('closeYoloModel');
  }

  Future<void> _loadYoloAtTier({
    required YoloInputTier tier,
    required bool gpu,
    required int threads,
    required int revision,
  }) async {
    _yoloDecoder ??= YoloDetectionDecoder(
      const LineSplitter().convert(await rootBundle.loadString(_yoloLabels)),
    );
    final modelPath = await _resolveYoloModelPath(tier);
    final effectiveTier = modelPath == _standardYoloAsset
        ? YoloInputTier.standard
        : tier;

    Future<void> tryLoad(bool gpuVal) async {
      if (revision != _yoloBackendRevision) return;
      await _closeYoloModel();
      if (revision != _yoloBackendRevision) return;
      await _yoloChannel.invokeMethod<Object?>('loadYoloModel', {
        'labels': _yoloLabels,
        'modelPath': modelPath,
        'modelVersion': 'yolov8',
        'numThreads': threads,
        'useGpu': gpuVal,
        'isAsset': true,
        // The bundled graph has quantized internal weights and FLOAT32 I/O.
        'quantization': false,
        'rotation': 0, // Frames reach the plugin in their final upright axes.
      });
    }

    var onGpu = gpu;
    String? fallbackReason;
    try {
      await tryLoad(gpu);
    } catch (error) {
      if (!gpu) rethrow;
      fallbackReason = error is PlatformException
          ? 'gpu_load_failed:${error.code}'
          : 'gpu_load_failed:${error.runtimeType}';
      onGpu = false;
      await tryLoad(false);
    }
    if (revision != _yoloBackendRevision) return;
    _yoloLoaded = true;
    _currentYoloTier = effectiveTier;
    _lastLoadThreads = threads;
    // Later reloads (thermal tier changes) reuse the backend that worked.
    _lastLoadGpu = onGpu;
    _yoloGpuFallbackReason = fallbackReason;
    debugPrint(
      'ModelService: YOLO loaded tier=$effectiveTier '
      'path=$modelPath gpu=$onGpu threads=$threads'
      '${fallbackReason == null ? '' : ' fallback=$fallbackReason'}',
    );
  }

  /// B-1: Adaptive YOLO input size with thermal awareness.
  ///
  /// At `ThermalSeverity.hot/critical` we swap to a 320×320 small-tier
  /// model (~30-40% inference time reduction) so the burst-frame mechanism
  /// in `PerformanceThrottler` stays effective even under sustained heat.
  ///
  /// This thermal path remains on the pinned YOLOv8 family. Stage 6 does not
  /// infer candidate recall from resolution; promotion requires recorded-scene
  /// and named-device evidence.
  ///
  /// Asset requirement: `assets/yolov8n_320_int8.tflite` must be bundled
  /// (export via `yolo export model=yolov8n.pt format=tflite imgsz=320
  /// int8=True`). When the asset is absent, this method is a no-op and the
  /// pipeline continues with the standard 416×416 model — degraded perf
  /// but no functional regression.
  ///
  /// The caller supplies the committed severity after thermal recovery checks.
  Future<void> adjustForThermal(ThermalSeverity severity) async {
    if (!_yoloLoaded || _yoloReloadBusy) return;
    final generation = _disposeGeneration;
    final desired = _heatRequestsSmall(severity)
        ? YoloInputTier.small
        : await _desiredTierForDevice();
    if (desired == _currentYoloTier) return;
    if (desired == YoloInputTier.small && !(await hasSmallYoloAsset())) {
      return;
    }
    if (generation != _disposeGeneration ||
        !_yoloLoaded ||
        _yoloReloadBusy ||
        yoloQuarantined ||
        yoloLoading) {
      return;
    }
    _yoloReloadBusy = true;
    try {
      await _changeYoloBackend((revision) async {
        try {
          await _loadYoloAtTier(
            tier: desired,
            gpu: _lastLoadGpu,
            threads: _lastLoadThreads,
            revision: revision,
          );
        } catch (_) {
          await _loadYoloAtTier(
            tier: _currentYoloTier,
            gpu: _lastLoadGpu,
            threads: _lastLoadThreads,
            revision: revision,
          );
        }
      });
    } catch (e) {
      debugPrint('ModelService: thermal-aware YOLO reload failed ($e)');
      onYoloUnavailable?.call();
    } finally {
      _yoloReloadBusy = false;
    }
  }

  static bool _heatRequestsSmall(ThermalSeverity severity) =>
      severity.index >= ThermalSeverity.hot.index;

  @visibleForTesting
  YoloInputTier? debugDesiredTierForThermal(
    ThermalSeverity severity, {
    required bool hasSmall,
    required bool isLowEnd,
  }) {
    final desired = _heatRequestsSmall(severity)
        ? YoloInputTier.small
        : (isLowEnd ? YoloInputTier.small : YoloInputTier.standard);
    if (desired == YoloInputTier.small && !hasSmall) return null;
    return desired;
  }

  Future<bool> loadMidas({int? numThreads}) {
    final closing = _disposal;
    if (closing != null) {
      final generation = _disposeGeneration;
      return closing.timeout(_modelLifecycleWait).then((_) async {
        if (generation != _disposeGeneration) return false;
        return loadMidas(numThreads: numThreads);
      });
    }
    return _depthLoading ??= _loadMidas(
      numThreads: numThreads,
    ).whenComplete(() => _depthLoading = null);
  }

  Future<bool> _loadMidas({int? numThreads}) async {
    final generation = ++_depthGeneration;
    final previous = _depthProvider;
    _depthProvider = null;
    _midasLoaded = false;
    previous?.dispose();
    if (previous is NcnnDepthProvider) await previous.shutdown();
    final threads = numThreads ?? Settings.instance.numThreads;
    final caps = await DeviceCapabilityProbe.probe();
    if (generation != _depthGeneration) return false;

    final provider = await DepthProviderFactory.createAndInit(
      caps,
      threads: threads,
      allowIndependentHardwareCamera: independentHardwareCameraAllowed(
        profile: BuildProfile.current,
        userRequested: Settings.instance.useHardwareDepthMode,
      ),
    );
    if (generation != _depthGeneration) {
      provider.dispose();
      if (provider is NcnnDepthProvider) await provider.shutdown();
      return false;
    }
    _depthProvider = provider;
    _midasLoaded = provider.isReady;
    return provider.isReady;
  }

  Future<void> dispose() {
    _disposeGeneration++;
    final closing = _disposal ??= _closeModels().whenComplete(
      () => _disposal = null,
    );
    return closing.timeout(_modelLifecycleWait, onTimeout: () {});
  }

  Future<void> _closeModels() async {
    _yoloBackendRevision++;
    _yoloLoaded = false;
    _depthGeneration++;
    final provider = _depthProvider;
    _depthProvider = null;
    _midasLoaded = false;
    provider?.dispose();
    final depthLoading = _depthLoading;
    await Future.wait<void>([
      _closeYoloAfterLoad(),
      if (provider is NcnnDepthProvider) provider.shutdown(),
      if (depthLoading != null)
        depthLoading.then<void>((_) {}, onError: (Object _) {}),
    ]);
  }

  Future<void> _closeYoloAfterLoad() async {
    try {
      await _yoloLifecycle;
    } catch (_) {
      // The lifecycle has settled. The interpreter may still need closing.
    }
    if (_yoloDecoder != null) {
      try {
        await _closeYoloModel();
      } catch (_) {}
    }
  }

  @visibleForTesting
  void debugInjectAvailableAssets(Set<String> assets) {
    _availableAssets = assets;
  }

  /// Safety audit 2026-06 test hook: inject (or clear with null) the depth
  /// provider so unit tests can exercise DepthPipelineController without a
  /// real NCNN/hardware stack. Does not dispose any existing provider.
  @visibleForTesting
  void debugInjectDepthProvider(DepthProvider? provider) {
    _depthProvider = provider;
  }
}
