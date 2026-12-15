// The fee source of the swap guide's task 7: the interface the rate of a
// step is read through, and its stub. No Go test has this form. Go reads
// the estimate from the node (htlc/node.go:117-136 at SDK 6f003755e), and
// htlc/fee_rate_test.go, ported in fee_rate_test.dart, holds the rule with
// the node as the source. These hold what the port adds: the source is a
// thing apart from the node, no answer of one lowers a step below the
// floor of the rule, and the stub pays that floor.
import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart' show minInt64, stepFeeRate;
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/matchers.dart';
import 'support/world.dart';

/// A source that answers [answer], or throws [error], and keeps the targets
/// it was asked.
final class RecordingSource implements FeeSource {
  RecordingSource(this.answer, {this.error});

  final FeeEstimate answer;
  final Object? error;
  final List<int> targets = [];

  @override
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget) async {
    targets.add(confTarget);
    if (error != null) throw error!;
    return answer;
  }
}

/// The rate a waiting claim of [underPaid] pays: half the floor of the
/// rule, so a raise at that floor has something to add.
const int underPaid = recommendedFeeRate ~/ 2;

/// One call that prices a transaction, run on the bench [b] with [fees]
/// at the rate [given], zero for none: the fee the transaction pays and
/// the virtual bytes that fee is for.
typedef Step =
    Future<({int fee, int size})> Function(Bench b, FeeSource fees, int given);

/// What the node of a bench answers when it is asked for an estimate
/// itself: fifty times the floor of the rule. No call here passes the node
/// as its fee source, so no fee here is this rate.
const FeeEstimate nodeOwnEstimate = FeeEstimate(
  rate: 50 * recommendedFeeRate,
  nodeRate: 50 * recommendedFeeRate,
  blocks: estimateTarget,
);

/// A bench whose node holds [nodeOwnEstimate].
Future<Bench> _bench() async {
  final b = await Bench.create();
  b.node.estimate = nodeOwnEstimate;
  return b;
}

/// The five calls that take a fee source, by name.
final Map<String, Step> steps = {
  'fundContract': (b, fees, given) async {
    final f = benchFunding(b).copyWith(feeRate: given);
    final funded = await fundContract(
      b.node,
      b.party(b.payer),
      b.terms,
      f,
      b.keep,
      fees: fees,
    );
    final t = funded.transaction;
    var paid = 0;
    for (final u in f.inputs) {
      paid += u.value;
    }
    for (final o in t.outputs) {
      paid -= o.value;
    }
    return (fee: paid, size: t.vsize() + feeMarginVBytes);
  },
  'claimContract': (b, fees, given) async {
    final t = await claimContract(
      b.node,
      b.party(b.payee),
      b.terms,
      b.funded.txid,
      b.funded.vout,
      b.preimage,
      SwapSpend(payToAddress: b.payee.address, feeRate: given),
      1,
      b.keep,
      fees: fees,
    );
    return (fee: testFundedValue - t.outputs[0].value, size: pricedVSize(t));
  },
  'claimPublicSecret': (b, fees, given) async {
    b.at(testLockHeight + 1);
    final t = await claimPublicSecret(
      b.node,
      b.party(b.payee),
      b.terms,
      b.funded.txid,
      b.funded.vout,
      b.preimage,
      SwapSpend(payToAddress: b.payee.address, feeRate: given),
      b.keep,
      fees: fees,
    );
    return (fee: testFundedValue - t.outputs[0].value, size: pricedVSize(t));
  },
  'refundContract': (b, fees, given) async {
    b.at(testLockHeight);
    final t = await refundContract(
      b.node,
      b.party(b.payer),
      b.p,
      b.funded.txid,
      b.funded.vout,
      SwapSpend(payToAddress: b.payer.address, feeRate: given),
      b.keep,
      fees: fees,
    );
    return (fee: testFundedValue - t.outputs[0].value, size: pricedVSize(t));
  },
  // A claim that waits at half the floor, raised by a child: the two pay
  // the rate together, so the fee is the claim's and the child's.
  'raiseSpend': (b, fees, given) async {
    final claim = buildClaim(
      params: b.p,
      funded: b.funded,
      preimage: b.preimage,
      payToAddress: b.payee.address,
      feeRateShorsPerVB: underPaid,
      signer: b.m,
      signerAddress: b.payee.address,
      verifier: b.verifier,
    );
    final paid = testFundedValue - claim.outputs[0].value;
    b.waiting(claim, paid);
    final child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(feeRate: given),
      b.keep,
      fees: fees,
    );
    return (
      fee: paid + claim.outputs[0].value - child.outputs[0].value,
      size: pricedVSize(claim) + child.vsize() + feeMarginVBytes,
    );
  },
};

