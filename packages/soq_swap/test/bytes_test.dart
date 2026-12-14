// The compact size of tx/builder.go:613-630 (writeVarInt) at SDK
// 6f003755e, on each side of the change from one byte to three, which a
// claim's 2,421-byte signature item is past, and of the change from three
// bytes to five. The expected bytes are those writeVarInt writes at that
// commit for each value.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';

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

  // Not in the Go tests: hexToBytes refuses an odd length and a character
  // that is not a hex digit, in either case, with a FormatException that
  // keeps no source and prints no run of the digits given, as Go's
  // encoding/hex errors print none. The offset names the pair that holds
  // the first character that is not a hex digit. The digits given are 64
  // and 128 long, fewer and more than the 78 characters a FormatException
  // prints of its source.
  test('TestHexToBytesRefusalKeepsNoSource', () {
    final secret = bytesToHex(sha256Of([1, 2, 3]));
    final long = '$secret${bytesToHex(sha256Of(secret.codeUnits))}';
    for (final given in [secret, long, secret.toUpperCase()]) {
      for (final (name, bad, offset) in [
        ('an odd length', '${given}0', null),
        ('a character before the digits', 'g$given', null),
        ('a first character that is not hex', given.replaceRange(0, 1, 'g'), 0),
        (
          'a second character that is not hex',
          given.replaceRange(1, 2, 'x'),
          0,
        ),
        ('a character in the middle', given.replaceRange(31, 32, ' '), 30),
        (
          'a last character that is not hex',
          given.replaceRange(given.length - 1, given.length, 'g'),
          given.length - 2,
        ),
      ]) {
        final why = '$name, ${given.length} digits';
        Object? e;
        try {
          hexToBytes(bad);
        } on FormatException catch (refusal) {
          e = refusal;
        }
        expect(
          e,
          isA<FormatException>().having((e) => e.offset, 'offset', offset),
          reason: why,
        );
        printsNoRunOf(why, e!, {'the digits given': bad});
      }
    }
  });
}
