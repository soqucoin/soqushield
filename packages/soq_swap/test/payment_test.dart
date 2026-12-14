// The payment builder's tests of package tx at SDK 6f003755e:
// tx/fees_test.go:104-180, tx/payment_floor_test.go:70-126 and the payment
// half of :175-207, tx/network_test.go:70-106, tx/lane_weight_test.go:83-97.
// The Go test of the fee limit sets the package variable tx.MaxFeeShors;
// here the limit is passed as FeeLimits.
import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart' show maxInt64;
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/payments.dart';

void main() {
  test('TestBuildSendFoldsSubFloorChangeIntoFee', () {
    final spk = scriptP2wpkh(hash32(0x02));
    // The fee of one input and two outputs at 1,000 shors/vB is
    // (1,073 + 1) x 1,000.
    const fee = 1074 * recommendedFeeRate;
    const amount = 1000000000;
    for (final change in [0, 100000, 279499, 279500, 999999]) {
      final tr = buildSendTransaction(
        [realUtxo(0x10, 0, amount + fee + change)],
        spk,
        amount,
        scriptP2wpkh(hash32(0x03)),
        recommendedFeeRate,
      );
      expect(
        tr.outputs,
        hasLength(1),
        reason: 'change $change: the change below the floor left to the fee',
      );
    }
    final tr = buildSendTransaction(
      [realUtxo(0x10, 0, amount + fee + 1000000)],
      spk,
      amount,
      scriptP2wpkh(hash32(0x03)),
      recommendedFeeRate,
    );
    expect(tr.outputs, hasLength(2), reason: 'change at the floor');
    expect(tr.outputs[1].value, 1000000, reason: 'change at the floor');
  });

  test('TestBuildSendRefusesBadAmounts', () {
    final input = [realUtxo(0x10, 0, 5000000000)];
    final spk = scriptP2wpkh(hash32(0x02));
    for (final amount in [0, -1, -5000000000, maxMoney + 1]) {
      expect(
        () => buildSendTransaction(input, spk, amount, spk, recommendedFeeRate),
        throwsKind(SwapErrorKind.txInvalidAmount),
        reason: 'amount $amount',
      );
    }
    // Input values are checked too, and their sum cannot wrap.
    expect(
      () => buildSendTransaction(
        [realUtxo(0x10, 0, -1)],
        spk,
        1000000000,
        spk,
        recommendedFeeRate,
      ),
      throwsKind(SwapErrorKind.txInvalidAmount),
      reason: 'a negative input',
    );
    expect(
      () => buildSendTransaction(
        [realUtxo(0x10, 0, maxMoney), realUtxo(0x10, 1, maxMoney)],
        spk,
        1000000000,
        spk,
        recommendedFeeRate,
      ),
      throwsKind(SwapErrorKind.txInputOverflow),
      reason: 'overflowing inputs',
    );
    expect(
      () =>
          buildSendTransaction(input, spk, 6000000000, spk, recommendedFeeRate),
      throwsKind(SwapErrorKind.txInsufficientFunds),
      reason: 'insufficient funds',
    );
  });

  test('TestBuildSendCapsFees', () {
    final spk = scriptP2wpkh(hash32(0x02));
    final input = [realUtxo(0x10, 0, 100 * shorsPerSoq)];
    // A fee-rate typo: 9,000,000 shors/vB would burn about 96 SOQ of a 100
    // SOQ input.
    expect(
      () => buildSendTransaction(input, spk, 1000000000, spk, 9000000),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a fee-rate typo',
    );
    expect(
      () => buildSendTransaction(input, spk, 1000000000, spk, 0),
      throwsA(isA<SwapException>()),
      reason: 'a fee rate of zero',
    );
    // Under the rate cap but over the absolute cap: the most inputs a
    // payment carries, at a high rate.
    final many = [
      for (var i = 0; i < maxInputsPerTx; i++) realUtxo(0x10, i, 1000000000),
    ];
    expect(
      () => buildSendTransaction(
        many,
        spk,
        1000000000,
        spk,
        defaultFeeLimits.maxFeeRateShorsPerVB,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a fee above maxFeeShors',
    );
    // The largest payout at the recommended rate is fine.
    final tr = buildSendTransaction(
      many,
      spk,
      1000000000,
      spk,
      recommendedFeeRate,
    );
    final fee =
        many.length * 1000000000 - tr.outputs[0].value - tr.outputs[1].value;
    expect(
      fee <= defaultFeeLimits.maxFeeShors,
      isTrue,
      reason: 'fee $fee: the cap the builder enforces',
    );
  });

  test('TestBuildSendHoldsThePayeeToThePaymentFloor', () {
    final input = [realUtxo(0x10, 0, 5000000000)];
    final payee = scriptP2wpkh(hash32(0x02));
    final change = scriptP2wpkh(hash32(0x03));
    final floor = minPaymentValue(payee);
    for (final amount in [dustThreshold, 500000, floor - 1]) {
      expect(
        () => buildSendTransaction(
          input,
          payee,
          amount,
          change,
          recommendedFeeRate,
        ),
        throwsKind(SwapErrorKind.txBelowDust),
        reason: 'a payee amount of $amount',
      );
    }
    final tr = buildSendTransaction(
      input,
      payee,
      floor,
      change,
      recommendedFeeRate,
    );
    expect(tr.outputs[0].value, floor, reason: 'the payee output');
    expect(tr.outputs[0].scriptPubKey, payee, reason: "the payee's script");
  });

  test('TestBuildSendFoldsARemainderBelowThePaymentFloor', () {
    const amount = 1000000000;
    const rate = recommendedFeeRate;
    final payee = scriptP2wpkh(hash32(0x02));
    final change = scriptP2wpkh(hash32(0x03));
    final probe = buildSendTransaction(
      [realUtxo(0x10, 0, 5000000000)],
      payee,
      amount,
      change,
      rate,
    );
    final sizeFee = probe.estimateFee(rate); // the two-output form
    final floor = minPaymentValue(change);

    for (final remainder in [dustThreshold, 500000, floor - 1]) {
      final input = [realUtxo(0x10, 0, amount + sizeFee + remainder)];
      final tr = buildSendTransaction(input, payee, amount, change, rate);
      expect(
        tr.outputs.length == 1 && tr.outputs[0].value == amount,
        isTrue,
        reason: "a remainder of $remainder: the payee's output alone",
      );
      expect(
        paid(input, tr),
        sizeFee + remainder,
        reason: 'a remainder of $remainder: the size fee and the remainder',
      );
    }

    final input = [realUtxo(0x10, 0, amount + sizeFee + floor)];
    final tr = buildSendTransaction(input, payee, amount, change, rate);
    expect(tr.outputs, hasLength(2), reason: 'a remainder at the floor');
    expect(tr.outputs[1].value, floor, reason: 'a remainder at the floor');
    expect(
      tr.outputs[1].scriptPubKey,
      change,
      reason: 'a remainder at the floor: the change script',
    );
    expect(
      paid(input, tr),
      sizeFee,
      reason: 'a remainder at the floor: the size fee',
    );
  });

  // The fee limits are checked on the fee by size, before the remainder
  // is known, so a remainder left to the fee takes the fee paid above
  // maxFeeShors by less than the floor of the change script, and a size fee
  // one shor above the limit is refused whatever the remainder.
  test('TestTheFeeLimitIsCheckedBeforeARemainderIsFolded', () {
    const amount = 1000000000;
    const rate = recommendedFeeRate;
    final payee = scriptP2wpkh(hash32(0x02));
    final change = scriptP2wpkh(hash32(0x03));
    final remainder = minPaymentValue(change) - 1;

    final probe = buildSendTransaction(
      [realUtxo(0x10, 0, 5000000000)],
      payee,
      amount,
      change,
      rate,
    );
    final sizeFee = probe.estimateFee(rate);
    final input = [realUtxo(0x10, 0, amount + sizeFee + remainder)];

    final atLimit = FeeLimits(maxFeeShors: sizeFee);
    final tr = buildSendTransaction(
      input,
      payee,
      amount,
      change,
      rate,
      limits: atLimit,
    );
    expect(tr.outputs, hasLength(1), reason: 'a size fee at maxFeeShors');
    expect(
      paid(input, tr),
      atLimit.maxFeeShors + remainder,
      reason: 'a size fee at maxFeeShors: maxFeeShors and the remainder',
    );
    expect(
      () => buildSendTransaction(
        input,
        payee,
        amount,
        change,
        rate,
        limits: FeeLimits(maxFeeShors: sizeFee - 1),
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a size fee one shor above maxFeeShors',
    );
  });

  // Mixing networks in one transaction is never legitimate. Building it
  // silently would spend against the wrong chain's script code.
  test('TestBuildRejectsMixedNetworks', () {
    final mainAddr = addrFor(SoqNetwork.mainnet.hrp, 0x11);
    final stageAddr = addrFor(SoqNetwork.stagenet.hrp, 0x22);
    final input = [
      Utxo(txid: displayTxId, vout: 0, value: 5000000000, address: mainAddr),
      Utxo(
        txid: 'ff${displayTxId.substring(2)}',
        vout: 1,
        value: 5000000000,
        address: stageAddr,
      ),
    ];
    expect(
      () => buildSendTransaction(
        input,
        scriptP2wpkh(hash32(0x33)),
        1000000000,
        scriptP2wpkh(hash32(0x44)),
        10,
      ),
      throwsA(
        isA<SwapException>()
            .having((e) => e.kind, 'kind', SwapErrorKind.txMixedNetworks)
            .having((e) => e.toString(), 'text', contains('mix networks')),
      ),
    );
  });

  // A prefix that is not one of the networks is refused even with a valid
  // checksum, otherwise a made-up prefix would be accepted.
  test('TestBuildRejectsUnknownNetworkPrefix', () {
    final bogus = encodeBech32m('evil', 1, hash32(0x55));
    final input = [
      Utxo(txid: displayTxId, vout: 0, value: 5000000000, address: bogus),
    ];
    expect(
      () => buildSendTransaction(
        input,
        scriptP2wpkh(hash32(0x66)),
        1000000000,
        scriptP2wpkh(hash32(0x77)),
        10,
      ),
      throwsA(
        isA<SwapException>().having(
          (e) => e.toString(),
          'text',
          contains('unknown network prefix'),
        ),
      ),
    );
  });

  // The selector stops at the most inputs a payment with change can carry
  // under the bound, so a selection it returns never reaches the refusal
  // above.
  test('TestTheSelectorsCapIsTheLaneBoundOfAPayment', () {
    final to = scriptP2wpkh(hash32(0x02));
    final change = scriptP2wpkh(hash32(0x03));
    final inputs = [
      for (var i = 0; i < maxInputsPerTx + 1; i++)
        realUtxo(0x10, i, 10 * shorsPerSoq),
    ];
    expect(
      () => buildSendTransaction(
        inputs.sublist(0, maxInputsPerTx),
        to,
        shorsPerSoq,
        change,
        recommendedFeeRate,
      ),
      returnsNormally,
      reason: 'utxo.MaxInputsPerTX inputs refused',
    );
    expect(
      () => buildSendTransaction(
        inputs,
        to,
        shorsPerSoq,
        change,
        recommendedFeeRate,
      ),
      throwsKind(SwapErrorKind.txTooHeavy),
      reason: 'utxo.MaxInputsPerTX + 1 inputs',
    );
  });

  // Not in the Go tests: under limits a caller raises to the end of the
  // range, a fee above what the inputs hold beyond the amount is refused
  // with txInsufficientFunds whatever its size, and below that the change
  // is the inputs less the amount and the fee.
  test('TestASendWhoseFeePassesItsInputsIsRefused', () {
    const most = FeeLimits(
      maxFeeShors: maxInt64,
      maxFeeRateShorsPerVB: maxInt64,
    );
    final spk = scriptP2wpkh(hash32(0x02));
    final change = scriptP2wpkh(hash32(0x03));
    const amount = 1000000000;
    // One input and two outputs are priced at 1,074 virtual bytes.
    const highest = maxInt64 ~/ 1074;
    for (final (rate, input) in [
      (highest, shorsPerSoq),
      (highest, amount),
      (highest, maxMoney),
      (5000, amount + 1074 * 5000 - 1),
    ]) {
      expect(
        () => buildSendTransaction(
          [realUtxo(0x10, 0, input)],
          spk,
          amount,
          change,
          rate,
          limits: most,
        ),
        throwsKind(SwapErrorKind.txInsufficientFunds),
        reason: 'an input of $input at $rate shors a vB',
      );
    }
    final tr = buildSendTransaction(
      [realUtxo(0x10, 0, amount + 1074 * 5000 + 2 * shorsPerSoq)],
      spk,
      amount,
      change,
      5000,
      limits: most,
    );
    expect(
      tr.outputs.length == 2 && tr.outputs[1].value == 2 * shorsPerSoq,
      isTrue,
      reason: 'the change of a send at 5,000 shors a vB',
    );
  });
}
