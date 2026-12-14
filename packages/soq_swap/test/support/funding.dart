// The helpers the node-call tests share beside the bench: bench.funding
// (htlc/node_test.go:217-224), litecoinLock (htlc/lock_pair_test.go:15-19),
// the Dart form of errors.Is on a refusal, and the edits of the fake node's
// replies that Go makes in place.
import 'package:soq_swap/lockpair.dart';
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'bench.dart';
import 'matchers.dart';
import 'world.dart';

/// bench.funding: the payer funds first from [Bench.fundingInputs], with
/// its change to itself, at testFeeRate.
Funding benchFunding(Bench b) => Funding(
  inputs: b.fundingInputs(),
  changeAddress: b.payer.address,
  feeRate: testFeeRate,
  first: true,
);

/// litecoinLock: an initiator's lock on Litecoin [left] blocks above that
/// chain's tip, read at the bench's clock. A call checks the pair at
/// `now: () => b.clock`, so the time since the read is what the test moves
/// the clock by.
SwapLock litecoinLock(Bench b, int left) => SwapLock(
  chain: LockChain.litecoin,
  lockHeight: 5000 + left,
  tip: 5000,
  readAt: b.clock,
);

/// What [call] throws, which must be a [SwapException]: Go's error beside
/// a zero result.
Future<SwapException> refusal(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! SwapException) fail('not a SwapException: $e');
  return e;
}

/// errors.Is: [want] is a kind, or an error value the test made.
bool isLike(SwapException e, Object want) =>
    want is SwapErrorKind ? e.isKind(want) : wraps(e, want);

/// Replaces the node's getblockchaininfo reply with [edit] of it.
void editInfo(Bench b, BlockchainInfo Function(BlockchainInfo i) edit) =>
    b.node.info = edit(b.node.info);

/// Replaces the node's gettxout reply with [edit] of it.
void editOut(Bench b, TxOut Function(TxOut out) edit) =>
    b.node.out = edit(b.node.out!);

/// Sets the activation height of the deployment [name].
void setHeight(Bench b, String name, int height) => editInfo(
  b,
  (i) => i.copyWith(activationHeights: {...i.activationHeights, name: height}),
);

/// The payment script of [who]: OP_1, the push of 32 bytes, the key hash.
List<int> paymentOf(Party who) => [0x51, 0x20, ...who.keyHash];
