// htlc/public_secret_test.go:276 at SDK 6f003755e: the replacement floor
// against the node's rule.
import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart';
import 'package:test/test.dart';

import 'support/bench.dart';

MempoolEntry _entry(int size, int modifiedFee, int descendantFees) =>
    MempoolEntry(
      size: size,
      fee: 0,
      modifiedFee: modifiedFee,
      descendantCount: 0,
      descendantSize: 0,
      descendantFees: descendantFees,
    );

void main() {
  // replacementFloor against the node's rule: at the floor a spend priced
  // at priced virtual bytes and sent at own replaces the waiting one, and
  // one shor a vB below it fails floorRule. A waiting rate past
  // bulkFeeRate and a size below one give a floor every ceiling refuses.
  test('TestTheReplacementFloorIsTheLeastRateTheNodeTakes', () {
    for (final (name, waiting, priced, own) in [
      (
        'a refund at 1,000 held at its size',
        _entry(1389, 1667000, 1667000),
        1676,
        1397,
      ),
      (
        'the same held in its largest form',
        _entry(1666, 1667000, 1667000),
        1676,
        1397,
      ),
      (
        'a refund with a child that pays',
        _entry(1389, 1667000, 3000000),
        1676,
        1397,
      ),
      ('a refund at 500,000', _entry(1389, 833500000, 833500000), 1676, 1397),
      ('a refund over a refund', _entry(1389, 1667000, 1667000), 1667, 1389),
      (
        'a refund lowered by a delta below zero',
        _entry(1389, -5000, -5000),
        1667,
        1389,
      ),
      // Not in the Go test: a waiting rate of exactly 500,000, replaced by a
      // spend priced and sent at one size. Only the strictly higher rate
      // sets the floor here: 500,000 itself is the waiting spend's rate,
      // which the node refuses.
      (
        'a refund at 500,000 replaced at one size',
        _entry(1389, 694500000, 694500000),
        1397,
        1397,
      ),
    ]) {
      final floor = replacementFloor(
        waiting.descendantFees,
        waiting.modifiedFee,
        waiting.size,
        priced,
        own,
      );
      expect(
        nodeTakesReplacement(floor * priced, own, waiting),
        isTrue,
        reason:
            '$name: at the floor, $floor shors a vB, the node keeps the '
            'waiting spend',
      );
      if (floor > 1) {
        expect(
          floorRule((floor - 1) * priced, priced, own, waiting),
          isFalse,
          reason:
              '$name: one shor a vB below the floor, ${floor - 1}, the node '
              'takes the spend',
        );
      }
    }
    for (final (name, conflicting, fee, size, priced) in [
      ('a waiting rate past bulkFeeRate', 2000000000, 2000000000, 1389, 1676),
      ('fees past maxMoney', maxMoney + 1, 1000, 1389, 1676),
      ('a size of zero', 1000, 1000, 0, 1676),
    ]) {
      expect(
        replacementFloor(conflicting, fee, size, priced, 1397),
        maxInt64,
        reason: '$name: the floor',
      );
    }
  });
}
