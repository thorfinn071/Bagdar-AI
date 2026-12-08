import 'dart:async';

import 'package:bagdar/models/spoken_numbers.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/battery_monitor.dart';
import 'package:bagdar/services/memory_monitor.dart';
import 'package:bagdar/services/thermal_monitor.dart';
import 'package:bagdar/utils/performance_throttler.dart';
import 'package:bagdar/viewmodels/camera_view_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const batteryChannel = MethodChannel('dev.fluttercommunity.plus/battery');
  const chargingChannel = MethodChannel('dev.fluttercommunity.plus/charging');

  setUp(() {
    messenger.setMockMethodCallHandler(chargingChannel, (_) async => null);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(chargingChannel, null);
    messenger.setMockMethodCallHandler(batteryChannel, null);
  });

  testWidgets('a low-charge start applies the depth limit and one notice', (
    tester,
  ) async {
    var percentage = 10;
    var state = 'discharging';
    messenger.setMockMethodCallHandler(batteryChannel, (call) async {
      return call.method == 'getBatteryLevel' ? percentage : state;
    });
    final vm = CameraViewModel();
    try {
      final starting = vm.startDeviceMonitoring();
      await tester.pump();
      await starting;
      final depth = vm.throttler.depthCadence(
        vm.battery.midasIntervalMs,
        now: DateTime.now(),
        stationaryInspection: true,
      );
      expect(vm.battery.level, ThrottleLevel.aggressive);
      expect(depth.interval, isNull);
      expect(depth.reason, 'depth_paused_power');
      expect(vm.battery.takeNotice(), BatteryNotice.depthPaused);
      expect(vm.battery.batteryLevel, 10);
      expect(vm.battery.takeNotice(), isNull);

      percentage = 4;
      await tester.pump(const Duration(minutes: 1));
      expect(vm.battery.takeNotice(), BatteryNotice.critical);

      state = 'charging';
      percentage = 40;
      await tester.pump(const Duration(minutes: 1));
      expect(vm.battery.takeNotice(), isNull);
      expect(
        vm.throttler
            .depthCadence(
              vm.battery.midasIntervalMs,
              now: DateTime.now(),
              stationaryInspection: true,
            )
            .interval,
        const Duration(milliseconds: 500),
      );

      state = 'discharging';
      await tester.pump(const Duration(minutes: 1));
      expect(vm.battery.takeNotice(), BatteryNotice.halfway);
      expect(vm.battery.batteryLevel, 40);
    } finally {
      vm.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  });

  testWidgets('stop invalidates a pending battery boot and its subscription', (
    tester,
  ) async {
    final firstLevel = Completer<int>();
    var reads = 0;
    var subscriptions = 0;
    messenger.setMockMethodCallHandler(batteryChannel, (call) async {
      if (call.method == 'getBatteryState') return 'discharging';
      reads++;
      return firstLevel.future;
    });
    messenger.setMockMethodCallHandler(chargingChannel, (call) async {
      if (call.method == 'listen') subscriptions++;
      return null;
    });
    final monitor = BatteryMonitor();
    try {
      final starting = monitor.init();
      await tester.pump();
      monitor.stop();
      firstLevel.complete(7);
      await starting;
      await tester.pump(const Duration(minutes: 2));
      expect(reads, 1);
      expect(subscriptions, 0);
      expect(monitor.hasReading, isFalse);

      await monitor.init();
      expect(reads, 2);
      expect(subscriptions, 1);
      expect(monitor.batteryLevel, 7);
    } finally {
      monitor.dispose();
    }
  });

  testWidgets('identical valid thermal samples let cooling complete', (
    tester,
  ) async {
    var status = 4;
    var now = DateTime.utc(2026, 12, 7);
    final throttler = PerformanceThrottler(clock: () => now);
    final thermal = ThermalMonitor(read: () async => {'thermalStatus': status})
      ..onSample = throttler.setThermal;

    Future<void> nextPoll() async {
      const interval = Duration(seconds: 20);
      now = now.add(interval);
      await tester.pump(interval);
    }

    try {
      await thermal.init();
      expect(throttler.effectiveSeverity, ThermalSeverity.critical);
      status = 0;
      await nextPoll();
      await nextPoll();
      expect(throttler.effectiveSeverity, ThermalSeverity.critical);
      await nextPoll();
      expect(throttler.effectiveSeverity, ThermalSeverity.normal);
    } finally {
      thermal.dispose();
    }
  });

  testWidgets('pausing camera resource polls retires outstanding readings', (
    tester,
  ) async {
    final firstInfo = Completer<Map<String, Object>>();
    var reads = 0;
    Future<Map<String, Object>> read() {
      reads++;
      return firstInfo.future;
    }

    final thermal = ThermalMonitor(read: read);
    final memory = MemoryMonitor(read: read);
    try {
      final starting = Future.wait([thermal.init(), memory.init()]);
      await tester.pump();
      thermal.stop();
      memory.stop();
      firstInfo.complete({'thermalStatus': 4, 'availMB': 99});
      await starting;
      await tester.pump(const Duration(minutes: 1));
      expect(reads, 2);
      expect(thermal.current.isAvailable, isFalse);
      expect(memory.current.isAvailable, isFalse);

      await Future.wait([thermal.init(), memory.init()]);
      expect(reads, 4);
      expect(thermal.severity, ThermalSeverity.critical);
      expect(memory.current.availMB, 99);
    } finally {
      thermal.dispose();
      memory.dispose();
    }
  });

  test('missing thermal data interrupts cooling confirmation', () {
    final throttler = PerformanceThrottler();
    final start = DateTime.utc(2026, 12, 7);
    final cool = ThermalReadings.fromMap({'thermalStatus': 0});
    throttler.setThermal(
      ThermalReadings.fromMap({'thermalStatus': 4}),
      now: start,
    );
    throttler.setThermal(cool, now: start.add(const Duration(seconds: 20)));
    throttler.setThermal(
      const ThermalReadings.unavailable(),
      now: start.add(const Duration(seconds: 40)),
    );
    throttler.setThermal(cool, now: start.add(const Duration(seconds: 60)));
    expect(throttler.effectiveSeverity, ThermalSeverity.critical);
    throttler.setThermal(cool, now: start.add(const Duration(seconds: 100)));
    expect(throttler.effectiveSeverity, ThermalSeverity.normal);
  });

  test('battery warnings substitute the actual level in each language', () {
    for (final language in AppLanguage.values) {
      final message = countPhrase(
        'battery_low_depth_degraded',
        12,
        SpokenUnit.percent,
        language: language,
      );
      expect(
        message,
        contains(spokenCount(12, SpokenUnit.percent, language: language)),
      );
      expect(message, isNot(contains('{count}')));
    }
  });
}
