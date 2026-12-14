// tx/deserialize_test.go at SDK 6f003755e: a transaction read back from
// the bytes the package writes, and every other byte string refused.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/payments.dart';
import 'support/vectors.dart';
import 'support/world.dart';

void main() {
  late Verifier verifier;

  setUpAll(() async {
    verifier = HostVerifier(await HostMlDsa44.load());
  });

  /// BuildSignedTransaction: the payment built, signed and checked.
  SoqTransaction signedSend(List<Utxo> inputs, Signer signer) {
    final t = buildSendTransaction(
      inputs,
      scriptP2wpkh(hash32(0x02)),
      1000000000,
      scriptP2wpkh(hash32(0x03)),
      1000,
    );
    signAll(t, signer);
    verifyAll(t, verifier);
    return t;
  }

  // deserializeTransaction reads back what serialize writes: every field,
  // and the same bytes again, for a signed payment, an unsigned one and a
  // witness with an empty item and items of every length class of a
  // compact size.
  test('TestDeserializeReadsBackWhatSerializeWrites', () async {
    final (signer, pairs) = await realKeys(2);
    final inputs = [
      Utxo(
        txid: displayTxId,
        vout: 3,
        value: 5000000000,
        address: pairs[0].address,
      ),
      Utxo(
        txid: displayTxId,
        vout: 70000,
        value: 5000000000,
        address: pairs[1].address,
      ),
    ];
    final signed = signedSend(inputs, signer);
    final unsigned = buildSendTransaction(
      inputs,
      scriptP2wpkh(hash32(0x02)),
      1000000000,
      scriptP2wpkh(hash32(0x03)),
      1000,
    );
    final odd = signed.clone();
    odd.inputs[0].witness = [
      Uint8List(0),
      Uint8List(0xfc),
      Uint8List(0xfd),
      Uint8List(0x10000),
    ];
    odd.inputs[1].witness = [];
    odd.inputs[1].sequence = 0xfffffffd;
    odd.lockTime = 70000;
    odd.version = 1;

    final cases = {
      'a signed payment': signed,
      'an unsigned payment': unsigned,
      'a witness of every length class': odd,
    };
    cases.forEach((name, want) {
      final raw = want.serialize();
      final got = deserializeTransaction(raw);
      expect(got.serialize(), raw, reason: '$name: the bytes read back');
      expect(got.txid(), want.txid(), reason: '$name: the txid read back');
      expect(got.version, want.version, reason: '$name: version');
      expect(got.lockTime, want.lockTime, reason: '$name: lock time');
      expect(got.inputs, hasLength(want.inputs.length), reason: name);
      expect(got.outputs, hasLength(want.outputs.length), reason: name);
      for (final (i, input) in got.inputs.indexed) {
        final w = want.inputs[i];
        expect(
          bytesEqual(input.txid, w.txid) &&
              input.vout == w.vout &&
              input.sequence == w.sequence &&
              input.witness.length == w.witness.length,
          isTrue,
          reason: '$name: input $i read back',
        );
        expect(
          input.value == 0 &&
              input.scriptPubKey.isEmpty &&
              input.address.isEmpty,
          isTrue,
          reason: '$name: input $i carries what the bytes do not hold',
        );
      }
      for (final (i, output) in got.outputs.indexed) {
        expect(
          output.value,
          want.outputs[i].value,
          reason: '$name: output $i value',
        );
        expect(
          output.scriptPubKey,
          want.outputs[i].scriptPubKey,
          reason: '$name: output $i script',
        );
      }
      expect(
        deserializeTransactionHex(want.serializeHex()).txid(),
        want.txid(),
        reason: '$name: deserializeTransactionHex',
      );
    });
  });

  // Bytes serialize does not write are refused with txMalformed: every
  // truncation, a byte after the lock time, an input script, another
  // witness flag, the marker with no witness, a count in a longer form than
  // it needs, a count the bytes left cannot hold, and no inputs.
  test('TestDeserializeRefusesWhatSerializeDoesNotWrite', () async {
    final (signer, pairs) = await realKeys(1);
    final inputs = [
      Utxo(
        txid: displayTxId,
        vout: 0,
        value: 5000000000,
        address: pairs[0].address,
      ),
    ];
    final raw = signedSend(inputs, signer).serialize();
    for (var n = 0; n < raw.length; n++) {
      expect(
        () => deserializeTransaction(Uint8List.sublistView(raw, 0, n)),
        throwsKind(SwapErrorKind.txMalformed),
        reason: 'the first $n of ${raw.length} bytes',
      );
    }
    final plain = buildSendTransaction(
      inputs,
      scriptP2wpkh(hash32(0x02)),
      1000000000,
      scriptP2wpkh(hash32(0x03)),
      1000,
    ).serialize();
    // version 4 | marker flag 2 | input count 1 at 6 | txid 32 | vout 4 |
    // script length at 43
    List<int> edit(List<int> b, int at, int cut, [List<int> put = const []]) =>
        [...b.sublist(0, at), ...put, ...b.sublist(at + cut)];
    const script = 4 + 1 + 41 + 1 + 8;
    final cases = <String, List<int>>{
      'a byte after the lock time': [...raw, 0],
      'an input script': edit(raw, 43, 1, [1, 0x51]),
      'witness flag 2': edit(raw, 5, 1, [2]),
      'the marker with no witness': edit(
        edit(plain, plain.length - 4, 0, [0]),
        4,
        0,
        [0, 1],
      ),
      'an input count in three bytes': edit(raw, 6, 1, [0xfd, 1, 0]),
      'an input count of a thousand': edit(raw, 6, 1, [0xfd, 0xe8, 3]),
      'an output script length in 9 bytes': edit(plain, script, 1, [
        0xff,
        34,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
      ]),
      'an output count in five bytes': edit(plain, 4 + 1 + 41, 1, [
        0xfe,
        plain[4 + 1 + 41],
        0,
        0,
        0,
      ]),
      'an output script of 2^63-1 bytes': edit(plain, script, 1, [
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0x7f,
      ]),
      // A uint64 of 2^63 or more reads as a negative int in Dart.
      'an output script of 2^64-1 bytes': edit(plain, script, 1, [
        0xff,
        ...List.filled(8, 0xff),
      ]),
      'an output script of 2^32 bytes': edit(plain, script, 1, [
        0xff,
        0,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
      ]),
      'no inputs and no witness': edit(plain, 4, 42, [0]),
    };
    cases.forEach((name, b) {
      expect(
        () => deserializeTransaction(b),
        throwsKind(SwapErrorKind.txMalformed),
        reason: name,
      );
    });
    expect(
      () => deserializeTransactionHex('zz'),
      throwsKind(SwapErrorKind.txMalformed),
      reason: 'hexadecimal digits that are not hex',
    );

    // A count or length larger than the bytes left is refused where it is
    // read. The refusal names neither the value read nor the bytes left,
    // which Go's text holds (tx/deserialize_test.go:129); see
    // TestDeserializeRefusalNamesNoFigureReadFromTheBytes.
    expect(
      () => deserializeTransaction(
        edit(plain, script, 1, [0xff, 0, 0, 0, 0, 1, 0, 0, 0]),
      ),
      throwsA(
        isA<SwapException>().having(
          (e) => e.toString(),
          'text',
          allOf(
            contains('a count larger than the bytes left'),
            isNot(contains('4294967296')),
          ),
        ),
      ),
      reason: 'a script length of 2^32',
    );
    expect(
      () => deserializeTransaction(
        edit(plain, script, 1, [0xff, ...List.filled(8, 0xff)]),
      ),
      throwsA(
        isA<SwapException>().having(
          (e) => e.toString(),
          'text',
          allOf(
            contains('a count larger than the bytes left'),
            isNot(contains('18446744073709551615')),
          ),
        ),
      ),
      reason: 'a script length of 2^64 - 1',
    );
  });

  // Not in the Go tests: a refusal of digits that are not hex prints none
  // of the digits it was given, as Go's encoding/hex errors print none. A
  // claim's bytes hold the secret, and a waiting claim is read back from
  // its record with deserializeTransactionHex. The claim the node mined is
  // given with one character that is not a hex digit, in either case: at
  // each place from the length of the preimage's item to the length of
  // the item after it, and at the first, middle and last digit of every
  // other item. It is also given cut short, with a digit more, and with a
  // character put before the preimage, and the preimage's digits are given
  // with a digit more. Each refusal is txMalformed with the decoder's
  // FormatException as the cause, which keeps the decoder's message and no
  // source; its offset names the pair that holds the character, and no
  // text in the chain holds a run of eight digits of what was given.
  test('TestDeserializeHexRefusalPrintsNoDigitOfTheClaim', () async {
    final claim = (await loadMinedSpends())[0];
    final hex = claim.raw;
    final preimage = bytesToHex(claim.witness[2]);
    final at = hex.indexOf(preimage);
    expect(
      at > 0 && hex.lastIndexOf(preimage) == at,
      isTrue,
      reason: "the preimage's digits stand once in the claim",
    );
    final read = {
      'the preimage': preimage,
      for (final (i, item) in claim.witness.indexed)
        if (item.length >= 8) 'witness item $i': bytesToHex(item),
    };

    SwapException refusal(String given) {
      try {
        deserializeTransactionHex(given);
      } on SwapException catch (e) {
        return e;
      }
      fail('the digits were read as a transaction');
    }

    final places = <int>{
      for (var i = at - 2; i < at + preimage.length + 2; i++) i,
      for (final item in claim.witness)
        if (item.length >= 8)
          for (final i in [0, item.length, 2 * item.length - 1])
            hex.indexOf(bytesToHex(item)) + i,
    };
    for (final place in places) {
      for (final given in [hex, hex.toUpperCase()]) {
        final name = 'a character that is not hex at $place';
        final e = refusal(given.replaceRange(place, place + 1, 'g'));
        expect(e.kind, SwapErrorKind.txMalformed, reason: name);
        expect(
          e.cause,
          isA<FormatException>()
              .having((c) => c.message, 'message', 'not a hex digit')
              .having((c) => c.offset, 'offset', place - place % 2),
          reason: name,
        );
        printsNoRunOf(name, e, {...read, 'the claim': given});
      }
    }

    for (final (name, given) in [
      ('the claim cut short by a digit', hex.substring(0, hex.length - 1)),
      ('the claim and a digit more', '${hex}0'),
      ('a character before the preimage', hex.replaceRange(at, at, 'g')),
      ("the preimage's digits and a digit more", '${preimage}0'),
    ]) {
      final e = refusal(given);
      expect(e.kind, SwapErrorKind.txMalformed, reason: name);
      expect(
        e.cause,
        isA<FormatException>()
            .having(
              (c) => c.message,
              'message',
              'a hex string has an even number of digits',
            )
            .having((c) => c.offset, 'offset', isNull),
        reason: name,
      );
      printsNoRunOf(name, e, {...read, 'the digits given': given});
    }
  });

  // Not in the Go tests: a refusal of the reader names no figure read from
  // the bytes or counted from them. The claim the node mined is read with
  // its secret and with five others of the same length. Its preimage's
  // length is made the first byte of a three, five and nine byte size, with
  // secrets that start with a size each form refuses and with the others;
  // each byte outside the secret is set to each of fourteen values; and the
  // bytes are cut at every length. Each refusal is txMalformed, with no
  // cause, and its message is one of the reader's fixed texts.
  test('TestDeserializeRefusalNamesNoFigureReadFromTheBytes', () async {
    const texts = {
      'a witness flag other than 0x01',
      'no inputs',
      'an input has a script',
      'the witness marker with no witness',
      'bytes after the lock time',
      'a field that passes the end of the bytes',
      'a compact size in three bytes below 0xfd',
      'a compact size in five bytes below 0x10000',
      'a compact size in nine bytes below 2^32',
      'a count larger than the bytes left',
    };
    final claim = (await loadMinedSpends())[0];
    final mined = hexToBytes(claim.raw);
    final preimage = claim.witness[2];
    final at = claim.raw.indexOf(bytesToHex(preimage)) ~/ 2;
    expect(mined[at - 1], preimage.length, reason: "the preimage's length");
    Uint8List secret(Uint8List raw, List<int> s) =>
        Uint8List.fromList(raw)..setRange(at, at + s.length, s);
    final claims = [
      for (final f in <int Function(int, int)>[
        (x, _) => x,
        (x, _) => x ^ 0x5a,
        (_, _) => 0,
        (_, _) => 0xff,
        (_, _) => 1,
        (_, i) => (i * 37 + 11) & 0xff,
      ])
        secret(mined, [for (final (i, x) in preimage.indexed) f(x, i)]),
    ];

    String? message(Uint8List raw) {
      try {
        deserializeTransaction(raw);
        return null;
      } on SwapException catch (e) {
        return e.kind == SwapErrorKind.txMalformed && e.cause == null
            ? e.message
            : '$e';
      }
    }

    final named = <String>[];
    void read(String name, Uint8List raw) {
      final m = message(raw);
      if (m != null && !texts.contains(m)) named.add('$name: $m');
    }

    for (final (first, start, want) in [
      (0xfd, [0x10, 0], 'a compact size in three bytes below 0xfd'),
      (0xfe, [1, 2, 0, 0], 'a compact size in five bytes below 0x10000'),
      (
        0xff,
        [1, 2, 3, 4, 0, 0, 0, 0],
        'a compact size in nine bytes below 2^32',
      ),
      (0xfd, [0xff, 0xff], 'a count larger than the bytes left'),
    ]) {
      final name = 'a size that starts 0x${first.toRadixString(16)} on $start';
      expect(
        message(secret(mined, start)..[at - 1] = first),
        want,
        reason: name,
      );
      for (final (k, c) in claims.indexed) {
        read('$name, secret $k', secret(c, start)..[at - 1] = first);
        read(
          '$name, secret $k as it is',
          Uint8List.fromList(c)..[at - 1] = first,
        );
      }
    }
    const values = [0, 1, 2, 3, 0x10, 0x20, 0x21, 0x40, 0x7f, 0x80];
    for (final (k, c) in claims.indexed) {
      for (var i = 0; i < c.length; i++) {
        if (i >= at && i < at + preimage.length) continue;
        for (final v in [...values, 0xfc, 0xfd, 0xfe, 0xff]) {
          if (v == c[i]) continue;
          read('secret $k, byte $i set to $v', Uint8List.fromList(c)..[i] = v);
        }
      }
      for (var n = 0; n < c.length; n++) {
        read('secret $k, cut to $n bytes', Uint8List.sublistView(c, 0, n));
      }
    }
    expect(named, isEmpty, reason: named.take(5).join('\n'));

    // Three texts pinned where they are given: a field cut short, a script
    // on an input, and a witness flag other than 0x01.
    expect(mined.sublist(4, 6), [0, 1], reason: 'the witness marker');
    expect(mined[43], 0, reason: "the first input's script length");
    for (final (name, given, want) in [
      (
        'a version cut short',
        Uint8List.sublistView(mined, 0, 2),
        'a field that passes the end of the bytes',
      ),
      (
        'a script on the first input',
        Uint8List.fromList(mined)..[43] = 1,
        'an input has a script',
      ),
      (
        'a witness flag of 2',
        Uint8List.fromList(mined)..[5] = 2,
        'a witness flag other than 0x01',
      ),
    ]) {
      expect(message(given), want, reason: name);
    }
  });
}
