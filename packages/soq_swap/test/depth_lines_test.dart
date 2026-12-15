// htlc/depth_lines_test.go at SDK 6f003755e: the confirmations a party
// waits for by its value lines, as auditFunding and claimContract hold them.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/world.dart';

void main() {
  // A party that names no value lines waits 288 confirmations for any
  // amount: the depth the node itself enforces (maxReorgDepth). A funding
  // below it is refused by auditFunding and by claimContract before
  // anything is signed, whatever the amount.
  test('TestTermsWithNoLinesWait288ConfirmationsForEveryAmount', () async {
    for (final amount in [
      minAmount,
      shorsPerSoq,
      100 * shorsPerSoq,
      5000 * shorsPerSoq,
    ]) {
      final b = await Bench.create();
      b.terms = SwapTerms(params: b.p, amount: amount);
      b.heights((_) => 0);
      editOut(
        b,
        (o) => o.copyWith(value: amount, confirmations: maxReorgDepth - 1),
      );
      var e = await refusal(
        auditFunding(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          1,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.shallow),
        isTrue,
        reason:
            'auditFunding of $amount shors at 287 confirmations with no '
            'lines: got $e, want shallow',
      );
      e = await refusal(
        claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
          1,
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.shallow),
        isTrue,
        reason:
            'claimContract of $amount shors at 287 confirmations with no '
            'lines: got $e, want shallow',
      );
      b.quiet('a claim below 288 confirmations');
    }
  });

  // An amount above the party's second line waits 288 confirmations, one
  // at or below a line waits that line's count, and lines the terms do not
  // take are refused before the node is asked.
  test('TestTermsWaitTheCountOfTheirValueLine', () async {
    // The last figure is the confirmations that pass; one fewer is refused.
    for (final (name, amount, line30, line120, depth) in [
      (
        'above the second line',
        testLine120 + 1,
        testLine30,
        testLine120,
        maxReorgDepth,
      ),
      ('above the only line', testLine30 + 1, testLine30, 0, maxReorgDepth),
      ('at the second line', testLine120, testLine30, testLine120, 120),
      ('at the first line', testLine30, testLine30, testLine120, 30),
    ]) {
      final b = await Bench.create();
      b.terms = SwapTerms(
        params: b.p,
        amount: amount,
        line30: line30,
        line120: line120,
      );
      b.heights((_) => 0);
      editOut(b, (o) => o.copyWith(value: amount, confirmations: depth - 1));
      Future<Funded> audit() => auditFunding(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        1,
      );
      var e = await refusal(audit());
      expect(
        e.isKind(SwapErrorKind.shallow),
        isTrue,
        reason:
            '$name: auditFunding at ${depth - 1} confirmations: got $e, '
            'want shallow',
      );
      editOut(b, (o) => o.copyWith(confirmations: depth));
      await audit();
      b.terms = b.terms.copyWith(depth: depth - 1);
      e = await refusal(audit());
      expect(
        e.isKind(SwapErrorKind.depth),
        isTrue,
        reason: '$name: a depth of ${depth - 1} asked: got $e, want depth',
      );
    }

    for (final MapEntry(key: name, value: (line30, line120)) in {
      'a negative first line': (-1, testLine120),
      'a negative second line': (testLine30, -1),
      'a first line above the second': (testLine120 + 1, testLine120),
      'a negative first line and no second': (-1, 0),
    }.entries) {
      final b = await Bench.create();
      b.terms = b.terms.copyWith(line30: line30, line120: line120);
      final e = await refusal(
        auditFunding(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          1,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.depth) && b.node.calls == 0,
        isTrue,
        reason:
            '$name: got $e after ${b.node.calls} calls to the node, want '
            'depth before the node is asked',
      );
    }
  });
}
