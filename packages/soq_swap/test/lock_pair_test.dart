// htlc/lock_pair_test.go at SDK 6f003755e: the role a funding states, and
// the lock pair fundContract checks for a party that funds second. The
// initiator's lock is read at the bench's clock and the pair is checked at
// it, so the time between the two is what a test moves the clock by.
import 'package:soq_swap/lockpair.dart';
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';

void main() {
  // fundContract states the party's role: first, or second against the
  // initiator's lock. Neither or both is refused before the node is asked.
  test('TestFundRequiresTheRole', () async {
    for (final MapEntry(key: name, value: edit) in {
      'neither': (Bench b, Funding f) => f.copyWith(first: false),
      'both': (Bench b, Funding f) =>
          f.copyWith(initiator: litecoinLock(b, 1000)),
    }.entries) {
      final b = await Bench.create();
      final f = edit(b, benchFunding(b));
      final terms = b.terms.copyWith(
        params: b.terms.params.copyWith(lockHeight: testTip + 1),
      );
      final e = await refusal(
        fundContract(
          b.node,
          b.party(b.payer),
          terms,
          f,
          b.keep,
          now: () => b.clock,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.role) && b.node.calls == 0,
        isTrue,
        reason:
            '$name: got $e after ${b.node.calls} chain reads, want role '
            'before the node is asked',
      );
      b.quiet(name);
    }
  });

  // A second funder's SOQ lock 600 blocks ahead against the initiator's
  // Litecoin lock 200 blocks ahead, about 500 minutes, ends after it: the
  // initiator could claim it late and refund its own. fundContract refuses
  // before the signer is asked. The SOQ side needs (600 + 10) * 90 + 3,600
  // = 58,500 seconds, and a Litecoin lock x blocks ahead gives
  // (x - 18) * 120: 506 blocks pass and 505 do not.
  test('TestFundSecondRefusesALockThatEndsAfterTheInitiators', () async {
    for (final (left, want) in [
      (200, SwapErrorKind.pair),
      (505, SwapErrorKind.pair),
      (506, null),
    ]) {
      final b = await Bench.create();
      final f = benchFunding(
        b,
      ).copyWith(first: false, initiator: litecoinLock(b, left));
      final terms = b.terms.copyWith(
        params: b.terms.params.copyWith(lockHeight: testTip + 600),
      );
      final fund = fundContract(
        b.node,
        b.party(b.payer),
        terms,
        f,
        b.keep,
        now: () => b.clock,
      );
      if (want == null) {
        await fund;
        expect(
          b.node.sent,
          hasLength(1),
          reason: 'Litecoin $left blocks: want the funding sent',
        );
        continue;
      }
      final e = await refusal(fund);
      expect(
        e.isKind(want),
        isTrue,
        reason: 'Litecoin $left blocks: got $e, want $want',
      );
      // Not in the Go test: the lock pair's own refusal is inside.
      expect(e.cause, isA<LockPairException>());
      b.quiet('a refused pair');
    }
  });

  // The record is not bounded in time, so the pair is checked again after
  // it. The pair at 506 Litecoin blocks has 60 seconds to spare; a record
  // that takes two minutes, shown by moving the clock on, leaves the signed
  // funding unsent beside pair.
  test('TestFundSecondChecksThePairAgainAfterTheRecord', () async {
    final b = await Bench.create();
    final f = benchFunding(
      b,
    ).copyWith(first: false, initiator: litecoinLock(b, 506));
    final terms = b.terms.copyWith(
      params: b.terms.params.copyWith(lockHeight: testTip + 600),
    );
    void slow(String txid, String rawHex) {
      b.clock = b.clock.add(const Duration(minutes: 2));
      b.keep(txid, rawHex);
    }

    final e = await refusal(
      fundContract(
        b.node,
        b.party(b.payer),
        terms,
        f,
        slow,
        now: () => b.clock,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.pair) &&
          e.transaction != null &&
          b.record.length == 1 &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'got $e with ${b.record.length} records and ${b.node.sent.length} '
          'sent, want pair beside the recorded funding and nothing sent',
    );
  });
}
