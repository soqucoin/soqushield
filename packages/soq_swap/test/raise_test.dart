// htlc/raise_test.go at SDK 6f003755e, and
// TestARaiseAtNoRatePaysTheBulkRateInTheLastBlocks of
// htlc/public_secret_test.go:361: the raise of a waiting claim by a child
// and of a waiting refund by a replacement, run against a node that
// answers from recorded values on the bench of test/support/bench.dart.
// TestClaimRefusesADestinationItsSignerCannotSpend (raise_test.go:623)
// calls the claim alone and is in claim_destination_test.dart. Where the Go
// tests generate a key afresh, these pay the address of a program no key
// of the fixture hashes to.
import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart' show maxInt64;
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/matchers.dart';
import 'support/world.dart';

/// What [call] throws, which must be a [SwapException]: Go's error beside
/// a nil transaction.
Future<SwapException> refused(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! SwapException) fail('not a SwapException: $e');
  return e;
}

/// A fee estimate of [rate] at a target of two blocks.
FeeEstimate estimateOf(int rate) =>
    FeeEstimate(nodeRate: rate, rate: rate, blocks: 2);

/// Replaces the node's mempool entry of [id] with [edit] of it: Go edits
/// the entry in place.
void editEntry(Bench b, String id, MempoolEntry Function(MempoolEntry e) edit) {
  b.node.entries[id] = edit(b.node.entries[id]!);
}

/// Puts the contract's value at [value]: the node's output, the bench's
/// funded output and the terms' amount.
void valueAt(Bench b, int value) {
  b.node.out = b.node.out!.copyWith(value: value);
  b.funded = b.funded.copyWith(value: value);
  b.terms = b.terms.copyWith(amount: value);
}

/// The size the child and the claim are priced at together.
int bothSizes(SoqTransaction claim, SoqTransaction child) =>
    largestForm(claim).vsize() +
    feeMarginVBytes +
    child.vsize() +
    feeMarginVBytes;

/// tx.MaxFeeRateShorsPerVB.
final int maxFeeRate = defaultFeeLimits.maxFeeRateShorsPerVB;

/// A claim of the contract's output at [value] that keeps [kept], signed
/// by the payee's key.
SoqTransaction signedAt(Bench b, int value, int kept) {
  final c = b.claim().clone();
  c.inputs[0].value = value;
  c.outputs[0].value = kept;
  b.world.handSpend(c, b.payee, preimage: b.preimage, selector: const [0x01]);
  return c;
}

