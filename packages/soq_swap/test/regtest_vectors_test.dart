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
// since signing is randomised.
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
}
