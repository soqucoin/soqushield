// tx/sighash_node_test.go at SDK 6f003755e. test/vectors/
// sighash_node_vector.json was recorded from the node's own
// sdk_sighash_vector_tests suite, which builds the transaction below from
// the same fixed fields, signs both inputs through ProduceSignature with a
// fixed ML-DSA-44 key, and asserts the same digests and txid. The two files
// pin each other: a change to the BIP 143 preimage on either side fails one
// of them.
//
// The signature is the node's, so the package's sigHash is shown to produce
// the message the node signed: an ML-DSA signature verifies over exactly one
// message, so the host library passing over the package's digest is the
// proof. The node's ML-DSA signing is randomised, so the witness here is one
// run's output; the digests, txid and key are deterministic.
//
// The node's witnesses pass verifyInput, the check of a payment input's
// witness, with the host library as the verifier, and the host library is
// also asked directly over the recomputed and the recorded digests.
import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/inputs.dart';
import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/vectors.dart';
import 'support/world.dart';

/// buildNodeVector: the fixture's transaction from its fields through the
/// package's own constructors, unsigned.
SoqTransaction buildNodeVector(NodeVector v) {
  final tx = SoqTransaction(version: v.version, lockTime: v.lockTime);
  for (final (i, input) in v.inputs.indexed) {
    tx.addInput(
      txid: input.txid,
      vout: input.vout,
      value: input.value,
      scriptPubKey: input.scriptPubKey,
      address: v.addressSq,
    );
    expect(
      tx.inputs[i].sequence,
      input.sequence,
      reason: 'input $i: addInput sequence, node used ${input.sequence}',
    );
  }
  for (final output in v.outputs) {
    tx.addOutput(output.value, output.scriptPubKey);
  }
  return tx;
}

/// attachNodeWitness: the node's witness stacks on the rebuilt transaction.
void attachNodeWitness(NodeVector v, SoqTransaction tx) {
  for (final (i, stack) in v.witness.indexed) {
    expect(stack.length, 2, reason: 'input $i: node witness items');
    tx.inputs[i].witness = [
      Uint8List.fromList(stack[0]),
      Uint8List.fromList(stack[1]),
    ];
  }
}

/// The raw key and signature of a payment witness: 0x00 and the key, the
/// signature and the hash type byte.
(Uint8List key, Uint8List signature, int hashType) rawForms(
  List<Uint8List> witness,
) => (
  witness[1].sublist(1),
  witness[0].sublist(0, signatureSize),
  witness[0][signatureSize],
);