void main() {
  // A claim at a rate a full lane holds out is raised by a child that
  // spends its output to the same destination. The two together pay the
  // rate for the child's size and the claim's priced size, so a producer
  // that selects by package takes them at the rate. The claim is not signed
  // again.
  test('TestAWaitingClaimIsRaisedByAChildThatPaysForBoth', () async {
    const rate = 20000;
    final b = await Bench.create();
    final claim = b.claim();
    final paid = testFundedValue - claim.outputs[0].value;
    b.waiting(claim, paid);
    b.node.estimate = estimateOf(rate);

    final child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      const Raising(),
      b.keep,
      fees: b.node,
    );
    expect(
      child.inputs.length == 1 &&
          spends(child, 0, claim.txid(), 0) &&
          child.inputs[0].sequence == 0xfffffffd,
      isTrue,
      reason:
          'the child does not spend the claim\'s output alone with a '
          'sequence that signals replacement',
    );
    expect(
      child.outputs.length == 1 &&
          bytesEqual(
            child.outputs[0].scriptPubKey,
            claim.outputs[0].scriptPubKey,
          ),
      isTrue,
      reason: "the child does not pay the claim's destination alone",
    );
    expect(
      () => verifyAll(child, b.verifier),
      returnsNormally,
      reason: 'the child verifies',
    );
    final fee = claim.outputs[0].value - child.outputs[0].value;
    final want = rate * bothSizes(claim, child) - paid;
    expect(
      fee,
      want,
      reason:
          'the child pays $fee, want $want: the rate for both less what the '
          'claim pays',
    );
    expect(
      b.record.length == 1 &&
          b.node.ids.length == 1 &&
          b.node.ids[0] == child.txid() &&
          b.record[0].startsWith(child.txid()),
      isTrue,
      reason:
          'records ${b.record.length}, sent ${b.node.ids}: want the child '
          'recorded, then sent',
    );
    expect(
      b.signer.signs,
      1,
      reason:
          "${b.signer.signs} signatures, want the child's one: the claim is "
          'not signed again',
    );

    // Not in the Go test: the contract's output is read from the blocks
    // alone. The mempool spends it in the waiting claim.
    expect(b.node.withMempool, [
      false,
    ], reason: 'the output is read once, from the blocks alone');

    // Not in the Go test: a waiting claim read back from its bytes carries
    // no script and no value on its input. The raise sets them on a copy and
    // leaves the caller's transaction as it was.
    var c = await Bench.create();
    c.node.estimate = estimateOf(rate);
    final read = deserializeTransactionHex(claim.serializeHex());
    c.waiting(read, paid);
    final again = await raiseSpend(
      c.node,
      c.party(c.payee),
      c.terms,
      read,
      const Raising(),
      c.keep,
      fees: c.node,
    );
    expect(
      again.txid(),
      child.txid(),
      reason: 'the claim read back is raised by the same child',
    );
    expect(
      read.inputs[0].value == 0 && read.inputs[0].scriptPubKey.isEmpty,
      isTrue,
      reason:
          'the waiting claim holds ${read.inputs[0].value} shors and a '
          'script of ${read.inputs[0].scriptPubKey.length} bytes after the '
          'raise, want neither written',
    );

    // Not in the Go test: a record that refuses stops the broadcast, and the
    // signed child rides on the refusal.
    c = await Bench.create();
    c.node.estimate = estimateOf(rate);
    c.waiting(claim, paid);
    final full = Exception('disk full');
    var e = await refused(
      raiseSpend(
        c.node,
        c.party(c.payee),
        c.terms,
        claim,
        const Raising(),
        (_, _) => throw full,
        fees: c.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.record) &&
          wraps(e, full) &&
          e.transaction != null &&
          c.node.sent.isEmpty,
      isTrue,
      reason:
          'a refusing record: got $e, transaction returned '
          '${e.transaction != null}, ${c.node.sent.length} broadcasts; want '
          'record, the child and nothing sent',
    );

    // Not in the Go test: a child whose signature does not verify is neither
    // recorded nor sent.
    c = await Bench.create();
    c.node.estimate = estimateOf(rate);
    c.waiting(claim, paid);
    e = await refused(
      raiseSpend(
        c.node,
        c.party(c.payee, signer: FaultySigner(c.m, flipDigest: true)),
        c.terms,
        claim,
        const Raising(),
        c.keep,
        fees: c.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.txSignature) &&
          e.transaction == null &&
          c.record.isEmpty &&
          c.node.sent.isEmpty,
      isTrue,
      reason:
          'a signature over another digest: got $e, ${c.record.length} '
          'records, ${c.node.sent.length} broadcasts; want txSignature and '
          'nothing',
    );
  });

  // A claim of the smallest amount leaves 0.01 SOQ, too little to pay a
  // child above the floor. The child then takes another output of the
  // payee's own, and only as many as it needs.
  test('TestAChildOfTheSmallestClaimTakesAnotherInputOfThePayee', () async {
    final b = await Bench.create();
    valueAt(b, minAmount);
    final claim = b.claim();
    b.waiting(claim, minAmount - claim.outputs[0].value);
    b.node.estimate = estimateOf(20000);

    var e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.txInsufficientFunds),
      isTrue,
      reason:
          'a child of the smallest claim with no other input: got $e, want '
          'txInsufficientFunds',
    );
    b.quiet('a child that cannot pay');

    Utxo other(int n) => Utxo(
      txid: '0123456789abcdef'[n] * 64,
      vout: 2,
      value: shorsPerSoq,
      address: b.payee.address,
    );
    final child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(inputs: [other(1), other(2)]),
      b.keep,
      fees: b.node,
    );
    expect(
      child.inputs.length == 2 &&
          spends(child, 0, claim.txid(), 0) &&
          spends(child, 1, other(1).txid, 2),
      isTrue,
      reason:
          'the child has ${child.inputs.length} inputs, want the claim\'s '
          'output and the first other output alone',
    );
    expect(
      () => verifyAll(child, b.verifier),
      returnsNormally,
      reason: 'the child verifies',
    );

    final stranger = other(3).copyWith(address: b.elsewhere.address);
    e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        Raising(inputs: [stranger]),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.network),
      isTrue,
      reason: 'an input of another network: got $e, want network',
    );
  });

  // A raise at no rate pays at most the contract amount for the spend and
  // any child together: a claim of minAmount at the estimate, 1,000, the
  // tip 40 blocks before the lock height at a depth of 30, so the raise
  // takes bulkFeeRate, and one other output of 60 SOQ named. The bulk rate
  // alone asks about 36.8 SOQ of the child; the claim and its child pay the
  // contract amount. A rate the caller gives keeps the 100 SOQ child limit
  // alone. A cap below what the node takes over the child it would replace
  // is refused with raiseCap, before the signer is asked.
  test('TestARaiseAtNoRatePaysAtMostTheContractAmount', () async {
    Future<(Bench, SoqTransaction, int, Utxo)> setup() async {
      final b = await Bench.create();
      valueAt(b, minAmount);
      final claim = b.claim();
      final paid = minAmount - claim.outputs[0].value;
      b.waiting(claim, paid);
      b.node.estimate = estimateOf(recommendedFeeRate);
      b.at(testLockHeight - 40);
      final aux = Utxo(
        txid: '1' * 64,
        vout: 2,
        value: 60 * shorsPerSoq,
        address: b.payee.address,
      );
      return (b, claim, paid, aux);
    }

    var (b, claim, paid, aux) = await setup();
    var child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(inputs: [aux]),
      b.keep,
      fees: b.node,
    );
    var spent = claim.outputs[0].value;
    if (child.inputs.length == 2) spent += aux.value;
    var fee = spent - child.outputs[0].value;
    expect(
      paid + fee,
      minAmount,
      reason:
          'the claim pays $paid and its child $fee at no rate in the last '
          'blocks: ${paid + fee} together, want the contract amount '
          '$minAmount',
    );

    (b, claim, _, aux) = await setup();
    child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(feeRate: bulkFeeRate, bulk: true, inputs: [aux]),
      b.keep,
      fees: b.node,
    );
    fee = claim.outputs[0].value + aux.value - child.outputs[0].value;
    expect(
      fee,
      greaterThan(minAmount),
      reason:
          'a child at bulkFeeRate given by the caller pays $fee, want the '
          "rate's fee, above the contract amount",
    );

    // Terms that name more than the output holds: the cap is the output's
    // value.
    (b, claim, paid, aux) = await setup();
    b.terms = b.terms.copyWith(amount: 2 * minAmount);
    child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(inputs: [aux]),
      b.keep,
      fees: b.node,
    );
    spent = claim.outputs[0].value;
    if (child.inputs.length == 2) spent += aux.value;
    fee = spent - child.outputs[0].value;
    expect(
      paid + fee,
      minAmount,
      reason:
          'terms of twice the output: the claim and its child pay '
          "${paid + fee}, want the output's value $minAmount",
    );

    // A child already in the mempool pays all but 1,000 shors of the cap:
    // its replacement must pay its fee and 10 shors a vB more.
    (b, claim, _, aux) = await setup();
    editEntry(
      b,
      claim.txid(),
      (e) => e.copyWith(
        descendantCount: 2,
        descendantSize: e.size + 1000,
        descendantFees: minAmount - 1000,
      ),
    );
    var e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        Raising(inputs: [aux]),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.raiseCap),
      isTrue,
      reason:
          "a raise at no rate whose cap is below the replacement's fee: got "
          '$e, want raiseCap',
    );
    b.quiet('a raise past the cap');

    // A claim of an output funded above the amount, already paying all but
    // 1,104 shors of it: a child below the relay floor of 100 shors a vB
    // for its own size is refused, not signed.
    (b, _, _, aux) = await setup();
    b.node.out = b.node.out!.copyWith(value: 2 * minAmount);
    b.funded = b.funded.copyWith(value: 2 * minAmount);
    claim = buildClaim(
      params: b.p,
      funded: b.funded,
      preimage: b.preimage,
      payToAddress: b.payee.address,
      feeRateShorsPerVB: 2596,
      signer: b.m,
      signerAddress: b.payee.address,
      verifier: b.verifier,
    );
    paid = 2 * minAmount - claim.outputs[0].value;
    expect(paid, 4350896, reason: 'the claim pays $paid, want 4,350,896');
    b.waiting(claim, paid);
    e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        Raising(inputs: [aux]),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.raiseCap),
      isTrue,
      reason:
          'a raise at no rate whose cap leaves the child below the relay '
          'floor: got $e, want raiseCap',
    );
    b.quiet('a child below the relay floor');

    // A refund of an output funded above the amount: at no rate its
    // replacement pays at most the amount, and refuses when the node asks
    // more.
    for (final (name, estimate, want) in <(String, int, SwapErrorKind?)>[
      ('an estimate past the cap', 10000, null),
      ('a waiting refund at the cap', 0, SwapErrorKind.raiseCap),
    ]) {
      final b = await Bench.create();
      b.terms = b.terms.copyWith(amount: minAmount);
      b.at(testLockHeight);
      final refund = b.refund();
      final paid = testFundedValue - refund.outputs[0].value;
      b.waiting(refund, paid);
      b.node.estimate = estimateOf(estimate);
      if (want != null) {
        editEntry(
          b,
          refund.txid(),
          (e) => e.copyWith(
            fee: minAmount,
            modifiedFee: minAmount,
            descendantFees: minAmount,
          ),
        );
        b.node.estimate = estimateOf(10000);
      }
      final call = raiseSpend(
        b.node,
        b.party(b.payer),
        b.terms,
        refund,
        const Raising(),
        b.keep,
        fees: b.node,
      );
      if (want != null) {
        final e = await refused(call);
        expect(e.isKind(want), isTrue, reason: '$name: got $e, want $want');
        b.quiet(name);
        continue;
      }
      final got = await call;
      final fee = testFundedValue - got.outputs[0].value;
      expect(
        fee <= minAmount &&
            fee > minAmount - largestForm(got).vsize() - feeMarginVBytes,
        isTrue,
        reason:
            '$name: the replacement pays $fee, want the most within the '
            'contract amount $minAmount',
      );
    }
  });

  // The second raise of a claim of minAmount whose child took one more
  // output at 800,000 shors a vB with bulk, raised to bulkFeeRate with the
  // same outputs named. A child of the claim's output alone owes the first
  // child's fee and the relay increment, above the ceiling for its size;
  // one with the other output again is within it. The raise tries the
  // further input before it refuses at the ceiling.
  test('TestARaiseTriesMoreInputsBeforeTheCeiling', () async {
    final b = await Bench.create();
    valueAt(b, minAmount);
    final claim = b.claim();
    final paid = minAmount - claim.outputs[0].value;
    b.waiting(claim, paid);
    Utxo other(int n) => Utxo(
      txid: '0123456789abcdef'[n] * 64,
      vout: 2,
      value: 60 * shorsPerSoq,
      address: b.payee.address,
    );
    final ins = [other(1), other(2)];
    final first = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(feeRate: 800000, bulk: true, inputs: ins),
      b.keep,
      fees: b.node,
    );
    expect(
      first.inputs.length,
      2,
      reason:
          'the first child has ${first.inputs.length} inputs, want the '
          "claim's output and one other",
    );
    final firstFee =
        claim.outputs[0].value + ins[0].value - first.outputs[0].value;
    editEntry(
      b,
      claim.txid(),
      (e) => e.copyWith(
        descendantCount: 2,
        descendantSize: e.size + first.vsize(),
        descendantFees: paid + firstFee,
      ),
    );

    final e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(feeRate: bulkFeeRate, bulk: true),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.txFeeTooHigh),
      isTrue,
      reason:
          'a second raise to bulkFeeRate with no other output named: got '
          '$e, want txFeeTooHigh at the ceiling',
    );
    final second = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(feeRate: bulkFeeRate, bulk: true, inputs: ins),
      b.keep,
      fees: b.node,
    );
    expect(
      second.inputs.length == 2 && spends(second, 1, ins[0].txid, 2),
      isTrue,
      reason:
          'the second child has ${second.inputs.length} inputs, want the '
          "claim's output and the first other",
    );
    final fee = claim.outputs[0].value + ins[0].value - second.outputs[0].value;
    final size = bothSizes(claim, second);
    expect(
      paid + fee <= bulkFeeRate * size,
      isTrue,
      reason:
          'the claim and the second child pay ${paid + fee} for $size '
          'virtual bytes, above bulkFeeRate',
    );
    expect(
      fee >=
          firstFee + incrementalRelayRate * (second.vsize() + feeMarginVBytes),
      isTrue,
      reason:
          "the second child pays $fee, less than the first's $firstFee and "
          'the relay increment',
    );
  });

  // A refund of minAmount waiting at the recommended rate is replaced from
  // 1,010 shors a vB, the fees it replaces and the relay increment, up to
  // 2,010, the most that keeps its output at softDustLimit:
  // (4,352,000 - 1,000,000) / 1,667, rounded down.
  test('TestARefundOfMinAmountIsRaisedFrom1010To2010', () async {
    for (final (asked, pays, want) in <(int, int, SwapErrorKind?)>[
      (1001, 1010, null),
      (2010, 2010, null),
      (2011, 0, SwapErrorKind.txBelowDust),
    ]) {
      final b = await Bench.create();
      valueAt(b, minAmount);
      b.at(testLockHeight);
      final refund = b.refund();
      final paid = minAmount - refund.outputs[0].value;
      expect(
        paid,
        1667000,
        reason:
            'a refund of minAmount at the recommended rate pays $paid, want '
            '1,667,000',
      );
      b.waiting(refund, paid);
      final call = raiseSpend(
        b.node,
        b.party(b.payer),
        b.terms,
        refund,
        Raising(feeRate: asked),
        b.keep,
        fees: b.node,
      );
      if (want != null) {
        final e = await refused(call);
        expect(
          e.isKind(want),
          isTrue,
          reason: 'a raise at $asked: got $e, want $want',
        );
        continue;
      }
      final got = await call;
      expect(
        minAmount - got.outputs[0].value,
        pays * 1667,
        reason: 'a raise at $asked pays $pays shors a vB for 1,667',
      );
    }
  });

  // A prioritisetransaction delta below zero on a waiting child can make
  // the fee a replacement owes negative while the claim alone pays the
  // rate asked. The raise signs no child of a fee below one shor: the claim
  // already pays it.
  test('TestARaiseSignsNoChildOfANegativeFee', () async {
    final b = await Bench.create();
    final claim = buildClaim(
      params: b.p,
      funded: b.funded,
      preimage: b.preimage,
      payToAddress: b.payee.address,
      feeRateShorsPerVB: 3 * testFeeRate,
      signer: b.m,
      signerAddress: b.payee.address,
      verifier: b.verifier,
    );
    final paid = testFundedValue - claim.outputs[0].value;
    b.waiting(claim, paid);
    editEntry(
      b,
      claim.txid(),
      (e) => e.copyWith(
        descendantCount: 2,
        descendantSize: e.size + 1000,
        descendantFees: paid - 5 * shorsPerSoq,
      ),
    );
    final e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(feeRate: testFeeRate),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.raised),
      isTrue,
      reason:
          'a raise over a child lowered by a delta below zero: got $e, want '
          'raised',
    );
    b.quiet('a child of a negative fee');

    // Not in the Go test: a child that would owe exactly nothing is refused
    // too. The claim pays 3,000 shors a vB for 1,676 virtual bytes; held at
    // the size that leaves testFeeRate for it and the child's own size at
    // exactly that fee, the child owes zero.
    final c = await Bench.create();
    c.waiting(claim, paid);
    final shape = SoqTransaction(version: txVersion)
      ..addInput(
        txid: claim.txid(),
        vout: 0,
        value: claim.outputs[0].value,
        scriptPubKey: claim.outputs[0].scriptPubKey,
        address: c.payee.address,
      )
      ..addOutput(0, claim.outputs[0].scriptPubKey);
    final own = shape.vsize() + feeMarginVBytes;
    expect(
      paid,
      3 * testFeeRate * 1676,
      reason: 'the claim pays $paid, want 5,028,000',
    );
    final held = paid ~/ testFeeRate - own;
    editEntry(
      c,
      claim.txid(),
      (e) => e.copyWith(
        size: held,
        descendantCount: 2,
        descendantSize: held + 1000,
        descendantFees: paid - 5 * shorsPerSoq,
      ),
    );
    final zero = await refused(
      raiseSpend(
        c.node,
        c.party(c.payee),
        c.terms,
        claim,
        const Raising(feeRate: testFeeRate),
        c.keep,
        fees: c.node,
      ),
    );
    expect(
      zero.isKind(SwapErrorKind.raised),
      isTrue,
      reason: 'a child that owes nothing: got $zero, want raised',
    );
    c.quiet('a child of a fee of zero');
  });

  // A child the mempool holds is replaced by the next raise: the new child
  // pays the fees it replaces and the relay increment for its own size, at
  // a higher rate. Asked at the rate the two already pay, the raise sends
  // nothing.
  test('TestASecondRaiseReplacesTheChild', () async {
    final b = await Bench.create();
    final claim = b.claim();
    final paid = testFundedValue - claim.outputs[0].value;
    b.node.estimate = estimateOf(2000);
    b.waiting(claim, paid);
    final first = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      const Raising(),
      b.keep,
      fees: b.node,
    );
    final firstFee = claim.outputs[0].value - first.outputs[0].value;
    final held = b.node.entries[claim.txid()]!;
    b.node.entries[claim.txid()] = held.copyWith(
      descendantCount: 2,
      descendantSize: held.size + first.vsize(),
      descendantFees: paid + firstFee,
    );

    final e = await refused(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.raised),
      isTrue,
      reason: 'a second raise at the same rate: got $e, want raised',
    );
    // The first child's two margin bytes already pay 2,001. At 2,003 the
    // rate alone would add less than the relay increment, so the increment
    // sets the fee: the fees replaced and 10 shors a vB for the new child's
    // size.
    await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      const Raising(feeRate: 2003),
      b.keep,
      fees: b.node,
    );
    final second = b.node.sent.last;
    SoqTransaction? got;
    for (final r in b.record) {
      if (r.endsWith(second)) got = parseRecorded(r);
    }
    expect(got, isNotNull, reason: 'the second child is recorded');
    final secondFee = claim.outputs[0].value - got!.outputs[0].value;
    expect(
      secondFee >=
          firstFee + incrementalRelayRate * (got.vsize() + feeMarginVBytes),
      isTrue,
      reason:
          "the second child pays $secondFee, want at least the first's "
          '$firstFee and '
          '${incrementalRelayRate * (got.vsize() + 1)} for its size',
    );
    expect(
      secondFee * first.vsize() > firstFee * got.vsize(),
      isTrue,
      reason:
          "the second child's rate is not above the first's: $secondFee for "
          '${got.vsize()} against $firstFee for ${first.vsize()}',
    );

    // A child of 100 virtual bytes at 30,000 shors a vB, replaced by a
    // larger one: its fee is set by the rate of the child it replaces,
    // above both the rate asked and the relay increment.
    const heldSize = 100, heldRate = 30000;
    b.node.entries[claim.txid()] = held.copyWith(
      descendantCount: 2,
      descendantSize: held.size + heldSize,
      descendantFees: paid + heldSize * heldRate,
    );
    final third = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      const Raising(feeRate: 5003),
      b.keep,
      fees: b.node,
    );
    final thirdFee = claim.outputs[0].value - third.outputs[0].value;
    expect(
      thirdFee * heldSize >
          heldSize * heldRate * (third.vsize() + feeMarginVBytes),
      isTrue,
      reason:
          'the replacing child pays $thirdFee for '
          '${third.vsize() + feeMarginVBytes} virtual bytes, not above the '
          "replaced child's $heldRate shors a vB",
    );
  });

  // A waiting refund of the party's own is replaced by a new refund to the
  // same destination at the rate, and at least at the rate that pays the
  // fee it replaces and the relay increment.
  test('TestAWaitingRefundIsReplacedAtAHigherRate', () async {
    for (final (name, asked, wantRate, wantRaised) in [
      ('the estimate of a full lane', 5000, 5000, false),
      (
        "a rate below the relay increment above the refund's",
        1005,
        1010,
        false,
      ),
      ('the rate the refund pays', testFeeRate, 0, true),
    ]) {
      final b = await Bench.create();
      b.at(testLockHeight);
      final refund = b.refund();
      final paid = testFundedValue - refund.outputs[0].value;
      b.waiting(refund, paid);
      b.node.estimate = estimateOf(asked);
      final call = raiseSpend(
        b.node,
        b.party(b.payer),
        b.terms,
        refund,
        const Raising(),
        b.keep,
        fees: b.node,
      );
      if (wantRaised) {
        final e = await refused(call);
        expect(
          e.isKind(SwapErrorKind.raised),
          isTrue,
          reason: '$name: got $e, want raised',
        );
        b.quiet(name);
        continue;
      }
      final replaced = await call;
      expect(
        () => verifySpend(replaced, b.p, testFundedValue, b.verifier),
        returnsNormally,
        reason: '$name: the replacement is a refund of the contract',
      );
      expect(
        spends(replaced, 0, b.funded.txid, b.funded.vout) &&
            bytesEqual(
              replaced.outputs[0].scriptPubKey,
              refund.outputs[0].scriptPubKey,
            ),
        isTrue,
        reason:
            '$name: the replacement does not spend the same output to the '
            'same destination',
      );
      final fee = testFundedValue - replaced.outputs[0].value;
      final want = largestForm(replaced).estimateFee(wantRate);
      expect(
        fee,
        want,
        reason:
            '$name: the replacement pays $fee, want $want at $wantRate '
            'shors a vB',
      );
    }

    // Not in the Go test: a rate above maxFeeRateShorsPerVB given with bulk
    // is held to bulkFeeRate alone, so the replacement is built at it.
    const bulkRate = 300000;
    const value = 20 * shorsPerSoq;
    final b = await Bench.create();
    valueAt(b, value);
    b.at(testLockHeight);
    final refund = b.refund();
    b.waiting(refund, value - refund.outputs[0].value);
    final replaced = await raiseSpend(
      b.node,
      b.party(b.payer),
      b.terms,
      refund,
      const Raising(feeRate: bulkRate, bulk: true),
      b.keep,
      fees: b.node,
    );
    expect(
      value - replaced.outputs[0].value,
      largestForm(replaced).estimateFee(bulkRate),
      reason: 'a replacement at $bulkRate with bulk pays that rate',
    );
  });

  // The raise refuses before the signer is asked, and sends nothing, when
  // the spend is not one it may raise.
  test('TestRaiseRefusesBeforeTheSignerIsAsked', () async {
    SoqTransaction unheldClaim(Bench b) => buildClaim(
      params: b.p,
      funded: b.funded,
      preimage: b.preimage,
      payToAddress: unheldAddress(0x5c),
      feeRateShorsPerVB: testFeeRate,
      signer: b.m,
      signerAddress: b.payee.address,
      verifier: b.verifier,
    );
    final cases =
        <
          (
            String,
            (SwapParty, SoqTransaction, Raising) Function(Bench),
            SwapErrorKind,
          )
        >[
          (
            'a claim the mempool does not hold',
            (b) => (b.party(b.payee), b.claim(), const Raising(feeRate: 5000)),
            SwapErrorKind.notWaiting,
          ),
          (
            'a contract output a block spends',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              b.node.out = null;
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.spent,
          ),
          (
            'the payer raising the claim',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (b.party(b.payer), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.wrongKey,
          ),
          (
            'the payee raising the refund',
            (b) {
              final r = b.refund();
              b.waiting(r, 1);
              return (b.party(b.payee), r, const Raising(feeRate: 5000));
            },
            SwapErrorKind.wrongKey,
          ),
          (
            'a claim with another secret',
            (b) {
              final c = b.claim().clone();
              c.inputs[0].witness[2][0] ^= 1;
              b.waiting(c, 1);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.preimage,
          ),
          (
            'a claim of another output',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              b.node.out = b.node.out!.copyWith(
                scriptPubKeyHex: '5120${'00' * 32}',
              );
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.fundedOutput,
          ),
          (
            'a spend with two outputs',
            (b) {
              final c = b.claim().clone();
              c.addOutput(1, c.outputs[0].scriptPubKey);
              b.waiting(c, 1);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.spendForm,
          ),
          (
            'a claim already at the rate',
            (b) {
              final c = b.claim();
              b.waiting(c, testFundedValue - c.outputs[0].value);
              return (b.party(b.payee), c, const Raising(feeRate: testFeeRate));
            },
            SwapErrorKind.raised,
          ),
          (
            'a rate above the limits of package tx',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (b.party(b.payee), c, Raising(feeRate: maxFeeRate + 1));
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a child fee above tx.MaxFeeShors at the highest rate without Bulk',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (b.party(b.payee), c, Raising(feeRate: maxFeeRate));
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a rate above BulkFeeRate with Bulk',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (
                b.party(b.payee),
                c,
                const Raising(feeRate: bulkFeeRate + 1, bulk: true),
              );
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a refund above the limits of package tx',
            (b) {
              b.at(testLockHeight);
              final r = b.refund();
              b.waiting(r, 1);
              return (b.party(b.payer), r, Raising(feeRate: maxFeeRate + 1));
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a claim to a destination the signer cannot spend',
            (b) {
              final c = unheldClaim(b);
              b.waiting(c, 1);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.destination,
          ),
          (
            'a claim to another key, the signer giving its own key for any '
                'address',
            (b) {
              final c = unheldClaim(b);
              b.waiting(c, 1);
              final party = b.party(
                b.payee,
                signer: OneKeySigner(b.signer, b.payee.address),
              );
              return (party, c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.destination,
          ),
          (
            'a negative rate',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (b.party(b.payee), c, const Raising(feeRate: -1));
            },
            SwapErrorKind.txInvalidAmount,
          ),
          (
            'a rate that overflows the fee of a claim',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              return (
                b.party(b.payee),
                c,
                const Raising(feeRate: maxInt64 ~/ 1000, bulk: true),
              );
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a rate that overflows the fee of a refund',
            (b) {
              b.at(testLockHeight);
              final r = b.refund();
              b.waiting(r, 1);
              return (
                b.party(b.payer),
                r,
                const Raising(feeRate: maxInt64 ~/ 1000),
              );
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            'a replacement whose floor passes the ceiling without Bulk',
            (b) {
              b.at(testLockHeight);
              final r = b.refund();
              // One shor below the highest rate for the refund's size: the
              // floor of the replacement is 10 shors a vB above the
              // ceiling.
              b.waiting(
                r,
                maxFeeRate * (largestForm(r).vsize() + feeMarginVBytes) - 1,
              );
              return (b.party(b.payer), r, Raising(feeRate: maxFeeRate));
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            "a child below the claim's child",
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              editEntry(
                b,
                c.txid(),
                (e) => e.copyWith(
                  descendantCount: 3,
                  descendantSize: e.size + 2000,
                  descendantFees: 1 + 2000 * 5000,
                ),
              );
              return (b.party(b.payee), c, const Raising(feeRate: 20000));
            },
            SwapErrorKind.descendants,
          ),
          (
            "a replacing child whose fee passes the node's 100 SOQ",
            (b) {
              valueAt(b, 50 * shorsPerSoq);
              final c = b.claim();
              final paid = 50 * shorsPerSoq - c.outputs[0].value;
              b.waiting(c, paid);
              // The claim held at 20,000 vB keeps the package within the
              // bulk ceiling; the replacement floor puts the child just
              // past 100 SOQ.
              editEntry(
                b,
                c.txid(),
                (e) => e.copyWith(
                  size: 20000,
                  descendantCount: 2,
                  descendantSize: 20000 + 20000,
                  descendantFees: paid + 100 * shorsPerSoq,
                ),
              );
              return (
                b.party(b.payee),
                c,
                const Raising(feeRate: 300000, bulk: true),
              );
            },
            SwapErrorKind.txFeeTooHigh,
          ),
          (
            "an input of the payee's worth more than tx.MaxMoney with the "
                'claim',
            (b) {
              valueAt(b, minAmount);
              final c = b.claim();
              b.waiting(c, minAmount - c.outputs[0].value);
              final big = Utxo(
                txid: '5' * 64,
                vout: 0,
                value: maxMoney,
                address: b.payee.address,
              );
              return (
                b.party(b.payee),
                c,
                Raising(feeRate: 20000, inputs: [big]),
              );
            },
            SwapErrorKind.txInvalidAmount,
          ),
          (
            "an input of the payee's worth nothing",
            (b) {
              valueAt(b, minAmount);
              final c = b.claim();
              b.waiting(c, minAmount - c.outputs[0].value);
              final none = Utxo(
                txid: '6' * 64,
                vout: 0,
                value: 0,
                address: b.payee.address,
              );
              return (
                b.party(b.payee),
                c,
                Raising(feeRate: 20000, inputs: [none]),
              );
            },
            SwapErrorKind.txInvalidAmount,
          ),
          (
            'terms with lines out of order',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              b.terms = b.terms.copyWith(line30: b.terms.line120 + 1);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.depth,
          ),
          // Not in the Go test: a spend of two inputs, a node on another
          // chain or in initial sync, and a child heavier than the lane.
          (
            'a spend with two inputs',
            (b) {
              final c = b.claim().clone();
              c.addInput(
                txid: '5' * 64,
                vout: 0,
                value: 1,
                scriptPubKey: b.payee.paymentScript,
              );
              b.waiting(c, 1);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.spendForm,
          ),
          (
            'a node on another chain',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              b.node.info = b.node.info.copyWith(chain: 'stagenet');
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.wrongChain,
          ),
          (
            'a node in initial sync',
            (b) {
              final c = b.claim();
              b.waiting(c, 1);
              b.node.info = b.node.info.copyWith(initialSync: true);
              return (b.party(b.payee), c, const Raising(feeRate: 5000));
            },
            SwapErrorKind.nodeSyncing,
          ),
          (
            'a child heavier than the lane',
            (b) {
              valueAt(b, minAmount);
              final c = b.claim();
              b.waiting(c, minAmount - c.outputs[0].value);
              final crumbs = [
                for (var i = 1; i <= 30; i++)
                  Utxo(
                    txid: i.toRadixString(16).padLeft(64, '0'),
                    vout: 0,
                    value: 1,
                    address: b.payee.address,
                  ),
              ];
              return (
                b.party(b.payee),
                c,
                Raising(feeRate: 5000, inputs: crumbs),
              );
            },
            SwapErrorKind.txTooHeavy,
          ),
        ];
    // Not in the Go test: the refusals that need no reply of the node come
    // before it is asked.
    const beforeNode = {
      'the payer raising the claim',
      'the payee raising the refund',
      'a spend with two outputs',
      'a spend with two inputs',
      'terms with lines out of order',
    };
    for (final (name, setup, want) in cases) {
      final b = await Bench.create();
      final (party, spend, r) = setup(b);
      b.signer.signs = 0;
      final e = await refused(
        raiseSpend(b.node, party, b.terms, spend, r, b.keep, fees: b.node),
      );
      expect(
        e.isKind(want) && e.transaction == null,
        isTrue,
        reason:
            '$name: got $e (transaction returned: ${e.transaction != null}), '
            'want $want',
      );
      if (beforeNode.contains(name)) {
        expect(
          b.node.calls,
          0,
          reason:
              '$name: the node was asked ${b.node.calls} times before the '
              'refusal',
        );
      }
      b.quiet(name);
    }

    // A claim raised to the bulk rate on a contract worth enough pays it.
    final b = await Bench.create();
    valueAt(b, 50 * shorsPerSoq);
    final c = b.claim();
    b.waiting(c, 50 * shorsPerSoq - c.outputs[0].value);
    await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      c,
      const Raising(feeRate: bulkFeeRate, bulk: true),
      b.keep,
      fees: b.node,
    );
  });

  // Not in the Go test: a ceiling of zero holds the node's estimate to
  // zero, and a raise at a rate of zero is refused as a rate before the
  // signer is asked, where the raised check would read every waiting spend
  // as paying enough.
  test('TestARaiseAtACeilingOfZeroIsRefusedAsARate', () async {
    final b = await Bench.create();
    final c = b.claim();
    b.waiting(c, testFundedValue - c.outputs[0].value);
    b.node.estimate = estimateOf(20000);
    b.signer.signs = 0;
    await expectLater(
      raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        c,
        const Raising(),
        b.keep,
        limits: const FeeLimits(maxFeeRateShorsPerVB: 0),
        fees: b.node,
      ),
      throwsKind(SwapErrorKind.txInvalidAmount),
    );
    b.quiet('a raise at a ceiling of zero');
  });

  // Within the inclusion a raise of a claim at no rate pays the node's
  // estimate, then bulkFeeRate in the last bulkBlocks blocks before the
  // claim would lie less than the depth below the lock height, and past
  // it. A rate the caller gives is paid as given. A refund has no margin
  // and is raised at the estimate.
  test('TestARaiseAtNoRatePaysTheBulkRateInTheLastBlocks', () async {
    const estimate = 20000;
    // The first tip of the last blocks: bulkBlocks is 10.
    const edge = testLockHeight - testDepth - 10;
    for (final (name, tip, asked, want) in [
      ('the block before the last blocks', edge - 1, 0, estimate),
      ('the first of the last blocks', edge, 0, bulkFeeRate),
      (
        'the depth below the lock height',
        testLockHeight - testDepth,
        0,
        bulkFeeRate,
      ),
      ('past the lock height', testLockHeight + 1, 0, bulkFeeRate),
      ('a rate given in the last blocks', edge, 30000, 30000),
    ]) {
      final b = await Bench.create();
      valueAt(b, 50 * shorsPerSoq);
      final claim = b.claim();
      final paid = 50 * shorsPerSoq - claim.outputs[0].value;
      b.waiting(claim, paid);
      b.node.estimate = estimateOf(estimate);
      b.at(tip);
      final child = await raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        Raising(feeRate: asked),
        b.keep,
        fees: b.node,
      );
      final fee = claim.outputs[0].value - child.outputs[0].value;
      final wantFee = want * bothSizes(claim, child) - paid;
      expect(
        fee,
        wantFee,
        reason:
            '$name (tip $tip): the child pays $fee, want $wantFee at $want '
            'shors a vB',
      );
    }

    final b = await Bench.create();
    b.at(testLockHeight + 1);
    final refund = b.refund();
    final paid = testFundedValue - refund.outputs[0].value;
    b.waiting(refund, paid);
    b.node.estimate = estimateOf(estimate);
    final replaced = await raiseSpend(
      b.node,
      b.party(b.payer),
      b.terms,
      refund,
      const Raising(),
      b.keep,
      fees: b.node,
    );
    final fee = testFundedValue - replaced.outputs[0].value;
    final want = largestForm(replaced).estimateFee(estimate);
    expect(
      fee,
      want,
      reason:
          'a refund past the lock height raised at no rate pays $fee, want '
          '$want at the estimate',
    );
  });

  // Not in the Go tests, which raise under the package's ceilings: under
  // limits a caller raises, the rate is held before it is multiplied by the
  // size of the claim and its child. A rate whose fee for the two passes the
  // range of an int asks a fee above every bound: the child then pays the
  // most the raise allows, the rest of the range less the claim's fee for a
  // rate given and the contract amount less it at no rate, and each limit
  // and the output's value hold that as they hold any fee. Below that rate
  // the child pays the rate for both less what the claim pays, under limits
  // raised to the end of the range too, with bulk and without.
  test('TestARaiseHoldsTheFeeOfAChildToTheRangeOfAnInt', () async {
    const most = FeeLimits(
      maxFeeShors: maxInt64,
      maxFeeRateShorsPerVB: maxInt64,
    );
    // The claim is priced at 1,676 virtual bytes and pays 1,676,000 shors,
    // and its child is priced at 1,031. This rate for the 2,707 of both is
    // 2,676,000 shors past a multiple of 2^64: a product held in an int
    // would leave a child fee of 1,000,000, below tx.MaxFeeShors.
    const wraps = 2037523634295958112;
    final sized = await Bench.create();
    final claim = sized.claim();
    final paid = testFundedValue - claim.outputs[0].value;
    final shape = SoqTransaction(version: txVersion)
      ..addInput(
        txid: claim.txid(),
        vout: 0,
        value: claim.outputs[0].value,
        scriptPubKey: claim.outputs[0].scriptPubKey,
        address: sized.payee.address,
      )
      ..addOutput(0, claim.outputs[0].scriptPubKey);
    final both =
        largestForm(claim).vsize() +
        feeMarginVBytes +
        shape.vsize() +
        feeMarginVBytes;
    expect(
      (paid, both, wraps * both - paid),
      (1676000, 2707, 1000000),
      reason:
          'the claim pays $paid for $both virtual bytes with its child, want '
          '1,676,000 for 2,707',
    );
    final past = maxInt64 ~/ both + 1;

    for (final (name, limits, r, estimate, want) in [
      (
        'a rate whose fee for both would be 1,000,000 in an int',
        const FeeLimits(maxFeeRateShorsPerVB: wraps),
        const Raising(feeRate: wraps),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'the least rate whose fee for both passes the range',
        most,
        Raising(feeRate: past),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'the highest rate whose fee for both is in the range',
        most,
        Raising(feeRate: past - 1),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'the highest rate under the highest limits',
        most,
        const Raising(feeRate: maxInt64),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'the highest rate with bulk',
        most,
        const Raising(feeRate: maxInt64, bulk: true),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'no rate at the highest estimate, the child left nothing',
        most,
        const Raising(),
        maxInt64,
        SwapErrorKind.txInsufficientFunds,
      ),
    ]) {
      final b = await Bench.create();
      b.waiting(claim, paid);
      b.node.estimate = estimateOf(estimate);
      final e = await refused(
        raiseSpend(
          b.node,
          b.party(b.payee),
          b.terms,
          claim,
          r,
          b.keep,
          limits: limits,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) && e.transaction == null,
        isTrue,
        reason: '$name: got $e, want $want',
      );
      b.quiet(name);
    }

    for (final (name, limits, r, value, tip, depth, wantRate) in [
      (
        'a ceiling whose fee for both passes the range',
        const FeeLimits(maxFeeShors: maxInt64, maxFeeRateShorsPerVB: 1 << 62),
        const Raising(feeRate: 20000),
        testFundedValue,
        testTip,
        0,
        20000,
      ),
      (
        'the highest limits',
        most,
        const Raising(feeRate: 20000),
        testFundedValue,
        testTip,
        0,
        20000,
      ),
      (
        'the bulk rate under the highest limits',
        most,
        const Raising(feeRate: bulkFeeRate, bulk: true),
        50 * shorsPerSoq,
        testTip,
        0,
        bulkFeeRate,
      ),
      (
        'no rate past the lock height at the largest depth',
        defaultFeeLimits,
        const Raising(),
        50 * shorsPerSoq,
        testLockHeight + 2,
        maxInt64,
        bulkFeeRate,
      ),
    ]) {
      final b = await Bench.create();
      valueAt(b, value);
      b.terms = b.terms.copyWith(depth: depth);
      b.at(tip);
      final c = b.claim();
      final cPaid = value - c.outputs[0].value;
      b.waiting(c, cPaid);
      b.node.estimate = estimateOf(20000);
      final child = await raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        c,
        r,
        b.keep,
        limits: limits,
        fees: b.node,
      );
      final fee = c.outputs[0].value - child.outputs[0].value;
      final want = wantRate * bothSizes(c, child) - cPaid;
      expect(
        fee,
        want,
        reason:
            '$name: the child pays $fee, want $want at $wantRate shors a vB '
            'for both',
      );
      expect(
        () => verifyAll(child, b.verifier),
        returnsNormally,
        reason: '$name: the child verifies',
      );
    }

    // At no rate and the highest estimate, a child with another output of
    // the payee's own pays the contract amount less the claim's fee, and its
    // output holds the other output's value.
    final b = await Bench.create();
    b.waiting(claim, paid);
    b.node.estimate = estimateOf(maxInt64);
    final other = Utxo(
      txid: '1' * 64,
      vout: 2,
      value: shorsPerSoq,
      address: b.payee.address,
    );
    final child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      Raising(inputs: [other]),
      b.keep,
      limits: most,
      fees: b.node,
    );
    final fee = claim.outputs[0].value + other.value - child.outputs[0].value;
    expect(
      (child.inputs.length, fee, child.outputs[0].value),
      (2, testFundedValue - paid, shorsPerSoq),
      reason:
          'the child of ${child.inputs.length} inputs pays $fee and keeps '
          '${child.outputs[0].value}, want 2 inputs, the amount less the '
          "claim's fee, and the other output's value",
    );
  });

  // Not in the Go tests: a refund asked at a rate whose fee for its size
  // passes the range of an int is held at the most the raise may pay for
  // its size, the range of an int for a rate given and the contract amount
  // at no rate, as a refund at any rate above that is. The builder refuses
  // that by its limits or by the output's value before the signer is
  // asked. 11,065,833,277,570,217 shors a vB for the 1,667 virtual bytes of
  // the refund is 123 shors past 2^64. Below that the refund pays the rate.
  test('TestARaiseHoldsTheFeeOfARefundToTheRangeOfAnInt', () async {
    const most = FeeLimits(
      maxFeeShors: maxInt64,
      maxFeeRateShorsPerVB: maxInt64,
    );
    const wraps = 11065833277570217;
    for (final (name, limits, r, estimate, want) in [
      (
        'a rate whose fee would be 123 in an int',
        const FeeLimits(maxFeeRateShorsPerVB: maxInt64),
        const Raising(feeRate: wraps),
        20000,
        SwapErrorKind.txFeeTooHigh,
      ),
      (
        'the highest rate under the highest limits',
        most,
        const Raising(feeRate: maxInt64),
        20000,
        SwapErrorKind.txInsufficientFunds,
      ),
      (
        'no rate at the highest estimate',
        most,
        const Raising(),
        maxInt64,
        SwapErrorKind.txBelowDust,
      ),
      (
        'a rate under the highest limits',
        most,
        const Raising(feeRate: 2000),
        20000,
        null,
      ),
    ]) {
      final b = await Bench.create();
      b.at(testLockHeight);
      final refund = b.refund();
      final paid = testFundedValue - refund.outputs[0].value;
      expect(
        (paid, wraps * 1667),
        (1667000, 123),
        reason: 'the refund pays $paid for 1,667 virtual bytes',
      );
      b.waiting(refund, paid);
      b.node.estimate = estimateOf(estimate);
      final call = raiseSpend(
        b.node,
        b.party(b.payer),
        b.terms,
        refund,
        r,
        b.keep,
        limits: limits,
        fees: b.node,
      );
      if (want != null) {
        final e = await refused(call);
        expect(
          e.isKind(want) && e.transaction == null,
          isTrue,
          reason: '$name: got $e, want $want',
        );
        b.quiet(name);
        continue;
      }
      final got = await call;
      expect(
        testFundedValue - got.outputs[0].value,
        r.feeRate * 1667,
        reason: '$name: the refund pays ${r.feeRate} shors a vB for 1,667',
      );
    }
  });

  // Not in the Go tests: the raise reads the node's figures for the
  // contract's output and the waiting spend's mempool entry only within the
  // range a node holds them in, and refuses any other with nodeReply before
  // the signer is asked: an output value outside 0 to maxMoney, a waiting
  // spend's output below zero or above the output it spends, a size below
  // one virtual byte or at 2^32 or past it, descendants smaller than the
  // spend, and a fee a delta has moved past maxMoney either way.
  test('TestARaiseReadsNoMempoolFigureANodeCannotHold', () async {
    final cases = <(String, (SwapParty, SoqTransaction) Function(Bench))>[
      for (final (name, edit)
          in <(String, MempoolEntry Function(MempoolEntry))>[
            ('a size below zero', (e) => e.copyWith(size: -1)),
            ('a size of zero', (e) => e.copyWith(size: 0)),
            (
              'a size of 2^32',
              (e) => e.copyWith(size: 1 << 32, descendantSize: 1 << 32),
            ),
            (
              'the largest size',
              (e) => e.copyWith(size: maxInt64, descendantSize: maxInt64),
            ),
            (
              'descendants smaller than the claim',
              (e) => e.copyWith(descendantSize: e.size - 1),
            ),
            (
              'descendants of 2^32',
              (e) => e.copyWith(descendantCount: 2, descendantSize: 1 << 32),
            ),
            (
              'descendants of the largest size',
              (e) => e.copyWith(descendantCount: 2, descendantSize: maxInt64),
            ),
            (
              'descendants of the least size',
              (e) =>
                  e.copyWith(descendantCount: 2, descendantSize: -maxInt64 - 1),
            ),
            (
              'descendant fees past maxMoney',
              (e) => e.copyWith(descendantFees: maxMoney + 1),
            ),
            (
              'descendant fees below -maxMoney',
              (e) => e.copyWith(descendantFees: -maxMoney - 1),
            ),
            (
              'the largest descendant fees',
              (e) => e.copyWith(descendantFees: maxInt64),
            ),
            (
              'the least descendant fees',
              (e) => e.copyWith(descendantFees: -maxInt64 - 1),
            ),
            (
              'a modified fee past maxMoney',
              (e) => e.copyWith(modifiedFee: maxMoney + 1),
            ),
            (
              'a modified fee below -maxMoney',
              (e) => e.copyWith(modifiedFee: -maxMoney - 1),
            ),
            (
              'the largest modified fee',
              (e) => e.copyWith(modifiedFee: maxInt64),
            ),
            (
              'the least modified fee',
              (e) => e.copyWith(modifiedFee: -maxInt64 - 1),
            ),
          ])
        (
          'a claim with $name',
          (b) {
            final c = b.claim();
            b.waiting(c, testClaimFee);
            editEntry(b, c.txid(), edit);
            return (b.party(b.payee), c);
          },
        ),
      (
        'a refund with the least modified fee',
        (b) {
          b.at(testLockHeight);
          final r = b.refund();
          b.waiting(r, testRefundFee);
          editEntry(b, r.txid(), (e) => e.copyWith(modifiedFee: -maxInt64 - 1));
          return (b.party(b.payer), r);
        },
      ),
      (
        'a refund with a size of 2^32',
        (b) {
          b.at(testLockHeight);
          final r = b.refund();
          b.waiting(r, testRefundFee);
          editEntry(
            b,
            r.txid(),
            (e) => e.copyWith(size: 1 << 32, descendantSize: 1 << 32),
          );
          return (b.party(b.payer), r);
        },
      ),
      (
        'an output value past maxMoney',
        (b) {
          final c = signedAt(b, maxMoney + 1, maxMoney + 1 - testClaimFee);
          b.node.out = b.node.out!.copyWith(value: maxMoney + 1);
          b.waiting(c, testClaimFee);
          return (b.party(b.payee), c);
        },
      ),
      (
        'an output value below zero',
        (b) {
          final c = signedAt(b, -1, -1 - testClaimFee);
          b.node.out = b.node.out!.copyWith(value: -1);
          b.waiting(c, testClaimFee);
          return (b.party(b.payee), c);
        },
      ),
      (
        'a claim that keeps more than the output',
        (b) {
          final c = signedAt(b, testFundedValue, testFundedValue + 1);
          b.waiting(c, testClaimFee);
          return (b.party(b.payee), c);
        },
      ),
      (
        'a claim that keeps less than zero',
        (b) {
          final c = signedAt(b, testFundedValue, -1);
          b.waiting(c, testClaimFee);
          return (b.party(b.payee), c);
        },
      ),
      (
        'a claim that keeps the least int',
        (b) {
          final c = signedAt(b, testFundedValue, -maxInt64 - 1);
          b.waiting(c, testClaimFee);
          return (b.party(b.payee), c);
        },
      ),
    ];
    for (final (name, setup) in cases) {
      final b = await Bench.create();
      final (party, spend) = setup(b);
      b.node.estimate = estimateOf(20000);
      final e = await refused(
        raiseSpend(
          b.node,
          party,
          b.terms,
          spend,
          const Raising(feeRate: 20000),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.nodeReply) && e.transaction == null,
        isTrue,
        reason: '$name: got $e, want nodeReply',
      );
      b.quiet(name);
    }
  });

  // Not in the Go tests: figures of the node at the ends of the range it
  // holds them in are read as they stand. A waiting child whose fees a
  // delta holds at -maxMoney below a claim held at maxMoney leaves the
  // child the rate for both less what the claim pays, over a child of any
  // size; one whose fee asks more of its replacement than an int holds
  // passes what the raise may pay and is refused with raiseCap; a claim
  // and a child that pay maxMoney together already pay the rate; a refund
  // held at -maxMoney sets no floor above the rate; and a size just below
  // 2^32 asks a fee above the limits. A claim of an output of maxMoney, and one that
  // pays nothing, are raised at the rate. Below a claim that pays nothing,
  // a child whose replacement is asked exactly maxInt64 leaves the raise
  // that to pay under the highest limits, and the node's fee bound refuses
  // it.
  test('TestARaiseOverFeesAtTheEndsOfTheRangePaysTheRate', () async {
    const most = FeeLimits(
      maxFeeShors: maxInt64,
      maxFeeRateShorsPerVB: maxInt64,
    );
    for (final (name, edit, rate, limits, want) in [
      (
        'a child at -maxMoney below a claim at maxMoney',
        (MempoolEntry e) => e.copyWith(
          modifiedFee: maxMoney,
          descendantCount: 2,
          descendantSize: e.size + 1000,
          descendantFees: -maxMoney,
        ),
        20000,
        defaultFeeLimits,
        null,
      ),
      (
        'a child of one virtual byte at -maxMoney below a claim at maxMoney',
        (MempoolEntry e) => e.copyWith(
          modifiedFee: maxMoney,
          descendantCount: 2,
          descendantSize: e.size + 1,
          descendantFees: -maxMoney,
        ),
        20000,
        defaultFeeLimits,
        null,
      ),
      (
        'a claim and its child at -maxMoney',
        (MempoolEntry e) => e.copyWith(
          modifiedFee: -maxMoney,
          descendantCount: 1,
          descendantFees: -maxMoney,
        ),
        20000,
        defaultFeeLimits,
        null,
      ),
      (
        'a child of one virtual byte that pays 10^16',
        (MempoolEntry e) => e.copyWith(
          descendantCount: 2,
          descendantSize: e.size + 1,
          descendantFees: e.modifiedFee + 10000000000000000,
        ),
        10000000000000,
        most,
        SwapErrorKind.raiseCap,
      ),
      (
        'a child below the claim, the two at maxMoney',
        (MempoolEntry e) => e.copyWith(
          descendantCount: 2,
          descendantSize: e.size + 1000,
          descendantFees: maxMoney,
        ),
        20000,
        defaultFeeLimits,
        SwapErrorKind.raised,
      ),
      (
        'a claim of just below 2^32 virtual bytes',
        (MempoolEntry e) =>
            e.copyWith(size: (1 << 32) - 1, descendantSize: (1 << 32) - 1),
        20000,
        defaultFeeLimits,
        SwapErrorKind.txFeeTooHigh,
      ),
    ]) {
      final b = await Bench.create();
      final claim = b.claim();
      b.waiting(claim, testClaimFee);
      editEntry(b, claim.txid(), edit);
      final call = raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        Raising(feeRate: rate),
        b.keep,
        limits: limits,
        fees: b.node,
      );
      if (want != null) {
        final e = await refused(call);
        expect(
          e.isKind(want) && e.transaction == null,
          isTrue,
          reason: '$name: got $e, want $want',
        );
        b.quiet(name);
        continue;
      }
      final child = await call;
      final fee = claim.outputs[0].value - child.outputs[0].value;
      final wantFee = rate * bothSizes(claim, child) - testClaimFee;
      expect(fee, wantFee, reason: '$name: the child pays $fee, want $wantFee');
    }

    final b = await Bench.create();
    b.at(testLockHeight);
    final refund = b.refund();
    b.waiting(refund, testRefundFee);
    editEntry(
      b,
      refund.txid(),
      (e) => e.copyWith(modifiedFee: -maxMoney, descendantFees: -maxMoney),
    );
    final replaced = await raiseSpend(
      b.node,
      b.party(b.payer),
      b.terms,
      refund,
      const Raising(feeRate: 2000),
      b.keep,
      fees: b.node,
    );
    expect(
      testFundedValue - replaced.outputs[0].value,
      2000 * 1667,
      reason: 'a refund held at -maxMoney is replaced at the rate asked',
    );

    // A claim of an output of maxMoney, and a claim that keeps all its
    // output and pays nothing, are raised by a child that pays the rate for
    // both less what the claim pays.
    for (final (name, value, keepsAll) in [
      ('a claim of an output of maxMoney', maxMoney, false),
      ('a claim that pays nothing', testFundedValue, true),
    ]) {
      final b = await Bench.create();
      valueAt(b, value);
      final claim = keepsAll ? signedAt(b, value, value) : b.claim();
      final paid = value - claim.outputs[0].value;
      b.waiting(claim, paid);
      final child = await raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(feeRate: 20000),
        b.keep,
        fees: b.node,
      );
      final fee = claim.outputs[0].value - child.outputs[0].value;
      final wantFee = 20000 * bothSizes(claim, child) - paid;
      expect(fee, wantFee, reason: '$name: the child pays $fee, want $wantFee');
    }

    // Below a claim that pays nothing, a child whose fee asks its
    // replacement for exactly maxInt64 leaves the raise maxInt64 to pay,
    // under the highest limits: the fee is held there and refused by the
    // node's fee bound, as any fee that high is.
    final z = await Bench.create();
    final zero = signedAt(z, testFundedValue, testFundedValue);
    final shape = SoqTransaction(version: txVersion)
      ..addInput(
        txid: zero.txid(),
        vout: 0,
        value: zero.outputs[0].value,
        scriptPubKey: zero.outputs[0].scriptPubKey,
        address: z.payee.address,
      )
      ..addOutput(0, zero.outputs[0].scriptPubKey);
    final own = shape.vsize() + feeMarginVBytes;
    const childSize = 46;
    const children = 411518054020678649;
    expect(
      BigInt.from(children) * BigInt.from(own) ~/ BigInt.from(childSize) +
          BigInt.one,
      BigInt.from(maxInt64),
      reason: 'a child of $own virtual bytes over $children for $childSize',
    );
    z.waiting(zero, 0);
    editEntry(
      z,
      zero.txid(),
      (e) => e.copyWith(
        descendantCount: 2,
        descendantSize: e.size + childSize,
        descendantFees: children,
      ),
    );
    final e = await refused(
      raiseSpend(
        z.node,
        z.party(z.payee),
        z.terms,
        zero,
        const Raising(feeRate: maxInt64),
        z.keep,
        limits: most,
        fees: z.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.txFeeTooHigh) && e.transaction == null,
      isTrue,
      reason: 'a replacement asked at maxInt64: got $e, want txFeeTooHigh',
    );
    z.quiet('a replacement asked at maxInt64');
  });

  // Not in the Go tests: at no rate a claim is raised at bulkFeeRate from
  // the last blocks before the lock height on, at every tip and lock
  // height a node and the terms hold. With a lock height of 8 or less and a
  // tip near the end of the range, the lock height less the tip passes the
  // range of an int; the claim is far past its lock height and is raised at
  // bulkFeeRate. Before the last blocks it is raised at the estimate.
  test('TestARaiseAtNoRatePaysTheBulkRatePastALowLockHeight', () async {
    const estimate = 20000;
    for (final (name, lock, tip, depth, want) in [
      ('a lock height of 1 at the highest tip', 1, maxInt64, 0, bulkFeeRate),
      ('a lock height of 5 at the highest tip', 5, maxInt64, 0, bulkFeeRate),
      ('a lock height of 8 at the highest tip', 8, maxInt64, 0, bulkFeeRate),
      ('a lock height of 9 at the highest tip', 9, maxInt64, 0, bulkFeeRate),
      (
        'a lock height of 1 at the highest tip and depth',
        1,
        maxInt64,
        maxInt64,
        bulkFeeRate,
      ),
      ('a lock height of 1 at a tip of zero', 1, 0, 0, bulkFeeRate),
      (
        'the highest lock height at the highest tip',
        499999999,
        maxInt64,
        0,
        bulkFeeRate,
      ),
      ('the highest lock height at a tip of zero', 499999999, 0, 0, estimate),
    ]) {
      final b = await Bench.create();
      valueAt(b, 50 * shorsPerSoq);
      final p = b.p.copyWith(lockHeight: lock);
      b.terms = b.terms.copyWith(params: p, depth: depth);
      b.node.out = b.node.out!.copyWith(
        scriptPubKeyHex: bytesToHex(p.outputScript()),
      );
      final claim = buildClaim(
        params: p,
        funded: b.funded,
        preimage: b.preimage,
        payToAddress: b.payee.address,
        feeRateShorsPerVB: testFeeRate,
        signer: b.m,
        signerAddress: b.payee.address,
        verifier: b.verifier,
      );
      final paid = 50 * shorsPerSoq - claim.outputs[0].value;
      b.waiting(claim, paid);
      b.node.estimate = estimateOf(estimate);
      b.at(tip);
      final child = await raiseSpend(
        b.node,
        b.party(b.payee),
        b.terms,
        claim,
        const Raising(),
        b.keep,
        fees: b.node,
      );
      final fee = claim.outputs[0].value - child.outputs[0].value;
      final wantFee = want * bothSizes(claim, child) - paid;
      expect(
        fee,
        wantFee,
        reason:
            '$name (lock $lock, tip $tip): the child pays $fee, want '
            '$wantFee at $want shors a vB',
      );
    }
  });

  // Not in the Go tests: the low ends of the range a node holds its figures
  // in are read as they stand. A claim that keeps nothing of its output
  // already pays the rate and is not raised, and a claim of an output of
  // zero is refused as a payment of zero is, not as a reply of the node.
  test('TestARaiseReadsTheLowEndsOfTheRangeAsTheyStand', () async {
    for (final (name, value, kept, want) in [
      ('a claim that keeps nothing', testFundedValue, 0, SwapErrorKind.raised),
      ('a claim of an output of zero', 0, 0, SwapErrorKind.txInvalidAmount),
    ]) {
      final b = await Bench.create();
      b.node.out = b.node.out!.copyWith(value: value);
      final claim = signedAt(b, value, kept);
      b.waiting(claim, value - kept);
      final e = await refused(
        raiseSpend(
          b.node,
          b.party(b.payee),
          b.terms,
          claim,
          const Raising(feeRate: 20000),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) && !e.isKind(SwapErrorKind.nodeReply),
        isTrue,
        reason: '$name: got $e, want $want',
      );
      b.quiet(name);
    }
  });
}
