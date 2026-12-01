// The SOQ mark on an asset row is the brand's Forged Q-Spur, painted from the
// figures of soq-mark-primary.svg. The points below were read off the brand's
// own 1024 px export of that file (soqucoin-sites
// soqu-web/images/brand/soq-mark-primary.png), each inside a patch of one
// colour, so the painter must land the same ink in the same place.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:soqushield/theme/soq_mark.dart';

const _side = 400;

Future<ByteData> _paint(Color? color) async {
  final recorder = ui.PictureRecorder();
  SoqMarkPainter(color: color).paint(
      Canvas(recorder), const Size(_side + 0.0, _side + 0.0));
  final image = await recorder.endRecording().toImage(_side, _side);
  return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
}

/// The pixel at a fraction of the side, as r, g, b, a.
List<int> _at(ByteData px, double fx, double fy) {
  final i = ((fy * _side).floor() * _side + (fx * _side).floor()) * 4;
  return [for (var k = 0; k < 4; k++) px.getUint8(i + k)];
}

void _near(List<int> got, List<int> want, String where) {
  for (var k = 0; k < 4; k++) {
    expect((got[k] - want[k]).abs(), lessThanOrEqualTo(12),
        reason: '$where: got $got, the brand export has $want');
  }
}

void main() {
  testWidgets('the primary mark: a copper Q, a white S, an open channel',
      (tester) async {
    final px = (await tester.runAsync(() => _paint(null)))!;
    // The S, Crisp White.
    _near(_at(px, 0.50, 0.50), [245, 246, 248, 255], 'the middle of the S');
    _near(_at(px, 0.62, 0.17), [245, 246, 248, 255], 'the S, upper right');
    // The Q, Lattice Copper along its gradient.
    _near(_at(px, 0.44, 0.11), [226, 146, 94, 255], 'the top of the ring');
    _near(_at(px, 0.12, 0.50), [223, 142, 90, 255], 'the left of the ring');
    _near(_at(px, 0.80, 0.86), [178, 93, 48, 255], 'the spur');
    // Nothing inside the ring, outside the mark, or in the cut that
    // separates the S from the ring.
    _near(_at(px, 0.41, 0.23), [0, 0, 0, 0], 'inside the ring');
    _near(_at(px, 0.20, 0.50), [0, 0, 0, 0], 'inside the ring, left');
    _near(_at(px, 0.95, 0.95), [0, 0, 0, 0], 'past the spur');
    _near(_at(px, 0.596, 0.1455), [0, 0, 0, 0], 'the channel, top');
    _near(_at(px, 0.270, 0.776), [0, 0, 0, 0], 'the channel, bottom');
  });

  testWidgets('the one-ink mark carries only its ink', (tester) async {
    const ink = Color(0xFF0D0F12);
    final px = (await tester.runAsync(() => _paint(ink)))!;
    for (final p in const [(0.50, 0.50), (0.44, 0.11), (0.80, 0.86)]) {
      _near(_at(px, p.$1, p.$2), [13, 15, 18, 255], '$p');
    }
    _near(_at(px, 0.596, 0.1455), [0, 0, 0, 0], 'the channel');
  });

  testWidgets('SoqMark takes the size it is given', (tester) async {
    await tester.pumpWidget(const Center(child: SoqMark(size: 18)));
    expect(tester.getSize(find.byType(SoqMark)), const Size(18, 18));
  });
}
