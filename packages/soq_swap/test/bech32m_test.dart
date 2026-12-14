// The payment address codec, address/bech32m_test.go at SDK 6f003755e: one
// test per Go test, under the Go test's name, for the four the port's
// functions cover (TestScriptHash and TestAddressToScriptHash have no
// counterpart). The last test is the port's own.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/vectors.dart';

// Known Soqucoin stagenet addresses (from wallet output).
const List<String> knownAddresses = [
  'ssq1pquy8q7skkgzd3lhqrdspxtz3ywfxgarwfv5ka2ek6lgaalcgedqq233q3x',
  'ssq1pc9p9w8gngpq9jfkev82t0t9ll0my06ldh3hkw950tp9sxtxw0w9s02jxqw',
  'ssq1p52zvzahc8dy4h8l0lu7hlzrjuzw2crq99j3pxc4uywevle67agls4c3ms8',
];

void main() {
  test('TestDecodeValid', () {
    for (final addr in knownAddresses) {
      final decoded = decodeBech32m('ssq', addr);
      expect(decoded.version, 1, reason: addr);
      expect(decoded.program.length, 32, reason: addr);
    }
  });

  test('TestRoundTrip', () {
    final addr = knownAddresses[0];
    final decoded = decodeBech32m('ssq', addr);
    expect(encodeBech32m('ssq', decoded.version, decoded.program), addr);
  });

  test('TestWitnessProgram', () {
    final program = Uint8List.fromList(List.generate(32, (i) => i));
    final script = witnessProgramScript(1, program);
    expect(script.length, 34);
    expect(script[0], 0x51);
    expect(script[1], 32);
  });

  test('TestInvalidAddresses', () {
    const cases = [
      (
        'wrong_hrp',
        'bc1pquy8q7skkgzd3lhqrdspxtz3ywfxgarwfv5ka2ek6lgaalcgedqq233q3x',
      ),
      (
        'bad_checksum',
        'ssq1pquy8q7skkgzd3lhqrdspxtz3ywfxgarwfv5ka2ek6lgaalcgedqq233q3z',
      ),
      ('too_short', 'ssq1p'),
      ('empty', ''),
    ];
    for (final (name, addr) in cases) {
      expect(
        () => decodeBech32m('ssq', addr),
        throwsA(isA<SwapException>()),
        reason: name,
      );
    }
  });

  // Both decoders check every character against 33 to 126 before they
  // lowercase the string. Outside ASCII a letter can lowercase to an ASCII
  // one: the Kelvin sign, U+212A, lowercases to k, which is in the bech32
  // alphabet. Written over every K of a valid address in upper case, it
  // leaves a string that is not an address and is refused as such, by the
  // payment decoder, by scriptFor and by the version 6 decoder.
  test(
    'a character outside ASCII is refused before the string is lowercased',
    () async {
      final set = await loadWitnessAddressVectors();
      var tried = 0;
      for (final v in set.valid) {
        final upper = v.address.toUpperCase();
        if (!upper.contains('K')) continue;
        tried++;
        final written = upper.replaceAll('K', 'K');
        expect(
          written.toLowerCase(),
          v.address,
          reason: 'the Kelvin sign lowercases to k',
        );
        expect(
          () => decodeBech32m(v.prefix, written),
          throwsKind(SwapErrorKind.invalidChar),
          reason: 'decodeBech32m on "${v.address}" with the Kelvin sign',
        );
        expect(
          () => scriptFor(written),
          throwsKind(SwapErrorKind.invalidChar),
          reason: 'scriptFor on "${v.address}" with the Kelvin sign',
        );
        expect(
          () => decodeWitnessV6(v.prefix, written),
          throwsKind(SwapErrorKind.invalidChar),
          reason: 'decodeWitnessV6 on "${v.address}" with the Kelvin sign',
        );
      }
      expect(tried, greaterThan(0), reason: 'no valid vector holds a k');
    },
  );
}
