// tx/deserialize_test.go at SDK 6f003755e: a transaction read back from
// the bytes the package writes, and every other byte string refused.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/payments.dart';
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
    // read.
    expect(
      () => deserializeTransaction(
        edit(plain, script, 1, [0xff, 0, 0, 0, 0, 1, 0, 0, 0]),
      ),
      throwsA(
        isA<SwapException>().having(
          (e) => e.toString(),
          'text',
          contains('a count of 4294967296'),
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
          contains('a count of 18446744073709551615'),
        ),
      ),
      reason: 'a script length of 2^64 - 1',
    );
  });
}
