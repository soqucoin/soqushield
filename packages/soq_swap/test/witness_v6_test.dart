// decodeWitnessV6 on strings the vectors shared with the node do not hold
// (address/witness_v6_test.go at SDK 6f003755e): bytes above 126, bytes at
// the edges of the ranges the byte and case checks test, and strings that
// fail two checks or more, where the order of the checks decides the reason.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/bech32m.dart'
    show bech32Charset, bech32mCreateChecksum, convertBits;
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/vectors.dart';

Uint8List progOf(int fill) => Uint8List(32)..fillRange(0, 32, fill);

/// A prefix, the separator, the groups of five bits and the bech32m checksum
/// over them. The string passes the checksum whatever the prefix and the
/// groups are.
String checksummed(String hrp, List<int> groups) {
  final sb = StringBuffer(hrp)..write('1');
  for (final g in [...groups, ...bech32mCreateChecksum(hrp, groups)]) {
    sb.writeCharCode(bech32Charset.codeUnitAt(g));
  }
  return sb.toString();
}

/// The data part of an address before its checksum: the witness version,
/// then the program in groups of five bits, zero padded.
List<int> groupsOf(int version, List<int> program) => [
  version,
  ...convertBits(program, 8, 5, pad: true),
];

/// A string decodeWitnessV6 refuses. reason names the check that refuses
/// it, in the words of the shared vectors.
typedef OrderCase = ({
  String name,
  String prefix,
  String address,
  String reason,
});

List<OrderCase> orderCases(WitnessAddressVectors set) {
  final program = progOf(0x5a);
  const other = {'sq': 'ssq', 'ssq': 'sq'};

  // For each prefix, a string the shared vectors refuse for its bech32
  // checksum. Any of them serves, and the first in the file is taken.
  final bech32Vector = <String, String>{};
  for (final v in set.invalid) {
    if (v.version == 6 && v.reason == 'checksum_bech32') {
      bech32Vector.putIfAbsent(v.prefix, () => v.address);
    }
  }

  final cases = <OrderCase>[];
  for (final hrp in [SoqNetwork.mainnet.hrp, SoqNetwork.stagenet.hrp]) {
    final valid = encodeWitnessV6(hrp, program);
    final sep = hrp.length;
    final long = valid + 'q' * (maxAddressLength + 1 - valid.length);
    final bech32 = bech32Vector[other[hrp]]!;
    final version1 = encodeBech32m(other[hrp]!, 1, program);
    final padded = groupsOf(1, program);
    padded[padded.length - 1] |= 1;

    cases.addAll([
      // A refused byte and mixed case come before the length limit.
      (
        name: 'a space in a string of more than 90 characters',
        prefix: hrp,
        address: '$long ',
        reason: 'whitespace',
      ),
      (
        name: 'mixed case in a string of more than 90 characters',
        prefix: hrp,
        address: long.substring(0, 1).toUpperCase() + long.substring(1),
        reason: 'mixed_case',
      ),
      // The length limit comes before the separator, and 90 characters are
      // within it.
      (
        name: 'more than 90 characters and no separator',
        prefix: hrp,
        address: 'q' * (maxAddressLength + 1),
        reason: 'length_over_90',
      ),
      (
        name: 'more than 90 characters and nothing before the separator',
        prefix: hrp,
        address: '1${'q' * maxAddressLength}',
        reason: 'length_over_90',
      ),
      (
        name: '90 characters and no separator',
        prefix: hrp,
        address: 'q' * maxAddressLength,
        reason: 'separator_missing',
      ),
      // No separator comes before the six characters of the checksum and
      // before the alphabet.
      (
        name: 'no separator and five characters',
        prefix: hrp,
        address: 'qqqqq',
        reason: 'separator_missing',
      ),
      (
        name: 'no separator and seven characters, one outside the alphabet',
        prefix: hrp,
        address: 'bqqqqqq',
        reason: 'separator_missing',
      ),
      // An empty prefix comes before the six characters of the checksum.
      (
        name: 'nothing before the separator and five characters after it',
        prefix: hrp,
        address: '1qqqqq',
        reason: 'prefix_empty',
      ),
      // The six characters of the checksum come before the alphabet.
      (
        name: 'five characters after the separator, one outside the alphabet',
        prefix: hrp,
        address: '${hrp}1bqqqq',
        reason: 'checksum_short',
      ),
      // A bech32 checksum comes before the prefix. The vectors hold the
      // string under its own prefix only.
      (
        name: 'a bech32 checksum under the other prefix',
        prefix: hrp,
        address: bech32,
        reason: 'checksum_bech32',
      ),
      // The prefix comes before the witness version.
      (
        name: 'a version 1 address of the other prefix',
        prefix: hrp,
        address: version1,
        reason: 'prefix',
      ),
      (
        name: 'no witness version under the other prefix',
        prefix: hrp,
        address: checksummed(other[hrp]!, const []),
        reason: 'prefix',
      ),
      // The witness version comes before the padding.
      (
        name: 'version 1 with a non-zero padding bit',
        prefix: hrp,
        address: checksummed(hrp, padded),
        reason: 'version',
      ),
      // The separator is the last "1" of the string.
      (
        name: 'a 1 among the last six characters',
        prefix: hrp,
        address:
            '${valid.substring(0, valid.length - 3)}1'
            '${valid.substring(valid.length - 2)}',
        reason: 'checksum_short',
      ),
      (
        name: 'a 1 in the data part before the last six characters',
        prefix: hrp,
        address: '${valid.substring(0, sep + 10)}1${valid.substring(sep + 11)}',
        reason: 'checksum',
      ),
      (
        name: 'a 1 inside the prefix, under the checksum of that prefix',
        prefix: hrp,
        address: checksummed(
          '${hrp.substring(0, 1)}1${hrp.substring(1)}',
          groupsOf(6, program),
        ),
        reason: 'prefix',
      ),
    ]);
  }
  return cases;
}

