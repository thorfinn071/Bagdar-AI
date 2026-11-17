import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'simulation_bundle.dart';

class StreamedSimulationFrame {
  final int index;
  final Uint8List pixels;
  final Uint8List? preview;
  final int modelReadUs, previewReadUs, _readyAtUs;
  int _bufferResidenceUs = 0;
  StreamedSimulationFrame(
    this.index,
    this.pixels,
    this.preview, {
    required this.modelReadUs,
    required this.previewReadUs,
    required int readyAtUs,
  }) : _readyAtUs = readyAtUs;
  int get bytes => pixels.length + (preview?.length ?? 0);
  int get bufferResidenceUs => _bufferResidenceUs;
}

class _ReadTiming {
  int attempts = 0, completed = 0, totalUs = 0, maximumUs = 0;

  void observe(int elapsedUs, bool succeeded) {
    attempts++;
    if (succeeded) completed++;
    totalUs += elapsedUs;
    if (elapsedUs > maximumUs) maximumUs = elapsedUs;
  }

  Map<String, int> get diagnostics => {
    'attempts': attempts,
    'completed': completed,
    'totalUs': totalUs,
    'maximumUs': maximumUs,
  };
}

/// Ordered bounded read-ahead; never changes capture timestamps or pixels.
class SimulationFrameStream {
  static const lookahead = 3;
  static const maximumBytes = 8 * 1024 * 1024;
  final SimulationSequence sequence;
  final Future<Uint8List> Function(Map asset, int maximumBytes) _read;
  final Queue<StreamedSimulationFrame> _frames = Queue();
  final Stopwatch _clock = Stopwatch()..start();
  final _modelReadTiming = _ReadTiming(), _previewReadTiming = _ReadTiming();
  int _next = 0, _bytes = 0, _loadingBytes = 0;
  int _peakBytes = 0, _peakFrames = 0, _reads = 0, _pendingReads = 0;
  int _previewReads = 0;
  bool _disposed = false;
  Object? failure;
  Future<void>? _filling;

  SimulationFrameStream({
    required this.sequence,
    required Future<Uint8List> Function(Map asset, int maximumBytes) read,
  }) : _read = read;

  Map<String, Object?> get diagnostics => {
    'mode': 'verified_stream_v1',
    'maximumBufferedBytes': maximumBytes,
    'lookaheadFrames': lookahead,
    'bufferedBytes': _bytes + _loadingBytes,
    'bufferedFrames': _frames.length,
    'peakBufferedBytes': _peakBytes,
    'peakBufferedFrames': _peakFrames,
    'pendingAssetReads': _pendingReads,
    'completedAssetReads': _reads,
    'previewEveryFrames': sequence.previewEveryFrames,
    'completedPreviewReads': _previewReads,
    'verifiedReadTiming': {
      'model': _modelReadTiming.diagnostics,
      'preview': _previewReadTiming.diagnostics,
      'scope': 'Wall time including IO, verification and event-loop scheduling',
    },
    'disposed': _disposed,
    'assetFailure': failure?.toString(),
  };

  Future<void> prepare() async {
    await _fill();
    if (failure != null) throw StateError('Verified stream failed: $failure');
  }

  void _checkBudget() {
    final bytes = _bytes + _loadingBytes;
    if (bytes > maximumBytes) {
      throw const FormatException('Stream byte budget exceeded');
    }
    if (bytes > _peakBytes) _peakBytes = bytes;
    if (_frames.length > _peakFrames) _peakFrames = _frames.length;
  }

  Future<void> _fill() {
    if (_disposed || failure != null) return Future.value();
    return _filling ??= _pump()
        .catchError((Object error) {
          failure = error;
        })
        .whenComplete(() {
          _loadingBytes = 0;
          _filling = null;
        });
  }

  Future<Uint8List> _asset(Map asset, int limit, _ReadTiming timing) async {
    final clock = Stopwatch()..start();
    var succeeded = false;
    _pendingReads++;
    try {
      final room = maximumBytes - _bytes - _loadingBytes;
      if (room <= 0) {
        throw const FormatException('No remaining stream byte budget');
      }
      final readLimit = limit < room ? limit : room;
      final bytes = await _read(asset, readLimit);
      _reads++;
      if (bytes.length > readLimit) {
        throw const FormatException('Stream asset too large');
      }
      final immutable = bytes.asUnmodifiableView();
      succeeded = true;
      return immutable;
    } finally {
      timing.observe(clock.elapsedMicroseconds, succeeded);
      _pendingReads--;
    }
  }

  Future<void> _pump() async {
    final pixelBytes = sequence.width * sequence.height * 3 ~/ 2;
    while (!_disposed &&
        _frames.length < lookahead &&
        _next < sequence.frames.length) {
      final index = _next, frame = sequence.frames[index];
      final readClock = Stopwatch()..start();
      final pixels = await _asset(
        frame['yuv'] as Map,
        pixelBytes,
        _modelReadTiming,
      );
      final modelReadUs = readClock.elapsedMicroseconds;
      if (_disposed) return;
      if (pixels.length != pixelBytes) {
        throw const FormatException('Wrong streamed I420 byte count');
      }
      _loadingBytes = pixels.length;
      _checkBudget();
      Uint8List? preview;
      var previewReadUs = 0;
      if (index % sequence.previewEveryFrames == 0) {
        readClock.reset();
        preview = await _asset(
          frame['preview'] as Map,
          sequence.width * sequence.height * 4 + 65536,
          _previewReadTiming,
        );
        previewReadUs = readClock.elapsedMicroseconds;
        _previewReads++;
      }
      if (_disposed) return;
      _loadingBytes += preview?.length ?? 0;
      _checkBudget();
      final loaded = StreamedSimulationFrame(
        index,
        pixels,
        preview,
        modelReadUs: modelReadUs,
        previewReadUs: previewReadUs,
        readyAtUs: _clock.elapsedMicroseconds,
      );
      _frames.add(loaded);
      _bytes += loaded.bytes;
      _loadingBytes = 0;
      _next++;
      _checkBudget();
    }
  }

  StreamedSimulationFrame? take(int index) {
    if (_disposed || failure != null) return null;
    if (_frames.isEmpty) {
      unawaited(_fill());
      return null;
    }
    if (_frames.first.index != index) {
      throw StateError('Out-of-order stream consumption');
    }
    final frame = _frames.removeFirst();
    frame._bufferResidenceUs = _clock.elapsedMicroseconds - frame._readyAtUs;
    _bytes -= frame.bytes;
    unawaited(_fill());
    return frame;
  }

  void dispose() {
    _disposed = true;
    _frames.clear();
    _bytes = 0;
  }

  Future<void> get idle async {
    await _filling;
  }
}
