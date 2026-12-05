import 'dart:convert';
import 'dart:io';

import 'package:bagdar/services/field_logger.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Documents extends PathProviderPlatform {
  final String path;
  _Documents(this.path);

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'quick reopen and overlapping calls retain one session per file',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bagdar_field_log_test_',
      );
      final originalProvider = PathProviderPlatform.instance;
      final logger = FieldLogger.instance;
      addTearDown(() async {
        await logger.stopSession();
        PathProviderPlatform.instance = originalProvider;
        final logDir = Directory('${root.path}/bagdar_field_logs');
        if (await logDir.exists()) {
          await for (final file in logDir.list()) {
            await file.delete();
          }
          await logDir.delete();
        }
        await root.delete();
      });

      PathProviderPlatform.instance = _Documents(root.path);
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
      await Future.wait([
        logger.startSession(deviceModel: 'first'),
        logger.startSession(deviceModel: 'ignored duplicate'),
      ]);
      final firstPath = logger.sessionPath!;
      logger.log('first_event');
      await Future.wait([
        logger.stopSession(),
        logger.startSession(deviceModel: 'second'),
      ]);
      final secondPath = logger.sessionPath!;
      logger.log('second_event');
      await logger.stopSession();

      expect(firstPath, isNot(secondPath));
      Future<List<Map<String, dynamic>>> events(String path) async =>
          (await File(path).readAsLines())
              .map((line) => jsonDecode(line) as Map<String, dynamic>)
              .toList();
      final first = await events(firstPath);
      final second = await events(secondPath);
      expect(first.map((entry) => entry['event']), [
        'session_start',
        'first_event',
        'session_end',
      ]);
      expect(second.map((entry) => entry['event']), [
        'session_start',
        'second_event',
        'session_end',
      ]);
      expect(first.first['data']['device'], 'first');
      expect(second.first['data']['device'], 'second');
      expect(
        first.first['data']['sessionId'],
        isNot(second.first['data']['sessionId']),
      );
    },
  );
}
