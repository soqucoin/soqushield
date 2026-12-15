// htlc/fee_rate_test.go at SDK 6f003755e: the rate a step pays when it is
// asked at none, and the two ceilings of a spend of the contract.
import 'dart:math' show min;

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/matchers.dart';
import 'support/world.dart';

/// What [inputs] hold above the outputs of [t], its fee.
int paidBy(List<Utxo> inputs, SoqTransaction t) {
  var paid = 0;
  for (final u in inputs) {
    paid += u.value;
  }
  for (final o in t.outputs) {
    paid -= o.value;
  }
  return paid;
}

void main() {
  // A claim or a refund asked at no rate pays the rate the node's estimate
  // gives at the time it is sent, never below recommendedFeeRate. A lane
  // bid one step above the fixed default rate holds a claim at that rate
  // out of a default producer's blocks; the estimate prices that lane.
  test('TestASpendAskedAtNoRatePaysTheNodesEstimate', () async {
    for (final (name, estimate, want) in [
      (
        'an estimate above the floor',
        const FeeEstimate(rate: 1010, nodeRate: 1010, blocks: 2),
        1010,
      ),
      (
        'an estimate of a full lane',
        const FeeEstimate(rate: 25000, nodeRate: 25000, blocks: 2),
        25000,
      ),
      (
        'an estimate below the floor',
        const FeeEstimate(
          rate: recommendedFeeRate,
          nodeRate: 400,
          blocks: 2,
          clamped: true,
        ),
        recommendedFeeRate,
      ),
      (
        'no estimate',
        const FeeEstimate(rate: recommendedFeeRate, fallback: true),
        recommendedFeeRate,
      ),
    ]) {
      var b = await Bench.create();
      b.node.estimate = estimate;
      final claim = await claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address),
        1,
        b.keep,
        fees: b.node,
      );
      expect(
        testFundedValue - claim.outputs[0].value,
        largestForm(claim).estimateFee(want),
        reason: '$name: the claim pays at $want shors a vB',
      );

      b = await Bench.create();
      b.node.estimate = estimate;
      b.at(testLockHeight);
      final refund = await refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        SwapSpend(payToAddress: b.payer.address),
        b.keep,
        fees: b.node,
      );
      expect(
        testFundedValue - refund.outputs[0].value,
        largestForm(refund).estimateFee(want),
        reason: '$name: the refund pays at $want shors a vB',
      );

      b = await Bench.create();
      b.node.estimate = estimate;
      final f = benchFunding(b).copyWith(feeRate: 0);
      final funding = await fundContract(
        b.node,
        b.party(b.payer),
        b.terms,
        f,
        b.keep,
        fees: b.node,
      );
      expect(
        paidBy(f.inputs, funding.transaction),
        funding.transaction.estimateFee(want),
        reason: '$name: the funding pays at $want shors a vB',
      );
    }
  });

  // The two ceilings. Without bulk a claim and a refund keep the limits of
  // package tx, and an estimate above them is held to
  // maxFeeRateShorsPerVB. With bulk they may pay up to bulkFeeRate: a claim
  // of a lock height from 32,768 is 1,676 virtual bytes with the margin in
  // its largest relayed form, so it pays at most 16.76 SOQ, and a refund
  // 16.67 SOQ.
  test('TestSwapSpendsMayPayTheBulkRateOnlyWhenAsked', () async {
    const value = 20 * shorsPerSoq;
    const maxRate = 100000; // tx.MaxFeeRateShorsPerVB
    expect(defaultFeeLimits.maxFeeRateShorsPerVB, maxRate);
    // The claim's bench, and the claim or the refusal.
    Future<(Bench, SoqTransaction?, SwapException?)> claim(
      int rate,
      bool bulk,
      int estimate,
    ) async {
      final b = await Bench.create();
      editOut(b, (o) => o.copyWith(value: value));
      b.node.estimate = FeeEstimate(
        nodeRate: estimate,
        rate: min(estimate, maxRate),
        blocks: 2,
      );
      try {
        final tr = await claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: rate, bulk: bulk),
          1,
          b.keep,
          fees: b.node,
        );
        return (b, tr, null);
      } on SwapException catch (e) {
        return (b, null, e);
      }
    }

    Future<SoqTransaction> refund(int rate, bool bulk) async {
      final b = await Bench.create();
      editOut(b, (o) => o.copyWith(value: value));
      b.at(testLockHeight);
      return refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        SwapSpend(payToAddress: b.payer.address, feeRate: rate, bulk: bulk),
        b.keep,
        fees: b.node,
      );
    }

    int fee(SoqTransaction t) => value - t.outputs[0].value;

    final (atBulk, bulkClaim, bulkErr) = await claim(bulkFeeRate, true, 0);
    expect(
      bulkClaim == null ? bulkErr : fee(bulkClaim),
      1676000000,
      reason: 'a claim at bulkFeeRate with bulk',
    );
    expect(
      atBulk.node.targets,
      isEmpty,
      reason: 'a claim at a rate given asks the node for no estimate',
    );
    expect(
      fee(await refund(bulkFeeRate, true)),
      1667000000,
      reason: 'a refund at bulkFeeRate with bulk',
    );
    for (final (name, rate, bulk) in [
      ('one shor a vB above bulkFeeRate with bulk', bulkFeeRate + 1, true),
      (
        'one shor a vB above maxFeeRateShorsPerVB without bulk',
        maxRate + 1,
        false,
      ),
    ]) {
      final (b, _, e) = await claim(rate, bulk, 0);
      expect(
        e != null && e.isKind(SwapErrorKind.txFeeTooHigh),
        isTrue,
        reason: 'a claim at $name: got $e, want txFeeTooHigh',
      );
      b.quiet('a claim above its ceiling');
      await expectLater(
        refund(rate, bulk),
        throwsKind(SwapErrorKind.txFeeTooHigh),
        reason: 'a refund at $name',
      );
    }

    // An estimate is held to the ceiling in force.
    for (final (name, estimate, want, bulk) in [
      (
        'an estimate above maxFeeRateShorsPerVB without bulk',
        300000,
        maxRate,
        false,
      ),
      ('the same estimate with bulk', 300000, 300000, true),
      (
        'an estimate above bulkFeeRate with bulk',
        5 * bulkFeeRate,
        bulkFeeRate,
        true,
      ),
    ]) {
      final (b, tr, e) = await claim(0, bulk, estimate);
      if (tr == null) fail('$name: $e');
      expect(
        fee(tr),
        largestForm(tr).estimateFee(want),
        reason: '$name: the claim pays at $want shors a vB',
      );
      expect(b.node.targets, [
        2,
      ], reason: '$name: one estimate asked, at 2 blocks');
    }

    // Not in the Go test: claimPublicSecret and refundContract hold the
    // estimate to the ceiling of their own bulk flag, as claimContract does.
    for (final (name, bulk, want) in [
      ('without bulk', false, maxRate),
      ('with bulk', true, 300000),
    ]) {
      var b = await Bench.create();
      editOut(b, (o) => o.copyWith(value: value));
      b.at(testLockHeight + 1);
      b.node.estimate = FeeEstimate(nodeRate: 300000, rate: maxRate, blocks: 2);
      final tr = await claimPublicSecret(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, bulk: bulk),
        b.keep,
        fees: b.node,
      );
      expect(
        fee(tr),
        largestForm(tr).estimateFee(want),
        reason:
            'claimPublicSecret at an estimate of 300,000 $name: want $want '
            'shors a vB',
      );

      b = await Bench.create();
      editOut(b, (o) => o.copyWith(value: value));
      b.at(testLockHeight);
      b.node.estimate = FeeEstimate(nodeRate: 300000, rate: maxRate, blocks: 2);
      final refunded = await refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        SwapSpend(payToAddress: b.payer.address, bulk: bulk),
        b.keep,
        fees: b.node,
      );
      expect(
        fee(refunded),
        largestForm(refunded).estimateFee(want),
        reason:
            'refundContract at an estimate of 300,000 $name: want $want '
            'shors a vB',
      );
    }

    // The estimate's error is the step's, before anything is signed.
    final b = await Bench.create();
    b.node.estimateErr = const SwapException(
      SwapErrorKind.transient,
      'no estimate',
    );
    await expectLater(
      claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address),
        1,
        b.keep,
        fees: b.node,
      ),
      throwsKind(SwapErrorKind.transient),
      reason: "a claim whose estimate fails: the node's error",
    );
    b.quiet('a claim whose estimate fails');
  });

  // Payments, the funding and the exported builders keep the limits of
  // package tx: none takes bulkFeeRate, and fundContract holds an estimate
  // to them.
  test('TestEveryOtherBuilderKeepsThePackageCaps', () async {
    final b = await Bench.create();
    final above = defaultFeeLimits.maxFeeRateShorsPerVB + 1;
    final f = benchFunding(b);
    expect(
      () => buildSendTransaction(
        f.inputs,
        paymentOf(b.payee),
        testFundedValue,
        paymentOf(b.payer),
        above,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a payment above maxFeeRateShorsPerVB',
    );
    expect(
      () =>
          buildFunding(b.p, f.inputs, testFundedValue, b.payer.address, above),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a funding above maxFeeRateShorsPerVB',
    );
    expect(
      () => buildClaim(
        params: b.p,
        funded: b.funded,
        preimage: b.preimage,
        payToAddress: b.payee.address,
        feeRateShorsPerVB: above,
        signer: b.m,
        signerAddress: b.payee.address,
        verifier: b.verifier,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'buildClaim above maxFeeRateShorsPerVB',
    );
    expect(
      () => buildRefund(
        params: b.p,
        funded: b.funded,
        payToAddress: b.payer.address,
        feeRateShorsPerVB: above,
        signer: b.m,
        signerAddress: b.payer.address,
        verifier: b.verifier,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'buildRefund above maxFeeRateShorsPerVB',
    );

    b.node.estimate = FeeEstimate(
      nodeRate: 300000,
      rate: defaultFeeLimits.maxFeeRateShorsPerVB,
      clamped: true,
      blocks: 2,
    );
    final atEstimate = f.copyWith(feeRate: 0);
    final funding = await fundContract(
      b.node,
      b.party(b.payer),
      b.terms,
      atEstimate,
      b.keep,
      fees: b.node,
    );
    final paid = paidBy(atEstimate.inputs, funding.transaction);
    expect(
      paid <= defaultFeeLimits.maxFeeShors &&
          paid ==
              funding.transaction.estimateFee(
                defaultFeeLimits.maxFeeRateShorsPerVB,
              ),
      isTrue,
      reason:
          'a funding at an estimate of 300,000 pays $paid, want '
          '${funding.transaction.estimateFee(defaultFeeLimits.maxFeeRateShorsPerVB)} '
          'at maxFeeRateShorsPerVB',
    );

    // Not in the Go test: limits the caller raises reach the builder of the
    // funding as well as the rate step, so a rate above the package's
    // ceiling and within the raised one is paid.
    const raised = FeeLimits(
      maxFeeShors: 100 * shorsPerSoq,
      maxFeeRateShorsPerVB: 2000000,
    );
    final c = await Bench.create();
    final atRaised = benchFunding(c).copyWith(feeRate: 200000);
    final paidRaised = await fundContract(
      c.node,
      c.party(c.payer),
      c.terms,
      atRaised,
      c.keep,
      limits: raised,
      fees: c.node,
    );
    expect(
      paidBy(atRaised.inputs, paidRaised.transaction),
      paidRaised.transaction.estimateFee(200000),
      reason: 'a funding at 200,000 under raised limits pays that rate',
    );
    expect(
      c.node.sent,
      hasLength(1),
      reason: 'a funding under raised limits is sent',
    );
  });
}