void main() {
  late NodeVector v;
  late HostMlDsa44 host;

  setUpAll(() async {
    v = await loadNodeVector();
    host = await HostMlDsa44.load();
  });

  test('TestSighashMatchesNodeVector', () {
    final tx = buildNodeVector(v);

    // The digests the node handed its signer, from the unsigned transaction.
    for (final (i, want) in v.digests.indexed) {
      expect(
        bytesToHex(sigHash(tx, i, sigHashAll)),
        want,
        reason: 'input $i: the package sighash against the node\'s',
      );
    }
    expect(tx.txid(), v.txid, reason: 'unsigned txid');

    attachNodeWitness(v, tx);

    // Byte-identical to the node's serialization of its signed transaction.
    expect(
      tx.serializeHex(),
      v.signedTx,
      reason: 'the serialized transaction differs from the node\'s',
    );
    expect(tx.txid(), v.txid, reason: 'signed txid');

    // The node's signatures verify over the package's digests: the package
    // signs the message the node signs. verifyAll reads the hash type from
    // the witness and recomputes; the host library is the same check over
    // the recorded digest with the node's signature and key.
    expect(
      () => verifyAll(tx, HostVerifier(host)),
      returnsNormally,
      reason: 'the node witness verifies under the package',
    );
    for (final (i, input) in tx.inputs.indexed) {
      final (key, signature, hashType) = rawForms(input.witness);
      expect(hashType, sigHashAll, reason: 'input $i: hash type');
      expect(key.length, publicKeySize, reason: 'input $i: key length');
      expect(input.witness[1][0], 0x00, reason: 'input $i: key prefix');
      expect(
        host.verify(key, sigHash(tx, i, hashType), signature),
        isTrue,
        reason: 'input $i: node signature over the recomputed digest',
      );
      expect(
        host.verify(key, hexToBytes(v.digests[i]), signature),
        isTrue,
        reason: 'input $i: node signature over the recorded digest',
      );
    }
  });

  // tx/sighash_scriptcode_test.go:135-168 (TestScriptCodeDigestCommitsToThe
  // HashType): the hash type is the last field of the preimage, so the
  // digest at 0x00, 0x04 and 0x40 is not the digest at SIGHASH_ALL. The
  // four digests are those tx.ComputeSigHashWithScriptCode returns at SDK
  // 6f003755e for input 0 of this transaction, over a script code of 117
  // bytes of 0x63 as in the Go test.
  test('TestScriptCodeDigestCommitsToTheHashType', () {
    final tx = buildNodeVector(v);
    final code = List<int>.filled(117, 0x63);
    const want = {
      0x01: 'ec9fd759c66111ef130cceb208851ca06f668e5f18ee13f6b6537244483e8153',
      0x00: '4118bb20cabb13aaae17b17ef1dbdf47f7986e111646d6144d93d176006cd398',
      0x04: 'c74ad74edad8b6f4b33bc31df2e8b56e5cbf9a7fb156ed1b232e18c9e00470b8',
      0x40: '52cad6ec7b5a323fbcd4f109288d6d154afc16fb40a0ed290811b4039e36e379',
    };
    for (final MapEntry(key: hashType, value: digest) in want.entries) {
      expect(
        bytesToHex(sigHashWithScriptCode(tx, 0, code, hashType)),
        digest,
        reason: 'hash type 0x${hashType.toRadixString(16)}',
      );
    }
  });

  // An input with no witness beside one with a witness (tx/builder.go:
  // 455-465, 490-498 at SDK 6f003755e): the marker and flag are written,
  // and the input with none writes a count of zero items. The expected
  // bytes are tx.Transaction.Serialize's at that commit for this
  // transaction with a witness of the items aa and bbcc on one input. The
  // transaction id is the node's either way.
  test('TestSerializeWritesEveryWitnessWhenOneInputHasOne', () {
    const prefix =
        '02000000000102201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a0908'
        '070605040302010000000000ffffffff00112233445566778899aabbccddeeff'
        '00102030405060708090a0b0c0d0e0f00300000000ffffffff0200286bee0000'
        '0000225120333333333333333333333333333333333333333333333333333333'
        '33333333330285118500000000225120ec671f444afa19d8ee919c21c76fd2fb'
        'da2d17dc173fe75e94c2fdbea5ef366b';
    const want = [
      // The witness on input 0, none on input 1.
      '${prefix}0201aa02bbcc0000000000',
      // None on input 0, the witness on input 1.
      '${prefix}000201aa02bbcc00000000',
    ];
    for (final (i, hex) in want.indexed) {
      final tx = buildNodeVector(v);
      tx.inputs[i].witness = [
        Uint8List.fromList([0xaa]),
        Uint8List.fromList([0xbb, 0xcc]),
      ];
      expect(tx.serializeHex(), hex, reason: 'the witness on input $i');
      expect(tx.txid(), v.txid, reason: 'the witness on input $i: txid');
    }
  });

  test('TestNodeVectorKeyIsTheSeedKey', () {
    expect(v.seed, sha256Of(utf8.encode('soqucoin')), reason: v.seedLabel);
    final (pk, sk) = host.keypairFromSeed(v.seed);
    expect(
      bytesToHex(sha256Of([...sk, ...pk])),
      v.packedSha256,
      reason: 'the seed key differs from the key the node signed with',
    );
    final program = sha256Of(pk);
    expect(encodeBech32m('sq', 1, program), v.addressSq);
    expect(bytesToHex(program), v.program);
    for (final (i, stack) in v.witness.indexed) {
      expect(
        stack[1].sublist(1),
        pk,
        reason: 'input $i: node witness public key is not the seed key\'s',
      );
    }
  });

  // Every field the BIP 143 preimage commits to, mutated one at a time, must
  // change the digest and fail verification of exactly the inputs whose
  // preimage carries the field. The value and scriptCode of one input reach
  // only that input's digest; outpoints and sequences (hashPrevouts,
  // hashSequence), outputs, version and locktime reach both. A mutation of
  // the witness moves no digest. A test that only checked the happy path
  // could not tell a correct preimage from one that hashes the whole
  // transaction.
  test('TestNodeVectorRejectsEveryPreimageMutation', () {
    const signature = SwapErrorKind.txSignature;
    final cases =
        <
          (
            String,
            void Function(SoqTransaction),
            List<int>,
            SwapErrorKind,
            bool,
          )
        >[
          (
            'input 0 value',
            (tx) => tx.inputs[0].value++,
            [0],
            signature,
            false,
          ),
          (
            'input 1 value',
            (tx) => tx.inputs[1].value++,
            [1],
            signature,
            false,
          ),
          (
            'input 0 sequence',
            (tx) => tx.inputs[0].sequence--,
            [0, 1],
            signature,
            false,
          ),
          (
            'input 1 sequence',
            (tx) => tx.inputs[1].sequence--,
            [0, 1],
            signature,
            false,
          ),
          // A changed scriptCode fails the key-to-program check before the
          // signature is reached; the digest check shows it moved input 0's
          // digest only.
          (
            'input 0 scriptCode',
            (tx) => tx.inputs[0].scriptPubKey[33] ^= 0x01,
            [0],
            SwapErrorKind.txWrongKey,
            false,
          ),
          (
            'input 1 outpoint vout',
            (tx) => bumpVout(tx, 1),
            [0, 1],
            signature,
            false,
          ),
          (
            'input 0 outpoint txid',
            (tx) => tx.inputs[0].txid[0] ^= 0x01,
            [0, 1],
            signature,
            false,
          ),
          (
            'output 0 value',
            (tx) => tx.outputs[0].value++,
            [0, 1],
            signature,
            false,
          ),
          (
            'output 1 script',
            (tx) => tx.outputs[1].scriptPubKey[5] ^= 0x01,
            [0, 1],
            signature,
            false,
          ),
          ('version', (tx) => tx.version++, [0, 1], signature, false),
          ('locktime', (tx) => tx.lockTime++, [0, 1], signature, false),
          (
            'input 0 signature byte',
            (tx) => tx.inputs[0].witness[0][100] ^= 0x01,
            [0],
            signature,
            true,
          ),
          // The hash type byte is outside the signature and moves no digest;
          // the node computes the digest from it, so verifyInput refuses
          // the byte while the raw signature still verifies.
          (
            'input 1 hashtype byte',
            (tx) => tx.inputs[1].witness[0][signatureSize] = 0x02,
            [1],
            SwapErrorKind.txHashType,
            true,
          ),
          (
            'input 0 public key byte',
            (tx) => tx.inputs[0].witness[1][7] ^= 0x01,
            [0],
            SwapErrorKind.txWrongKey,
            true,
          ),
        ];
    final verifier = HostVerifier(host);
    for (final (name, mutate, fail, want, witness) in cases) {
      final tx = buildNodeVector(v);
      attachNodeWitness(v, tx);
      mutate(tx);
      final mustFail = fail.toSet();
      for (final (i, input) in tx.inputs.indexed) {
        if (mustFail.contains(i)) {
          expect(
            () => verifyInput(tx, i, verifier),
            throwsKind(want),
            reason: '$name: input $i after the mutation',
          );
        } else {
          expect(
            () => verifyInput(tx, i, verifier),
            returnsNormally,
            reason: '$name: input $i must be unaffected',
          );
        }
        final digest = sigHash(tx, i, sigHashAll);
        // A preimage mutation moves the digest of exactly the failing
        // inputs; a witness mutation moves none.
        final moved = bytesToHex(digest) != v.digests[i];
        expect(
          moved,
          mustFail.contains(i) && !witness,
          reason: '$name: input $i digest moved',
        );
        final (key, raw, _) = rawForms(input.witness);
        expect(
          host.verify(key, digest, raw),
          !mustFail.contains(i) || want == SwapErrorKind.txHashType,
          reason: '$name: input $i raw signature verifies after the mutation',
        );
      }
    }
  });
}
