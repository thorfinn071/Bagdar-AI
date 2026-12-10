import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../tracker/track.dart';

class Mapping {
  final double scaleX, scaleY;
  const Mapping(this.scaleX, this.scaleY);

  Rect toRect(double x1, double y1, double x2, double y2) =>
      Rect.fromLTRB(x1 * scaleX, y1 * scaleY, x2 * scaleX, y2 * scaleY);
}

/// [canvasSize] is the laid-out preview itself, excluding any letterboxing.
Mapping mapImageToCanvas({
  required Size canvasSize,
  required double imgW,
  required double imgH,
}) => Mapping(canvasSize.width / imgW, canvasSize.height / imgH);

class TrackPainter extends CustomPainter {
  final List<Track> tracks;
  final int imgW, imgH;

  const TrackPainter({
    required this.tracks,
    required this.imgW,
    required this.imgH,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (tracks.isEmpty || imgW == 0 || imgH == 0) return;

    final mapping = mapImageToCanvas(
      canvasSize: size,
      imgW: imgW.toDouble(),
      imgH: imgH.toDouble(),
    );

    final boxPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2;

    final textPainter = TextPainter(
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    );

    for (final t in tracks) {
      boxPaint.color = t.dist == 'very close'
          ? Colors.red
          : t.dist == 'close'
          ? Colors.orangeAccent
          : Colors.greenAccent;

      final rect = mapping.toRect(t.x1, t.y1, t.x2, t.y2);
      canvas.drawRect(rect, boxPaint);

      if (t.approaching) {
        final glowPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.0
          ..color = Colors.yellow.withValues(alpha: 0.6);
        canvas.drawRect(rect.inflate(3), glowPaint);
      }

      // The box colour shows how near it is; a single camera cannot state
      // metres, so none are drawn.
      textPainter.text = TextSpan(
        text: t.label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 13,
          backgroundColor: Colors.black54,
        ),
      );
      textPainter.layout(maxWidth: math.max(30, rect.width));
      textPainter.paint(canvas, Offset(rect.left, math.max(0, rect.top - 18)));
    }
  }

  @override
  bool shouldRepaint(covariant TrackPainter old) =>
      old.tracks != tracks || old.imgW != imgW || old.imgH != imgH;
}
