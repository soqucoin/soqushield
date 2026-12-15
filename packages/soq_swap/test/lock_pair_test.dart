// htlc/lock_pair_test.go at SDK 6f003755e: the role a funding states, and
// the lock pair fundContract checks for a party that funds second. The
// initiator's lock is read at the bench's clock and the pair is checked at
// it, so the time between the two is what a test moves the clock by.
import 'dart:async';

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
          fees: b.node,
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
        fees: b.node,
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
        fees: b.node,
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

  // Not in the Go test, which checks the pair again at the tip read before
  // the signature: the chain is read again after the record, and the
  // activation, the margin and the pair are checked at its tip. A tip one
  // block lower, as a reorganisation during the record leaves it, puts the
  // SOQ lock 601 blocks ahead and needs 58,590 seconds against the 58,560
  // that 506 Litecoin blocks give. With the deployments one block deeper
  // the pair refuses; at the bench's heights the deployments are then less
  // than the depth below the tip. The signed funding comes back beside the
  // refusal and is not sent.
  test('TestFundSecondChecksThePairAtTheTipReadAfterTheRecord', () async {
    for (final (deeper, want) in [
      (true, SwapErrorKind.pair),
      (false, SwapErrorKind.notActive),
    ]) {
      final b = await Bench.create();
      if (deeper) b.heights((h) => h - 1);
      final f = benchFunding(
        b,
      ).copyWith(first: false, initiator: litecoinLock(b, 506));
      final terms = b.terms.copyWith(
        params: b.terms.params.copyWith(lockHeight: testTip + 600),
      );
      void reorganised(String txid, String rawHex) {
        b.at(testTip - 1);
        b.keep(txid, rawHex);
      }

      final e = await refusal(
        fundContract(
          b.node,
          b.party(b.payer),
          terms,
          f,
          reorganised,
          now: () => b.clock,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) &&
            e.transaction != null &&
            b.record.length == 1 &&
            b.node.sent.isEmpty,
        isTrue,
        reason:
            'deeper $deeper: got $e with ${b.record.length} records and '
            '${b.node.sent.length} sent, want $want beside the recorded '
            'funding and nothing sent',
      );
    }
  });

  // The margin is checked again at the tip read after the record: a block
  // that arrives during it leaves 599 blocks against a margin of 600, and
  // the funding comes back beside lockTooNear, not sent.
  test('TestFundSecondChecksTheMarginAtTheTipReadAfterTheRecord', () async {
    final b = await Bench.create();
    final f = benchFunding(
      b,
    ).copyWith(first: false, initiator: litecoinLock(b, 1000), lockMargin: 600);
    final terms = b.terms.copyWith(
      params: b.terms.params.copyWith(lockHeight: testTip + 600),
    );
    void aBlockArrives(String txid, String rawHex) {
      b.at(testTip + 1);
      b.keep(txid, rawHex);
    }

    final e = await refusal(
      fundContract(
        b.node,
        b.party(b.payer),
        terms,
        f,
        aBlockArrives,
        now: () => b.clock,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.lockTooNear) &&
          e.transaction != null &&
          b.node.sent.isEmpty,
      isTrue,
      reason: 'got $e with ${b.node.sent.length} sent, want lockTooNear',
    );

    // With no block during the record, 600 blocks meet the margin of 600.
    final c = await Bench.create();
    await fundContract(
      c.node,
      c.party(c.payer),
      terms,
      benchFunding(c).copyWith(
        first: false,
        initiator: litecoinLock(c, 1000),
        lockMargin: 600,
      ),
      c.keep,
      now: () => c.clock,
      fees: c.node,
    );
    expect(c.node.sent, hasLength(1), reason: 'the margin met: sent');
  });

  // A second read of the chain that fails after the record is no outcome
  // to send again: the funding was not sent and its checks did not run at
  // the new tip. It comes back beside transient, and unknownOutcome is
  // nowhere in the refusal, for an adapter's own exception and for an
  // adapter's unknownOutcome alike.
  test('TestFundSecondReadFailingAfterTheRecordIsNoOutcomeToSend', () async {
    for (final (name, failure) in <(String, Object)>[
      ('a timeout', TimeoutException('getblockchaininfo')),
      (
        "the adapter's unknownOutcome",
        const SwapException(SwapErrorKind.unknownOutcome, 'no reply'),
      ),
    ]) {
      final b = await Bench.create();
      final f = benchFunding(
        b,
      ).copyWith(first: false, initiator: litecoinLock(b, 1000));
      final terms = b.terms.copyWith(
        params: b.terms.params.copyWith(lockHeight: testTip + 600),
      );
      void failing(String txid, String rawHex) {
        b.node.infoErr = failure;
        b.keep(txid, rawHex);
      }

      final e = await refusal(
        fundContract(
          b.node,
          b.party(b.payer),
          terms,
          f,
          failing,
          now: () => b.clock,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.transient) &&
            !e.isKind(SwapErrorKind.unknownOutcome) &&
            e.transaction != null &&
            b.node.sent.isEmpty,
        isTrue,
        reason:
            '$name: got $e with ${b.node.sent.length} sent, want transient '
            'and no unknownOutcome beside the funding, nothing sent',
      );
    }
  });
}
