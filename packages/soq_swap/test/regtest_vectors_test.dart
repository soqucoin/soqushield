// htlc/regtest_vectors_test.go at SDK 6f003755e. test/vectors/
// regtest_spends.json holds one claim and one refund that a node accepted
// and mined: the SDK's integration harness built them, sent them to a
// regtest node and wrote them out once each was in a block. The file's
// "source" line names the node build. The refund's lock height is 130, the
// two-byte script number with the added zero.
//
// What this holds without a node: the transaction rebuilt from the recorded
// fields serializes to the bytes the node mined, so the witness layout, the
// sequence numbers and the lock time written here are the ones a node took;
// and verifySpend accepts both, so the verifier does not refuse a spend the
// node accepts in this package's form. The signatures are one run's output,
// since signing is randomised. The builders make each spend again in every
// field but the output value: the vectors paid the old fee, and a builder
// now pays the rule of task 5.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/vectors.dart';
import 'support/world.dart';

/// rebuild: the recorded spend made again from its fields through the
/// package's own constants and the transaction's constructors.
(V6Params, SoqTransaction) rebuild(MinedSpend m) {
  final p = V6Params(
    hash: m.hash,
    payeeKeyHash: m.payeeHash,
    payerKeyHash: m.payerHash,
    lockHeight: m.lockHeight,
  );
  final tx = SoqTransaction();
  tx.addInput(
    txid: m.fundedTxid,
    vout: m.fundedVout,
    value: m.fundedValue,
    scriptPubKey: p.outputScript(),
  );
  if (m.kind == 'claim') {
    tx.inputs[0].sequence = claimSequence;
  } else {
    tx.inputs[0].sequence = refundSequence;
    tx.lockTime = m.lockHeight;
  }
  tx.addOutput(m.outputValue, m.outputScript);
  tx.inputs[0].witness = [...m.witness];
  return (p, tx);
}

/// A signer that gives the vector's key and its recorded signature: the
/// vector files hold no private key, so this is the one signer that can
/// put the mined bytes in place.
final class VectorSigner implements Signer {
  VectorSigner(this.m);

  final MinedSpend m;

  @override
  Uint8List publicKeyFor(String address) => m.witness[1];

  @override
  Uint8List sign(String address, Uint8List digest) =>
      Uint8List.sublistView(m.witness[0], 0, signatureSize);
}

/// A verifier that accepts: the recorded signature was made over the
/// vector's own digest, not over a spend the builder makes.
final class AcceptingVerifier implements Verifier {
  const AcceptingVerifier();

  @override
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature) =>
      true;
}

