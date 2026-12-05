// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:typed_data';

import 'package:bagdar/camera/camera_controller_lease.dart';
import 'package:bagdar/features/onboarding_v2/native_onboarding_gateway.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_gateway.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_state.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';

class _GrantedCameraPermission extends PermissionHandlerPlatform {
  @override
  Future<PermissionStatus> checkPermissionStatus(Permission permission) async =>
      PermissionStatus.granted;
}

class _ProbeCamera extends CameraPlatform {
  final Completer<void>? initializeReply;
  final bool validFrames;
  int created = 0;
  int disposed = 0;
  int frames = 0;

  _ProbeCamera({this.initializeReply, this.validFrames = false});

  @override
  Future<List<CameraDescription>> availableCameras() async => const [
    CameraDescription(
      name: 'fake-rear',
      lensDirection: CameraLensDirection.back,
      sensorOrientation: 90,
    ),
  ];

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings mediaSettings,
  ) async => ++created;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          80,
          80,
          ExposureMode.auto,
          true,
          FocusMode.auto,
          true,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => Stream.multi((_) {});

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    await initializeReply?.future;
  }

  @override
  bool supportsImageStreaming() => true;

  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int cameraId, {
    CameraImageStreamOptions? options,
  }) => Stream.periodic(const Duration(milliseconds: 80), (index) {
    frames++;
    const size = 80;
    final y = validFrames
        ? Uint8List.fromList(List.generate(size * size, (i) => 100 + i % 65))
        : Uint8List(0);
    if (validFrames) y[35 * size + 35] = 100 + index % 100;
    return CameraImageData(
      format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
      planes: [
        CameraImagePlane(bytes: y, bytesPerRow: size, bytesPerPixel: 1),
        if (validFrames)
          for (var i = 0; i < 2; i++)
            CameraImagePlane(
              bytes: Uint8List(size * size ~/ 4),
              bytesPerRow: size ~/ 2,
              bytesPerPixel: 1,
            ),
      ],
      width: size,
      height: size,
    );
  });

  @override
  Future<void> dispose(int cameraId) async {
    disposed++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final camera = CameraPlatform.instance;
    final permissions = PermissionHandlerPlatform.instance;
    PermissionHandlerPlatform.instance = _GrantedCameraPermission();
    addTearDown(() {
      CameraPlatform.instance = camera;
      PermissionHandlerPlatform.instance = permissions;
    });
  });

  testWidgets(
    'timed out startup returns while late native cleanup stays exclusive',
    (tester) async {
      final reply = Completer<void>();
      final camera = _ProbeCamera(initializeReply: reply);
      CameraPlatform.instance = camera;
      DeviceProbe? first;
      unawaited(
        NativeOnboardingGateway().checkCamera().then((value) => first = value),
      );
      await tester.pump();
      expect(camera.created, 1);
      await tester.pump(CameraControllerLease.initializeTimeout);
      await tester.pump(CameraControllerLease.releaseTimeout);

      expect(first?.camera.status, ProbeStatus.unavailable);
      expect(CameraControllerLease.inUse, isTrue);
      final second = await NativeOnboardingGateway().checkCamera();
      expect(second.camera.status, ProbeStatus.unavailable);
      expect(camera.created, 1);
      expect(camera.disposed, 0);

      reply.complete();
      await tester.pump();
      expect(camera.disposed, 1);
      expect(CameraControllerLease.inUse, isFalse);
    },
  );

  test('malformed callbacks do not count as camera evidence', () async {
    final camera = _ProbeCamera();
    CameraPlatform.instance = camera;
    final probe = await NativeOnboardingGateway().checkCamera();

    expect(camera.frames, greaterThanOrEqualTo(10));
    expect(probe.camera.status, ProbeStatus.unavailable);
    expect(camera.disposed, 1);
  });

  test('a fresh usable stream still passes the camera probe', () async {
    final camera = _ProbeCamera(validFrames: true);
    CameraPlatform.instance = camera;
    final probe = await NativeOnboardingGateway().checkCamera();

    expect(probe.camera.status, ProbeStatus.available);
    expect(camera.disposed, 1);
  });
}
