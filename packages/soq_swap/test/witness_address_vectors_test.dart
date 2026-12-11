// The witness address vectors shared with the node,
// address/witness_address_vectors_test.go at SDK 23357ba35: one test here
// per Go test, under the Go test's name. The file is a byte-for-byte copy of
// src/test/data/witness_address_vectors.json in the soqucoin repository at
// ed615ae9333275a05b392b16e95c8f2d9039757c, pinned by its SHA-256.
//
// The file holds two address forms. Version 1 is the payment address; its
// vectors run against the payment address functions. Version 6 is the
// script-hash form; its vectors run against encodeWitnessV6 and
// decodeWitnessV6. The Go fuzz target has no Dart counterpart.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/vectors.dart';

Uint8List progOf(int fill) => Uint8List(32)..fillRange(0, 32, fill);

void main() {
  late final WitnessAddressVectors set;
  setUpAll(() async {
    set = await loadWitnessAddressVectors();
  });

  test('TestWitnessAddressVectorsFile', () {
    expect(set.valid.length, 32);
    expect(set.invalid.length, 406);

    // The prefixes the file names are the prefixes of the networks. The
    // node's testnet has no network type here; it shares mainnet's prefix.
    for (final n in SoqNetwork.all) {
      expect(set.networks[n.chainId], n.hrp, reason: 'network ${n.chainId}');
    }
    expect(set.networks.length, 4);
    expect(set.networks['test'], SoqNetwork.mainnet.hrp);

    final valid = <(String, int), int>{};
    for (final v in set.valid) {
      valid.update((v.prefix, v.version), (n) => n + 1, ifAbsent: () => 1);
      expect(v.program.length, witnessProgramSize, reason: v.address);
    }
    final reasons = <(String, int), Map<String, int>>{};
    for (final v in set.invalid) {
      expect(
        reasonKind.containsKey(v.reason),
        isTrue,
        reason:
            'invalid vector "${v.address}": reason "${v.reason}" has no '
            'error kind here',
      );
      reasons
          .putIfAbsent((v.prefix, v.version), () => {})
          .update(v.reason, (n) => n + 1, ifAbsent: () => 1);
    }
    for (final prefix in [SoqNetwork.mainnet.hrp, SoqNetwork.stagenet.hrp]) {
      for (final version in [1, 6]) {
        final form = (prefix, version);
        expect(valid[form], 8, reason: '$prefix version $version: valid');
        for (final reason in reasonKind.keys) {
          expect(
            reasons[form]?[reason] ?? 0,
            greaterThan(0),
            reason:
                '$prefix version $version: no invalid vector with reason '
                '"$reason"',
          );
        }
      }
    }
    expect(valid.length, 4);
    expect(reasons.length, 4);
  });

  test('TestWitnessV6VectorsEncodeAndDecode', () {
    for (final v in set.valid.where((v) => v.version == 6)) {
      expect(
        encodeWitnessV6(v.prefix, v.program),
        v.address,
        reason: 'encodeWitnessV6("${v.prefix}", ${bytesToHex(v.program)})',
      );
      for (final written in [v.address, v.address.toUpperCase()]) {
        expect(
          decodeWitnessV6(v.prefix, written),
          v.program,
          reason: 'decodeWitnessV6("${v.prefix}", "$written")',
        );
      }
    }
  });

  test('TestWitnessV6DecoderRefusesInvalidVectors', () {
    for (final v in set.invalid.where((v) => v.version == 6)) {
      expect(
        () => decodeWitnessV6(v.prefix, v.address),
        throwsKind(reasonKind[v.reason]!),
        reason: '${v.reason} vector "${v.address}" under "${v.prefix}"',
      );
    }
  });

  // A version 1 address is not a version 6 address, and an address of one
  // prefix is not an address of the other, whatever the program.
  test('TestWitnessV6DecoderRefusesVersion1AndOtherPrefixes', () {
    const other = {'sq': 'ssq', 'ssq': 'sq'};
    for (final v in set.valid) {
      for (final written in [v.address, v.address.toUpperCase()]) {
        if (v.version == 1) {
          expect(
            () => decodeWitnessV6(v.prefix, written),
            throwsKind(SwapErrorKind.unsupportedWitnessVersion),
            reason: 'version 1 address "$written"',
          );
          continue;
        }
        expect(
          () => decodeWitnessV6(other[v.prefix]!, written),
          throwsKind(SwapErrorKind.invalidHrp),
          reason: '"$written" under prefix "${other[v.prefix]}"',
        );
      }
    }
  });

  // The prefix argument is one of the networks' prefixes, written as the
  // network writes it. A prefix of no network carries a valid checksum as
  // easily as a real one, so the codec refuses it in both directions.
  test('TestWitnessV6RefusesAPrefixOfNoNetwork', () {
    final program = progOf(0x5a);
    for (final hrp in ['', 'bc', 'tb', 's', 'sqq', 'soq', 'SQ', 'Ssq', ' sq']) {
      expect(
        () => encodeWitnessV6(hrp, program),
        throwsKind(SwapErrorKind.invalidHrp),
        reason: 'encodeWitnessV6("$hrp")',
      );
      // A well-formed version 6 string under this prefix, from the generic
      // encoder.
      final written = encodeBech32m(hrp, 6, program);
      expect(
        () => decodeWitnessV6(hrp, written),
        throwsKind(SwapErrorKind.invalidHrp),
        reason: 'decodeWitnessV6("$hrp", "$written")',
      );
    }
  });

  // An OP_6 output whose program is not 32 bytes can never be spent, so the
  // encoder writes an address for 32 bytes and for no other length.
  test('TestWitnessV6EncoderTakes32BytesOnly', () {
    for (final hrp in [SoqNetwork.mainnet.hrp, SoqNetwork.stagenet.hrp]) {
      for (var size = 0; size <= 40; size++) {
        if (size == witnessProgramSize) {
          expect(encodeWitnessV6(hrp, Uint8List(size)), isNotEmpty);
          continue;
        }
        expect(
          () => encodeWitnessV6(hrp, Uint8List(size)),
          throwsKind(SwapErrorKind.invalidLength),
          reason: '$hrp, $size bytes',
        );
      }
    }
  });

  // The version 1 path, against the same file: the payment address
  // functions decode and build what the node does for version 1, and refuse
  // every version 6 string, so nothing that sends funds to a user-supplied
  // address can reach a version 6 output. The Go test's assertions on
  // Validate, AddressToScriptHash and New have no counterpart: the package
  // ports none of the three.
  test('TestVersion1PathAgainstTheVectors', () {
    expect(isSupportedWitnessVersion(1), isTrue);
    expect(isSupportedWitnessVersion(6), isFalse);

    for (final v in set.valid) {
      for (final written in [v.address, v.address.toUpperCase()]) {
        if (v.version == 6) {
          expect(
            () => decodeBech32m(v.prefix, written),
            throwsKind(SwapErrorKind.unsupportedWitnessVersion),
            reason: 'decodeBech32m("$written")',
          );
          expect(
            () => scriptFor(written),
            throwsKind(SwapErrorKind.unsupportedWitnessVersion),
            reason: 'scriptFor("$written")',
          );
          continue;
        }
        final want = [0x51, 0x20, ...v.program];
        final decoded = decodeBech32m(v.prefix, written);
        expect(decoded.version, 1, reason: 'decodeBech32m("$written")');
        expect(decoded.program, v.program, reason: 'decodeBech32m("$written")');
        expect(scriptFor(written), want, reason: 'scriptFor("$written")');
      }

      if (v.version == 6) {
        expect(
          () => witnessProgramScript(6, v.program),
          throwsKind(SwapErrorKind.unsupportedWitnessVersion),
          reason: 'witnessProgramScript(6, ${bytesToHex(v.program)})',
        );
        continue;
      }
      expect(encodeBech32m(v.prefix, 1, v.program), v.address);
      expect(witnessProgramScript(1, v.program), [0x51, 0x20, ...v.program]);
    }

    for (final v in set.invalid.where((v) => v.version == 1)) {
      expect(
        () => decodeBech32m(v.prefix, v.address),
        throwsA(isA<SwapException>()),
        reason: '${v.reason} vector "${v.address}" under "${v.prefix}"',
      );
    }
  });
}
