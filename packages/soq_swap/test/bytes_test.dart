// The compact size of tx/builder.go:613-630 (writeVarInt) at SDK
// 6f003755e, on each side of the change from one byte to three, which a
// claim's 2,421-byte signature item is past, and of the change from three
// bytes to five. The expected bytes are those writeVarInt writes at that
// commit for each value.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

void main() {
  test('TestCompactSizeAtEachBoundary', () {
    const want = {
      252: 'fc',
      253: 'fdfd00',
      65535: 'fdffff',
      65536: 'fe00000100',
    };
    for (final MapEntry(key: value, value: hex) in want.entries) {
      expect(bytesToHex(compactSize(value)), hex, reason: '$value');
    }
  });

  // bytesEqual is the comparison Go's bytes.Equal makes where the SDK
  // compares a script or a hash (htlc/template.go:251 at SDK 6f003755e):
  // two lists of different lengths are not equal, whichever is longer.
  test('TestBytesEqualComparesLengths', () {
    expect(bytesEqual([1], [1, 2]), isFalse);
    expect(bytesEqual([1, 2], [1]), isFalse);
    expect(bytesEqual([1, 2], [1, 2]), isTrue);
  });
}
