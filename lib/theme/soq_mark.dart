// The Soqucoin mark, the Forged Q-Spur, drawn from its own figures.
//
// The geometry is soqucoin-sites soqu-web/images/brand/soq-mark-primary.svg
// (28 November 2026), in that file's 1000-unit space: a ring and the Q's spur
// in Lattice Copper, a wide S cut out of them, and a Crisp White S drawn in the
// cut, clipped to the ring's outer edge. Painting it keeps the mark sharp at
// any size; a bitmap blurs at the 18 px of an asset row.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'instrument.dart';

/// The Forged Q-Spur. With no [color] it is the primary mark: a copper Q and
/// a white S. With a [color] it is the one-ink mark the brand sets for a
/// single-colour surface.
class SoqMark extends StatelessWidget {
  final double size;
  final Color? color;
  const SoqMark({super.key, this.size = 18, this.color});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(painter: SoqMarkPainter(color: color)),
      );
}

class SoqMarkPainter extends CustomPainter {
  final Color? color;
  const SoqMarkPainter({this.color});

  // The SVG's figures.
  static const _ringR = 326.0, _ringW = 96.0, _clipR = 374.0;
  static const _cutW = 142.0, _sW = 86.0, _tilt = -32 * math.pi / 180;
  static const _spur = [
    Offset(560, 782), Offset(825, 782), Offset(905, 874), Offset(500, 874),
  ];
  static const _centre = Offset(500, 500);

  /// The S's centre line, tilted -32 degrees about the centre.
  static final Path _s = () {
    final p = Path()
      ..moveTo(920, 336)
      ..lineTo(400, 336)
      ..arcToPoint(const Offset(400, 500),
          radius: const Radius.circular(82), clockwise: false)
      ..lineTo(600, 500)
      ..arcToPoint(const Offset(600, 664),
          radius: const Radius.circular(82), clockwise: true)
      ..lineTo(80, 664);
    final c = math.cos(_tilt), s = math.sin(_tilt);
    // rotate(-32 500 500), column-major
    final m = Float64List.fromList([
      c, s, 0, 0,
      -s, c, 0, 0,
      0, 0, 1, 0,
      500 - 500 * c + 500 * s, 500 - 500 * s - 500 * c, 0, 1,
    ]);
    return p.transform(m);
  }();

  @override
  void paint(Canvas canvas, Size size) {
    final k = size.shortestSide / 1000;
    canvas.save();
    canvas.translate(
        (size.width - 1000 * k) / 2, (size.height - 1000 * k) / 2);
    canvas.scale(k);
    // The group: translate(500,500) scale(1.1) translate(-516,-500).
    canvas.translate(500, 500);
    canvas.scale(1.1);
    canvas.translate(-516, -500);

    final ink = color;
    final q = Paint()..isAntiAlias = true;
    if (ink == null) {
      q.shader = ui.Gradient.linear(
        const Offset(150, 100),
        const Offset(850, 900),
        const [Instrument.markCopperHi, Instrument.soq, Instrument.markCopperLo],
        const [0, 0.55, 1],
      );
    } else {
      q.color = ink;
    }

    // The Q: ring and spur, with the S's channel cut through them.
    canvas.saveLayer(const Rect.fromLTWH(0, 0, 1000, 1000), Paint());
    canvas.drawCircle(
        _centre,
        _ringR,
        Paint()
          ..shader = q.shader
          ..color = q.color
          ..style = PaintingStyle.stroke
          ..strokeWidth = _ringW);
    canvas.drawPath(Path()..addPolygon(_spur, true), q);
    canvas.drawPath(
        _s,
        Paint()
          ..blendMode = BlendMode.clear
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.butt
          ..strokeWidth = _cutW);
    canvas.restore();

    // The S, inside the ring's outer edge.
    canvas.save();
    canvas.clipPath(
        Path()..addOval(Rect.fromCircle(center: _centre, radius: _clipR)));
    canvas.drawPath(
        _s,
        Paint()
          ..color = ink ?? Instrument.markWhite
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.butt
          ..strokeWidth = _sW);
    canvas.restore();

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant SoqMarkPainter old) => old.color != color;
}