void main() {
  late List<MinedSpend> spends;
  late Verifier verifier;

  setUpAll(() async {
    spends = await loadMinedSpends();
    verifier = HostVerifier(await HostMlDsa44.load());
  });

  test('TestSpendsANodeMinedAreTheBytesWrittenHereAndVerify', () {
    for (final m in spends) {
      final (p, tx) = rebuild(m);
      expect(
        tx.serializeHex(),
        m.raw,
        reason:
            '${m.kind}: the rebuilt transaction is not the one the node '
            'mined',
      );
      expect(tx.txid(), m.txid, reason: '${m.kind}: txid');
      final script = tx.inputs[0].witness[tx.inputs[0].witness.length - 2];
      expect(
        V6Params.parseScript(script),
        p,
        reason: '${m.kind}: the mined witnessScript parses to the parameters',
      );
      expect(
        () => verifySpend(tx, p, m.fundedValue, verifier),
        returnsNormally,
        reason: '${m.kind}: verifySpend refuses a spend the node mined',
      );
      // The value is part of what was signed: the same spend of an output
      // worth one shor more does not verify.
      tx.inputs[0].value++;
      expect(
        () => verifySpend(tx, p, m.fundedValue + 1, verifier),
        throwsKind(SwapErrorKind.txSignature),
        reason: '${m.kind}: with another value',
      );
    }
  });

  // Against each mined vector, a signer that gives the vector's key and its
  // recorded signature yields, through the builder, a spend that differs
  // from the mined one in the output value only: the claim's lock height,
  // 110, and the refund's, 130, hold the fee at 1,675,000 and 1,667,000
  // shors at the recommended rate, and the vectors paid 1,398,000 and
  // 1,390,000. The recorded signature was made over the mined value, so
  // under the host library the rebuilt spend does not verify and the
  // builder returns nothing.
  test('the builder makes each mined spend again but for the output value', () {
    for (final (m, fee, vsize) in [
      (spends[0], 1675000, 1674),
      (spends[1], 1667000, 1666),
    ]) {
      final (p, mined) = rebuild(m);
      final key = m.witness[1];
      final signerAddress = encodeBech32m('sq', 1, sha256Of(key));
      final payTo = encodeBech32m('sq', 1, m.outputScript.sublist(2));
      expect(
        scriptFor(payTo),
        m.outputScript,
        reason: "${m.kind}: the vector's destination",
      );
      final funded = Utxo(
        txid: m.fundedTxid,
        vout: m.fundedVout,
        value: m.fundedValue,
      );
      SoqTransaction build(Verifier v) => m.kind == 'claim'
          ? buildClaim(
              params: p,
              funded: funded,
              preimage: m.witness[2],
              payToAddress: payTo,
              feeRateShorsPerVB: recommendedFeeRate,
              signer: VectorSigner(m),
              signerAddress: signerAddress,
              verifier: v,
            )
          : buildRefund(
              params: p,
              funded: funded,
              payToAddress: payTo,
              feeRateShorsPerVB: recommendedFeeRate,
              signer: VectorSigner(m),
              signerAddress: signerAddress,
              verifier: v,
            );

      final built = build(const AcceptingVerifier());
      expect(built.version, mined.version, reason: '${m.kind}: version');
      expect(built.lockTime, mined.lockTime, reason: '${m.kind}: lock time');
      expect(built.inputs, hasLength(1));
      expect(built.outputs, hasLength(1));
      final (bi, mi) = (built.inputs[0], mined.inputs[0]);
      expect(bi.txid, mi.txid, reason: '${m.kind}: the outpoint');
      expect(bi.vout, mi.vout);
      expect(bi.sequence, mi.sequence, reason: '${m.kind}: the sequence');
      expect(bi.witness, hasLength(mi.witness.length));
      for (var i = 0; i < mi.witness.length; i++) {
        expect(
          bi.witness[i],
          mi.witness[i],
          reason: '${m.kind}: witness item $i',
        );
      }
      expect(
        built.outputs[0].scriptPubKey,
        mined.outputs[0].scriptPubKey,
        reason: '${m.kind}: the output script',
      );
      expect(
        built.outputs[0].value,
        m.fundedValue - fee,
        reason: '${m.kind}: the output value under the fee rule of task 5',
      );
      expect(
        built.outputs[0].value,
        isNot(m.outputValue),
        reason: '${m.kind}: the vector paid the old fee',
      );
      expect(
        built.txid(),
        isNot(m.txid),
        reason: '${m.kind}: the value is in the id',
      );
      // The sizes a regtest node gave the largest relayed form of each.
      expect(
        largestRelayedForm(mined).vsize(),
        vsize,
        reason: '${m.kind}: the largest relayed form of the mined spend',
      );
      expect(
        pricedVSize(mined) * recommendedFeeRate,
        fee,
        reason: '${m.kind}: the fee of the mined spend under the rule',
      );

      // Under the host library, the recorded signature does not cover the
      // rebuilt spend and nothing is returned.
      expect(
        () => build(verifier),
        throwsKind(SwapErrorKind.txSignature),
        reason: '${m.kind}: the recorded signature over the rebuilt spend',
      );
    }
  });
}