void main() {
  late final WitnessAddressVectors set;
  setUpAll(() async {
    set = await loadWitnessAddressVectors();
  });

  // A byte above 126 is refused by the byte check, before anything reads the
  // bech32 table. The highest byte in the shared vectors is 'z' (0x7a), so
  // they do not reach the upper bound: here DEL, the first byte outside
  // ASCII and the last are written over the first byte of the prefix and
  // over a byte of the data part of every valid version 6 vector.
  test('TestWitnessV6DecoderRefusesBytesAbove126', () {
    for (final v in set.valid.where((v) => v.version == 6)) {
      final sep = v.address.lastIndexOf('1');
      for (final at in [0, sep + 2]) {
        for (final b in [0x7f, 0x80, 0xff]) {
          final written = v.address.codeUnits.toList();
          written[at] = b;
          expect(
            () => decodeWitnessV6(v.prefix, String.fromCharCodes(written)),
            throwsKind(SwapErrorKind.invalidChar),
            reason: '"${v.address}" with byte $b at offset $at',
          );
        }
      }
    }
  });

  // The byte check and the two letter ranges of the case check, at their
  // edges. '!' (33) and '~' (126) are the lowest and the highest byte the
  // byte check lets through. '@', '[', '`' and '{' are the neighbours of
  // 'A', 'Z', 'a' and 'z' and are not letters. Written over the first byte
  // of the prefix, each leaves a string that passes the byte and case checks
  // and fails the checksum. 'a', 'z', 'A' and 'Z' are letters: a string
  // whose only upper-case letter is one of them, or whose only lower-case
  // letter is, is mixed case and refused.
  test('TestWitnessV6DecoderByteAndCaseEdges', () {
    final letters = {'a': 0, 'z': 0};
    for (final v in set.valid.where((v) => v.version == 6)) {
      final lower = v.address;
      final upper = v.address.toUpperCase();

      for (final (input, b) in [
        (lower, '!'),
        (lower, '~'),
        (lower, '@'),
        (lower, '['),
        (upper, '`'),
        (upper, '{'),
      ]) {
        final written = input.codeUnits.toList();
        written[0] = b.codeUnitAt(0);
        expect(
          () => decodeWitnessV6(v.prefix, String.fromCharCodes(written)),
          throwsKind(reasonKind['checksum']!),
          reason: '"$input" with "$b" as its first byte',
        );
      }

      for (final letter in letters.keys) {
        if (!lower.contains(letter)) continue;
        letters[letter] = letters[letter]! + 1;
        for (final written in [
          lower.replaceAll(letter, letter.toUpperCase()),
          upper.replaceAll(letter.toUpperCase(), letter),
        ]) {
          expect(
            () => decodeWitnessV6(v.prefix, written),
            throwsKind(reasonKind['mixed_case']!),
            reason: '"$written"',
          );
        }
      }
    }
    for (final MapEntry(key: letter, value: n) in letters.entries) {
      expect(n, greaterThan(0), reason: 'no valid vector holds "$letter"');
    }
  });

  // The order of the checks, where the shared vectors leave it open. Under
  // each prefix every case but two fails two or more checks, and the decoder
  // reports the one that comes first in the order it documents. The other
  // two fail one check each: the string of exactly 90 characters, which the
  // length limit lets through and the separator check refuses, and the
  // string under the checksum of a prefix with a "1" inside it, which passes
  // every check but the prefix comparison.
  test('TestWitnessV6DecoderOrderOfChecks', () {
    for (final c in orderCases(set)) {
      final want = reasonKind[c.reason];
      expect(want, isNotNull, reason: '${c.name}: reason "${c.reason}"');
      expect(
        () => decodeWitnessV6(c.prefix, c.address),
        throwsKind(want!),
        reason:
            '${c.name}, "${c.address}" under "${c.prefix}": want the '
            'error of "${c.reason}"',
      );
    }
  });
}
