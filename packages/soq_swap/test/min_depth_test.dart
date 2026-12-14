// htlc/node_test.go:246 at SDK 6f003755e: the depth a swap waits for, by
// the party's two value lines.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';

void main() {
  test('TestMinDepthAtTheAmountLines', () {
    for (final (amount, line30, line120, want) in [
      (1, testLine30, testLine120, 30),
      (testLine30, testLine30, testLine120, 30),
      (testLine30 + 1, testLine30, testLine120, 120),
      (testLine120, testLine30, testLine120, 120),
      (testLine120 + 1, testLine30, testLine120, 288),
      (maxMoney, testLine30, testLine120, 288),
      (1, 0, 0, 288),
      (maxMoney, maxMoney, maxMoney, 30),
      (testLine30, testLine30, 0, 30),
      (testLine30 + 1, testLine30, 0, 288),
      (testLine30, 0, testLine30, 120),
      (testLine30 + 1, 0, testLine30, 288),
      (testLine30, testLine30, testLine30, 30),
      // Lines the terms refuse give 288 for every amount.
      (1, -1, testLine120, 288),
      (1, testLine30, -1, 288),
      (1, testLine120 + 1, testLine120, 288),
    ]) {
      expect(
        minDepth(amount, line30, line120),
        want,
        reason: 'minDepth($amount, $line30, $line120)',
      );
    }
  });
}
