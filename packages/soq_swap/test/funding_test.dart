// htlc/node_test.go:338 at SDK 6f003755e: the unsigned funding of the
// contract.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/matchers.dart';
import 'support/world.dart';

void main() {
  test('TestBuildFundingPaysTheContractFirst', () async {
    final b = await Bench.create();
    final inputs = b.fundingInputs();
    final tr = buildFunding(
      b.p,
      inputs,
      testFundedValue,
      b.stranger.address,
      testFeeRate,
    );
    final contract = b.p.outputScript();
    expect(tr.outputs, hasLength(2), reason: 'the contract, then change');
    expect(
      tr.outputs[0].scriptPubKey,
      contract,
      reason: "output 0 is the contract's script",
    );
    expect(tr.outputs[0].value, testFundedValue, reason: 'output 0 value');
    expect(tr.outputs[1].scriptPubKey, [
      0x51,
      0x20,
      ...b.stranger.keyHash,
    ], reason: 'the payment script of the change address');
    final fee = inputs[0].value - tr.outputs[0].value - tr.outputs[1].value;
    expect(
      fee,
      tr.estimateFee(testFeeRate),
      reason: 'the fee at the rate asked',
    );
    expect(
      tr.inputs[0].witness,
      isEmpty,
      reason: 'buildFunding returned a signed input',
    );

    final contractAddress = b.p.address('sq');
    final zeroLock = b.p.copyWith(lockHeight: 0);
    final cases = <String, (V6Params, int, String, SwapErrorKind)>{
      'a lock height of zero': (
        zeroLock,
        testFundedValue,
        b.payer.address,
        SwapErrorKind.lockHeight,
      ),
      'change to a script-output address': (
        b.p,
        testFundedValue,
        contractAddress,
        SwapErrorKind.destination,
      ),
      'change on another network': (
        b.p,
        testFundedValue,
        b.elsewhere.address,
        SwapErrorKind.network,
      ),
      'an amount below the relay floor': (
        b.p,
        1,
        b.payer.address,
        SwapErrorKind.txBelowDust,
      ),
      'an amount the inputs do not hold': (
        b.p,
        2 * testFundedValue,
        b.payer.address,
        SwapErrorKind.txInsufficientFunds,
      ),
      "an amount above the node's range": (
        b.p,
        maxMoney + 1,
        b.payer.address,
        SwapErrorKind.txInvalidAmount,
      ),
      'an amount of zero': (
        b.p,
        0,
        b.payer.address,
        SwapErrorKind.txInvalidAmount,
      ),
      'a change address that is not a string': (
        b.p,
        testFundedValue,
        '',
        SwapErrorKind.destination,
      ),
    };
    cases.forEach((name, c) {
      final (p, amount, change, want) = c;
      expect(
        () => buildFunding(p, inputs, amount, change, testFeeRate),
        throwsKind(want),
        reason: name,
      );
    });
  });
}
