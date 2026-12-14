// htlc/audit_lock_test.go at SDK 6f003755e: the blocks auditFunding is
// asked to leave before the lock height.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/world.dart';

void main() {
  // auditFunding of a funding at the depth when the node's tip has reached
  // the contract's lock height. From that tip on the funder's refund is
  // final in the next block, and the party that audits is about to lock
  // its own coin, or to claim, on the answer. Asked for 0 blocks before the
  // lock height, or fewer, it refuses with lockTooNear before the node is
  // asked.
  test('TestAuditRefusesToBeAskedForNoBlocksBeforeTheLockHeight', () async {
    for (final blocksToLock in [0, -1]) {
      final b = await Bench.create();
      b.at(testLockHeight);
      final e = await refusal(
        auditFunding(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          blocksToLock,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.lockTooNear) && b.node.calls == 0,
        isTrue,
        reason:
            '$blocksToLock blocks asked at a tip equal to the lock height: '
            'got $e after ${b.node.calls} node calls, want lockTooNear '
            'before the node',
      );
    }
  });

  // auditFunding keeps the blocks it is asked for before the lock height:
  // one block asked passes one block below it and is refused at it.
  test('TestAuditKeepsOneBlockAskedBeforeTheLockHeight', () async {
    for (final (tip, want) in [
      (testLockHeight - 1, null),
      (testLockHeight, SwapErrorKind.lockTooNear),
      (testLockHeight + 1, SwapErrorKind.lockTooNear),
    ]) {
      final b = await Bench.create();
      b.at(tip);
      final audit = auditFunding(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        1,
      );
      final reason = 'one block asked at tip $tip, lock height $testLockHeight';
      if (want == null) {
        await audit;
      } else {
        final e = await refusal(audit);
        expect(e.isKind(want), isTrue, reason: '$reason: got $e, want $want');
      }
    }
  });
}
