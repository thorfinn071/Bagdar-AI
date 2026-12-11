/// Replays depth-frame inputs through the Dart port of the frozen low-obstacle
/// branch and prints the same CSV as the Java driver.
///
/// The inputs are the big-endian `.bin` files that
/// `tool/research_capture/benchmark_stray_low_obstacles.py` (`write_inputs`)
/// writes from Stray Scanner recordings. The output matches
/// `StrayLowObstacleBenchmark.java` run in the frozen mode
/// `heading_fitted_low_warnings_independent_fits_continue_low`, column for
/// column. `compare_java_dart.py` runs both and compares them.
///
/// ```powershell
/// dart run tool/lidar_port/replay_bin.dart --output out.csv 0.bin 1.bin
/// ```
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:bagdar/safety/perception/depth_sensor/float32.dart';
import 'package:bagdar/safety/perception/depth_sensor/low_obstacle_pipeline.dart';

const String header =
    'scene,frame,elapsed_ns,camera_state,camera_reason,camera_range_m,camera_cells,'
    'camera_low_confirmed,motion_state,motion_reason,motion_range_m,motion_cells,'
    'motion_low_confirmed,motion_relative_to_camera_deg'
    ',fitted_warning_state,fitted_low_range_m,fitted_low_x,fitted_low_z,fitted_low_floor_m'
    ',corroborated_warning_state,corroborated_low_range_m,corroborated_low_x,corroborated_low_z,'
    'corroborated_low_floor_m,short_heading'
    ',continued_warning_state,continued_low_range_m,continued_low_x,'
    'continued_low_z,continued_low_floor_m,low_continuation_used,low_continuation_camera';

Future<void> main(List<String> args) async {
  String? outputPath;
  final inputs = <String>[];
  for (var index = 0; index < args.length; index++) {
    if (args[index] == '--output' && index + 1 < args.length) {
      outputPath = args[++index];
    } else {
      inputs.add(args[index]);
    }
  }
  if (inputs.isEmpty) {
    stderr.writeln('usage: replay_bin.dart [--output file.csv] input.bin...');
    exitCode = 64;
    return;
  }
  final sink = outputPath == null ? stdout : File(outputPath).openWrite();
  sink.writeln(header);
  for (final path in inputs) {
    replayFile(path, sink);
  }
  if (outputPath != null) await sink.close();
}

/// Replays one `.bin` file and writes one CSV row per frame.
void replayFile(String path, StringSink out) {
  final bytes = File(path).readAsBytesSync();
  final data = ByteData.sublistView(bytes);
  final name = path.replaceAll('\\', '/').split('/').last;
  final scene = name.endsWith('.bin')
      ? name.substring(0, name.length - 4)
      : name;
  var offset = 0;
  int readInt() {
    final value = data.getInt32(offset);
    offset += 4;
    return value;
  }

  double readFloat() {
    final value = data.getFloat32(offset);
    offset += 4;
    return value;
  }

  final width = readInt();
  final height = readInt();
  final rgbWidth = readInt();
  final rgbHeight = readInt();
  final count = readInt();
  final imageCoordinates = coordinates(width, height, rgbWidth, rgbHeight);
  final pipeline = LowObstacleWarningPipeline();
  var previousNs = 0;
  for (var frameIndex = 0; frameIndex < count; frameIndex++) {
    final sourceNs = data.getInt64(offset);
    offset += 8;
    if (sourceNs <= previousNs) {
      throw FormatException('Nonmonotonic source time in $path');
    }
    previousNs = sourceNs;
    final focal = Float32List.fromList([readFloat(), readFloat()]);
    final center = Float32List.fromList([readFloat(), readFloat()]);
    final pose = Float32List(16);
    for (var index = 0; index < 16; index++) {
      pose[index] = readFloat();
    }
    final depth = Uint16List(width * height);
    for (var index = 0; index < depth.length; index++) {
      depth[index] = data.getUint16(offset);
      offset += 2;
    }
    final confidence = Uint8List.fromList(
      bytes.sublist(offset, offset + width * height),
    );
    offset += width * height;
    final result = pipeline.observe(
      DepthSensorFrame(
        sourceNs: sourceNs,
        width: width,
        height: height,
        depthMm: depth,
        confidence: confidence,
        imageCoordinates: imageCoordinates,
        focalLength: focal,
        principalPoint: center,
        cameraToWorld: pose,
      ),
    );
    out.writeln(row(scene, frameIndex, sourceNs, result));
  }
  if (offset != bytes.length) {
    throw FormatException('Unexpected data after last frame in $path');
  }
}

/// RGB pixel position of each depth pixel centre, as the Java driver computes it.
Float32List coordinates(int width, int height, int rgbWidth, int rgbHeight) {
  final result = Float32List(2 * width * height);
  for (var index = 0; index < width * height; index++) {
    result[2 * index] = f32(
      f32(f32(f32(2 * (index % width) + 0.5) * rgbWidth) / (2 * width)) - 0.5,
    );
    result[2 * index + 1] = f32(
      f32(f32(f32(2 * (index ~/ width) + 0.5) * rgbHeight) / (2 * height)) -
          0.5,
    );
  }
  return result;
}

String row(
  String scene,
  int frame,
  int sourceNs,
  LowObstacleFrameResult result,
) {
  final camera = result.camera;
  final motion = result.motion;
  return (StringBuffer()
        ..writeAll([
          scene,
          frame,
          sourceNs - 1,
          camera.state.wireName,
          camera.reason,
          _value(camera.nearRangeM),
          camera.supportedCells,
          result.cameraLowConfirmed,
          motion.state.wireName,
          motion.reason,
          _value(motion.nearRangeM),
          motion.supportedCells,
          result.motionLowConfirmed,
          _value(result.motionRelativeToCameraDeg),
        ], ',')
        ..write(_decision(result.fitted))
        ..write(_decision(result.corroborated))
        ..write(',${result.shortHeadingUsed}')
        ..write(_decision(result.continued))
        ..write(
          ',${result.lowContinuationUsed},${result.lowContinuationCamera}',
        ))
      .toString();
}

String _value(double? value) => value == null ? 'null' : value.toString();

String _decision(WarningDecision decision) {
  final evidence = decision.lowEvidence;
  if (evidence == null) {
    return ',${decision.state.wireName},null,null,null,null';
  }
  return ',${decision.state.wireName},${evidence.nearRangeM},${evidence.worldX},'
      '${evidence.worldZ},${_value(decision.lowFloorM)}';
}
