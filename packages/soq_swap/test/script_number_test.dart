// The script number on its own: the node's CScriptNum serialization of a
// non-negative number, which the template writes as the lock height's push.
// The rows are those of TestLockHeightPushAtTheBoundaryHeights without the
// push length byte.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

void main() {
  test('zero is no byte at all', () {
    expect(scriptNumber(0), isEmpty);
  });

  test('a negative number is refused', () {
    expect(() => scriptNumber(-1), throwsArgumentError);
  });

  test('the number at every boundary height of the template', () {
    const cases = [
      (1, '01'),
      (16, '10'),
      (17, '11'),
      (127, '7f'),
      (128, '8000'),
      (255, 'ff00'),
      (256, '0001'),
      (32767, 'ff7f'),
      (32768, '008000'),
      (65535, 'ffff00'),
      (65536, '000001'),
      (8388607, 'ffff7f'),
      (8388608, '00008000'),
      (499999999, 'ff64cd1d'),
    ];
    for (final (value, hex) in cases) {
      expect(bytesToHex(scriptNumber(value)), hex, reason: 'number $value');
    }
  });
}
