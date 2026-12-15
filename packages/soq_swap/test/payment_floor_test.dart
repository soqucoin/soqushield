// htlc/payment_floor_test.go at SDK 6f003755e.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/world.dart';

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  // A claim and a refund have one output each, and both builders hold it to
  // minPaymentValue of its script, as the builders of package tx hold a
  // payee's output: a node asks softDustLimit more fee for an output below
  // that limit before it takes a transaction from a peer. They refuse
  // before the signer is asked: a claim that is signed and sent has shown
  // the secret. Each case stands at the floor and one shor below it, at
  // recommendedFeeRate, where a claim pays 1,676,000 shors and a refund
  // 1,667,000 at the lock height of the cases: the size of the largest form
  // a node relays and the margin.
  test('TestASpendHoldsItsOutputToThePaymentFloor', () {
    const rate = recommendedFeeRate;
    Utxo at(int v) => w.funded.copyWith(value: v);

    final cases = <(String, int, int, SoqTransaction Function(Utxo, Signer))>[
      (
        'claim',
        1676000,
        minPaymentValue(w.payee.paymentScript),
        (funded, s) => buildClaim(
          params: w.p,
          funded: funded,
          preimage: w.preimage,
          payToAddress: w.payee.address,
          feeRateShorsPerVB: rate,
          signer: s,
          signerAddress: w.payee.address,
          verifier: w.verifier,
        ),
      ),
      (
        'refund',
        1667000,
        minPaymentValue(w.payer.paymentScript),
        (funded, s) => buildRefund(
          params: w.p,
          funded: funded,
          payToAddress: w.payer.address,
          feeRateShorsPerVB: rate,
          signer: s,
          signerAddress: w.payer.address,
          verifier: w.verifier,
        ),
      ),
    ];
    for (final (name, fee, floor, build) in cases) {
      expect(floor, softDustLimit, reason: '$name: the floor of its output');
      for (final left in [dustThreshold, 500000, floor - 1]) {
        final s = CountingSigner(w.signer);
        expect(
          () => build(at(fee + left), s),
          throwsKind(SwapErrorKind.txBelowDust),
          reason: 'a $name that leaves $left',
        );
        expect(s.signs, 0, reason: 'a $name that leaves $left: signatures');
      }
      final tr = build(at(fee + floor), w.signer);
      expect(tr.outputs, hasLength(1), reason: '$name at the floor');
      expect(
        tr.outputs[0].value,
        floor,
        reason: 'a $name of its fee, $fee, and the floor: the output',
      );
    }
  });

  // The script holds the lock height as a number of one to four bytes, so
  // the size of a spend, and its fee, follow the lock height. The fee pays
  // for the largest form a node relays: from lock height 32,768 the claim's
  // is one virtual byte larger, and the refund's is the same at every lock
  // height. minAmount is the fee of the largest claim at minAmountFeeRate
  // and softDustLimit: a claim of minAmount builds at every lock height the
  // terms allow at that rate, and from lock height 32,768 it leaves exactly
  // the floor.
  test('TestTheFeeOfASpendFollowsTheLockHeight', () {
    const rate = recommendedFeeRate;
    // The value of minAmount today, which the test of the terms
    // (TestTermsRefuseAnAmountNoClaimCanSpend, htlc/node_test.go:1210) pins
    // as well.
    expect(minAmount, 4352000);
    expect(minAmountFeeRate, 2 * recommendedFeeRate);
    for (final (lock, claimFee, refundFee) in [
      (1, 1675000, 1667000),
      (127, 1675000, 1667000),
      (128, 1675000, 1667000),
      (32767, 1675000, 1667000),
      (32768, 1676000, 1667000),
      (8388607, 1676000, 1667000),
      (8388608, 1676000, 1667000),
      (maxLockHeight, 1676000, 1667000),
    ]) {
      final p = w.p.copyWith(lockHeight: lock);
      final claim = buildClaim(
        params: p,
        funded: w.funded,
        preimage: w.preimage,
        payToAddress: w.payee.address,
        feeRateShorsPerVB: rate,
        signer: w.signer,
        signerAddress: w.payee.address,
        verifier: w.verifier,
      );
      expect(
        w.funded.value - claim.outputs[0].value,
        claimFee,
        reason: 'lock height $lock: a claim pays',
      );
      final refund = buildRefund(
        params: p,
        funded: w.funded,
        payToAddress: w.payer.address,
        feeRateShorsPerVB: rate,
        signer: w.signer,
        signerAddress: w.payer.address,
        verifier: w.verifier,
      );
      expect(
        w.funded.value - refund.outputs[0].value,
        refundFee,
        reason: 'lock height $lock: a refund pays',
      );

      final least = w.funded.copyWith(value: minAmount);
      final top = claimFee * minAmountFeeRate ~/ rate;
      final tr = buildClaim(
        params: p,
        funded: least,
        preimage: w.preimage,
        payToAddress: w.payee.address,
        feeRateShorsPerVB: minAmountFeeRate,
        signer: w.signer,
        signerAddress: w.payee.address,
        verifier: w.verifier,
      );
      final left = tr.outputs[0].value;
      expect(
        left,
        minAmount - top,
        reason:
            'lock height $lock: a claim of minAmount at minAmountFeeRate, '
            'whose fee is $top, leaves',
      );
      if (lock >= 32768) {
        expect(
          left,
          softDustLimit,
          reason:
              'lock height $lock: a claim of minAmount leaves exactly '
              'softDustLimit from lock height 32,768',
        );
      }
      final leastRefund = buildRefund(
        params: p,
        funded: least,
        payToAddress: w.payer.address,
        feeRateShorsPerVB: rate,
        signer: w.signer,
        signerAddress: w.payer.address,
        verifier: w.verifier,
      );
      expect(
        leastRefund.outputs[0].value,
        minAmount - refundFee,
        reason: 'lock height $lock: a refund of minAmount',
      );
    }
  });
}