void main() {
  // The stub reads nothing: at every target it reports no estimate, as a
  // node that has none does, and the floor of the rule as the rate to
  // build with.
  test('TestTheStubReportsNoEstimateAndTheFloorOfTheRule', () async {
    const stub = FixedFeeSource();
    for (final target in [0, 1, estimateTarget, 6, 1008]) {
      final e = await stub.feeRateShorsPerVB(target);
      expect(
        (e.rate, e.nodeRate, e.blocks, e.fallback, e.clamped),
        (recommendedFeeRate, 0, 0, true, false),
        reason: 'the stub at a target of $target: $e',
      );
    }
    expect(recommendedFeeRate, 1000);
    for (final bulk in [false, true]) {
      expect(
        await stepFeeRate(stub, 0, bulk: bulk),
        1000,
        reason: 'a step at no rate under the stub, bulk $bulk',
      );
    }
  });

  // Under the stub every call that is asked at no rate pays 1,000 shors a
  // virtual byte for the size its fee is for: the figures the guide names
  // for a claim and a refund. The node's own answer takes no part: each
  // node here holds an estimate fifty times the floor and is asked for
  // none.
  test('TestEveryStepAtNoRatePaysTheFloorUnderTheStub', () async {
    for (final MapEntry(key: name, value: step) in steps.entries) {
      final b = await _bench();
      final (:fee, :size) = await step(b, const FixedFeeSource(), 0);
      expect(
        fee,
        recommendedFeeRate * size,
        reason: '$name under the stub pays $fee for $size virtual bytes',
      );
      expect(
        b.node.targets,
        isEmpty,
        reason: '$name asked the node for an estimate',
      );
    }
    final claim = await steps['claimContract']!(
      await _bench(),
      const FixedFeeSource(),
      0,
    );
    expect(claim.fee, testClaimFee);
    expect(claim.fee, 1676000);
    final refund = await steps['refundContract']!(
      await _bench(),
      const FixedFeeSource(),
      0,
    );
    expect(refund.fee, testRefundFee);
    expect(refund.fee, 1667000);

    // Below a lock height of 32,768 the script is a byte shorter.
    final b = await _bench();
    final low = b.p.copyWith(lockHeight: 32767);
    b.terms = b.terms.copyWith(params: low);
    editOut(
      b,
      (o) => o.copyWith(scriptPubKeyHex: bytesToHex(low.outputScript())),
    );
    final t = await claimContract(
      b.node,
      b.party(b.payee),
      b.terms,
      b.funded.txid,
      b.funded.vout,
      b.preimage,
      SwapSpend(payToAddress: b.payee.address),
      1,
      b.keep,
      fees: const FixedFeeSource(),
    );
    expect(testFundedValue - t.outputs[0].value, 1675000);
    expect(b.node.targets, isEmpty);
  });

  // The floor is the rule's, not the source's: whatever a source answers,
  // a step at no rate pays at least recommendedFeeRate. The app's fallback
  // with no estimate is the relay floor, 100 shors a virtual byte, where a
  // claim is relayed and not mined; a source that hands it on, as its
  // estimate or as the rate to build with, changes nothing. The rule reads
  // the node rate alone.
  test('TestNoAnswerOfASourceLowersAStepBelowTheFloor', () async {
    expect(minRelayFeeRate, 100);
    for (final (name, answer, want) in [
      (
        'the relay floor as the estimate',
        const FeeEstimate(rate: minRelayFeeRate, nodeRate: minRelayFeeRate),
        recommendedFeeRate,
      ),
      (
        'the relay floor as the rate of a fallback',
        const FeeEstimate(rate: minRelayFeeRate, fallback: true),
        recommendedFeeRate,
      ),
      ('an estimate of zero', const FeeEstimate(), recommendedFeeRate),
      (
        'an estimate below zero',
        const FeeEstimate(rate: -1, nodeRate: -1),
        recommendedFeeRate,
      ),
      (
        'the least int as the estimate',
        const FeeEstimate(rate: minInt64, nodeRate: minInt64),
        recommendedFeeRate,
      ),
      (
        'one shor a vB under the floor',
        const FeeEstimate(
          rate: recommendedFeeRate - 1,
          nodeRate: recommendedFeeRate - 1,
        ),
        recommendedFeeRate,
      ),
      (
        'a rate to build with above a fallback of no estimate',
        const FeeEstimate(rate: 50000, fallback: true),
        recommendedFeeRate,
      ),
      (
        'a rate to build with under an estimate above the floor',
        const FeeEstimate(rate: minRelayFeeRate, nodeRate: 1001),
        1001,
      ),
    ]) {
      final source = RecordingSource(answer);
      for (final bulk in [false, true]) {
        expect(
          await stepFeeRate(source, 0, bulk: bulk),
          want,
          reason: '$name, bulk $bulk',
        );
      }
      for (final MapEntry(key: call, value: step) in steps.entries) {
        final (:fee, :size) = await step(
          await _bench(),
          RecordingSource(answer),
          0,
        );
        expect(
          fee,
          want * size,
          reason: '$call at $name pays $fee for $size virtual bytes',
        );
      }
    }
  });

  // A source is asked once, for confirmation within two blocks, by a call
  // that is given no rate, and not at all by a call that names its rate.
  test('TestASourceIsAskedOnceAtTwoBlocksAndOnlyAtNoRate', () async {
    const estimate = FeeEstimate(rate: 3000, nodeRate: 3000, blocks: 2);
    expect(estimateTarget, 2);
    for (final MapEntry(key: name, value: step) in steps.entries) {
      final asked = RecordingSource(estimate);
      final atNone = await step(await _bench(), asked, 0);
      expect(asked.targets, [2], reason: '$name at no rate');
      expect(
        atNone.fee,
        3000 * atNone.size,
        reason: '$name at no rate pays the estimate',
      );

      final unasked = RecordingSource(estimate);
      final atRate = await step(await _bench(), unasked, 2000);
      expect(unasked.targets, isEmpty, reason: '$name at a rate of 2,000');
      expect(
        atRate.fee,
        2000 * atRate.size,
        reason: '$name at a rate of 2,000 pays it',
      );
    }
  });

  // What a source throws is the call's own failure, as it is, and it comes
  // before the signer is asked: nothing is signed, recorded or sent.
  test('TestWhatASourceThrowsPassesBeforeTheSignerIsAsked', () async {
    for (final error in <Object>[
      const SwapException(SwapErrorKind.transient, 'no estimate'),
      const FormatException('the reply is no estimate'),
      StateError('the source is closed'),
    ]) {
      for (final MapEntry(key: name, value: step) in steps.entries) {
        final b = await _bench();
        final source = RecordingSource(const FeeEstimate(), error: error);
        final thrown = await failureOf(step(b, source, 0));
        expect(
          identical(thrown, error),
          isTrue,
          reason: '$name: got $thrown, want what the source threw',
        );
        expect(source.targets, [estimateTarget], reason: name);
        b.quiet('$name under a fee source that throws');
      }
    }
  });
}
