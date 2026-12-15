// htlc/public_secret_test.go at SDK 6f003755e: the claim of a payee whose
// secret is already public, sent inside the margin and over a waiting
// spend. TestTheReplacementFloorIsTheLeastRateTheNodeTakes is in
// replacement_floor_test.dart, and
// TestARaiseAtNoRatePaysTheBulkRateInTheLastBlocks in raise_test.dart.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/inputs.dart';
import 'support/world.dart';

/// The estimate the replacement cases read: the recommended rate.
const FeeEstimate recommended = FeeEstimate(
  nodeRate: recommendedFeeRate,
  rate: recommendedFeeRate,
  blocks: 2,
);

void main() {
  // A payee whose claim the lane held out until the margin was gone, with
  // its secret already public, is refused by claimContract.
  // claimPublicSecret sends for that payee while the output is unspent:
  // inside the margin, at the lock height and past it.
  test('TestAPayeeWithAPublicSecretSendsInsideTheMargin', () async {
    for (final tip in [
      // One block inside the margin.
      testLockHeight - testDepth - defaultInclusion + 1,
      testLockHeight - testDepth,
      testLockHeight - 1,
      testLockHeight,
      testLockHeight + 50,
    ]) {
      final b = await Bench.create();
      b.at(tip);
      final s = SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate);
      final e = await refusal(
        claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          s,
          defaultInclusion,
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.lockTooNear),
        isTrue,
        reason:
            'tip $tip: claimContract got $e, want lockTooNear: the secret '
            'is private for claimContract',
      );
      b.quiet('claimContract inside the margin');

      final claim = await claimPublicSecret(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        s,
        b.keep,
        fees: b.node,
      );
      expect(
        () => verifySpend(claim, b.p, testFundedValue, b.verifier),
        returnsNormally,
        reason: 'tip $tip: the claim verifies',
      );
      expect(
        b.record.length == 1 &&
            b.node.sent.length == 1 &&
            b.node.sent[0] == claim.serializeHex(),
        isTrue,
        reason:
            'tip $tip: ${b.record.length} records and '
            '${b.node.sent.length} broadcasts, want the claim recorded and '
            'sent once',
      );
    }
  });

  // Past the lock height the payer's refund may already wait in the
  // mempool. It signals replacement, so the payee's claim replaces it:
  // claimPublicSecret reads the output from the blocks alone, reads the
  // waiting refund from the node, and pays what the node asks of a
  // replacement, at no rate and at a rate below that. claimContract reads
  // the mempool too and refuses.
  test('TestAPayeeWithAPublicSecretSendsOverAWaitingRefund', () async {
    // The refund's rate, whether the node holds it in its largest relayed
    // form, the claim's rate (zero takes the estimate), and the size the
    // node holds the refund at, paying 2,000 a vB, when set.
    for (final (name, rate, largest, asked, heldAt) in [
      (
        'a refund at the recommended rate, the claim at no rate',
        recommendedFeeRate,
        false,
        0,
        0,
      ),
      (
        'the same, the refund held in its largest form',
        recommendedFeeRate,
        true,
        0,
        0,
      ),
      (
        'a refund at 5,000, the claim asked at 1,000',
        5000,
        false,
        testFeeRate,
        0,
      ),
      ('a refund at 50,000, the claim at no rate', 50000, false, 0, 0),
      (
        'a refund of further inputs, 3,000 virtual bytes at 2,000, the claim '
            'at no rate',
        recommendedFeeRate,
        false,
        0,
        3000,
      ),
    ]) {
      final b = await Bench.create();
      b.at(testLockHeight + 1);
      b.node.mempoolSpends = true;
      b.node.estimate = recommended;
      final refund = buildRefund(
        params: b.p,
        funded: b.funded,
        payToAddress: b.payer.address,
        feeRateShorsPerVB: rate,
        signer: b.m,
        signerAddress: b.payer.address,
        verifier: b.verifier,
      );
      var spender = held(
        refund,
        testFundedValue - refund.outputs[0].value,
        largest: largest,
      );
      if (heldAt > 0) {
        spender = spender.copyWith(
          entry: spender.entry.copyWith(
            size: heldAt,
            descendantSize: heldAt,
            fee: 2000 * heldAt,
            modifiedFee: 2000 * heldAt,
            descendantFees: 2000 * heldAt,
          ),
        );
      }
      b.node.spender = spender;
      final claim = await claimPublicSecret(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: asked),
        b.keep,
        fees: b.node,
      );
      final entry = spender.entry;
      final fee = testFundedValue - claim.outputs[0].value;
      expect(
        nodeTakesReplacement(fee, claim.vsize(), entry),
        isTrue,
        reason:
            '$name: the claim pays $fee for ${claim.vsize()} virtual bytes, '
            'and the node keeps the refund of ${entry.fee} for ${entry.size}',
      );
      if (asked == 0 || rate > asked) {
        final priced = largestForm(claim).vsize() + feeMarginVBytes;
        expect(
          floorRule(fee - priced, priced, claim.vsize(), entry),
          isFalse,
          reason:
              '$name: the claim pays $fee, one shor a vB more than the '
              'floor would',
        );
      }
      expect(b.node.sent, [
        claim.serializeHex(),
      ], reason: '$name: the claim is sent');
      expect(
        b.node.withMempool,
        [false, true],
        reason:
            '$name: the output is read from the blocks alone, then with the '
            'mempool',
      );
      expect(
        b.node.spenderLeast,
        leastSpendVSize,
        reason: '$name: the waiting spend is read from $leastSpendVSize vB',
      );
    }

    // Not in the Go test: the waiting refund is read as the spend of the
    // outpoint whatever the case of the id the caller names, and a record
    // that refuses the claim stops the broadcast with the claim beside the
    // refusal.
    Future<Bench> overRefund() async {
      final b = await Bench.create();
      b.at(testLockHeight + 1);
      b.node.mempoolSpends = true;
      b.node.estimate = recommended;
      final refund = b.refund();
      b.node.spender = held(
        refund,
        testFundedValue - refund.outputs[0].value,
        largest: false,
      );
      return b;
    }

    var c = await overRefund();
    final upper = await claimPublicSecret(
      c.node,
      c.party(c.payee),
      c.terms,
      c.funded.txid.toUpperCase(),
      c.funded.vout,
      c.preimage,
      SwapSpend(payToAddress: c.payee.address),
      c.keep,
      fees: c.node,
    );
    expect(c.node.sent, [
      upper.serializeHex(),
    ], reason: 'the id in upper case: the claim is sent');

    c = await overRefund();
    final full = Exception('disk full');
    final refused = await refusal(
      claimPublicSecret(
        c.node,
        c.party(c.payee),
        c.terms,
        c.funded.txid,
        c.funded.vout,
        c.preimage,
        SwapSpend(payToAddress: c.payee.address),
        (_, _) => throw full,
        fees: c.node,
      ),
    );
    expect(
      refused.isKind(SwapErrorKind.record) &&
          refused.transaction != null &&
          c.node.sent.isEmpty,
      isTrue,
      reason:
          'a refusing record: got $refused, transaction returned '
          '${refused.transaction != null}, ${c.node.sent.length} broadcasts; '
          'want record, the claim and nothing sent',
    );

    final b = await Bench.create();
    b.at(testLockHeight - testDepth - defaultInclusion);
    b.node.mempoolSpends = true;
    final e = await refusal(
      claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
        defaultInclusion,
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.notFunded),
      isTrue,
      reason: 'claimContract with a spend in the mempool: got $e',
    );
    b.quiet('claimContract with a spend in the mempool');
  });

  // A payer can sign its refund with sequence 0xfffffffe, which does not
  // signal replacement. From node 2.7.0 a mempool spend of a witness
  // version 6 output that sets a lock time has no opt-out from replacement
  // while the version 6 rules run, and a refund sets its lock time to pass
  // the script. claimPublicSecret replaces that refund as it replaces one
  // that signals: at the lock height and past it, at no rate and at a rate
  // below what the node asks. The node reads the sequence and the lock
  // time and not the kind of the spend, so a claim in another form is
  // replaced as well when it sets a lock time, or signals with none.
  test('TestAPublicSecretClaimReplacesARefundThatDoesNotSignal', () async {
    SoqTransaction refund(Bench b) => b.refund();
    SoqTransaction claim(Bench b) => b.claim();
    // The claim's rate: zero takes the estimate.
    for (final (name, tip, spend, sequence, lockTime, asked) in [
      (
        'a refund at the lock height, the claim at no rate',
        testLockHeight,
        refund,
        claimSequence,
        testLockHeight,
        0,
      ),
      (
        'a refund past the lock height, the claim asked at its own rate',
        testLockHeight + 1,
        refund,
        claimSequence,
        testLockHeight,
        testFeeRate,
      ),
      (
        'a refund under a later lock time',
        testLockHeight + 9,
        refund,
        claimSequence,
        testLockHeight + 9,
        0,
      ),
      (
        'a refund under a lock time of 1',
        testLockHeight,
        refund,
        claimSequence,
        1,
        0,
      ),
      (
        'a claim in another form, which sets a lock time',
        testLockHeight - 1,
        claim,
        claimSequence,
        testLockHeight - 1,
        0,
      ),
      (
        'a claim in another form, which signals and sets no lock time',
        testLockHeight - 1,
        claim,
        refundSequence,
        0,
        0,
      ),
    ]) {
      final b = await Bench.create();
      b.at(tip);
      b.node.mempoolSpends = true;
      b.node.estimate = recommended;
      final waiting = reformed(spend(b), sequence, lockTime);
      final spender = held(
        waiting,
        testFundedValue - waiting.outputs[0].value,
        largest: false,
      );
      b.node.spender = spender;
      final got = await claimPublicSecret(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: asked),
        b.keep,
        fees: b.node,
      );
      expect(
        () => verifySpend(got, b.p, testFundedValue, b.verifier),
        returnsNormally,
        reason: '$name: the claim verifies',
      );
      final entry = spender.entry;
      final fee = testFundedValue - got.outputs[0].value;
      expect(
        nodeTakesReplacement(fee, got.vsize(), entry),
        isTrue,
        reason:
            '$name: the claim pays $fee for ${got.vsize()} virtual bytes, '
            'and the node keeps the waiting spend of ${entry.fee} for '
            '${entry.size}',
      );
      final priced = largestForm(got).vsize() + feeMarginVBytes;
      expect(
        floorRule(fee - priced, priced, got.vsize(), entry),
        isFalse,
        reason:
            '$name: the claim pays $fee, one shor a vB more than the floor '
            'would',
      );
      expect(
        b.record.length == 1 &&
            b.node.sent.length == 1 &&
            b.node.sent[0] == got.serializeHex(),
        isTrue,
        reason:
            '$name: ${b.record.length} records and ${b.node.sent.length} '
            'broadcasts, want the claim recorded and sent once',
      );
    }
  });

  // The claim of a public secret cannot replace every waiting spend: a
  // claim, which neither signals replacement nor sets a lock time, a
  // refund whose fees leave the claim's output below its floor, and one
  // whose rate passes the claim's ceiling. Each is refused with
  // noReplacement and nothing is recorded or sent. The lock time decides
  // and not the kind of the spend: a refund's bytes with a lock time of
  // zero and no signal are refused like a claim. A spend the node names
  // that does not spend the output is a transient answer.
  test('TestAPublicSecretClaimRefusesWhatItCannotReplace', () async {
    final cases = <(String, MempoolSpend? Function(Bench), SwapErrorKind)>[
      (
        'a waiting claim',
        (b) {
          final claim = b.claim();
          return held(
            claim,
            testFundedValue - claim.outputs[0].value,
            largest: false,
          );
        },
        SwapErrorKind.noReplacement,
      ),
      (
        "a refund's bytes with no signal and a lock time of zero",
        (b) {
          final refund = reformed(b.refund(), claimSequence, 0);
          return held(
            refund,
            testFundedValue - refund.outputs[0].value,
            largest: false,
          );
        },
        SwapErrorKind.noReplacement,
      ),
      (
        'a refund that does not signal, whose fees leave the claim below its '
            'floor',
        (b) {
          final refund = reformed(b.refund(), claimSequence, testLockHeight);
          return held(
            refund,
            testFundedValue - 2 * softDustLimit,
            largest: false,
          );
        },
        SwapErrorKind.noReplacement,
      ),
      (
        "a refund whose fees leave the claim below its floor",
        (b) {
          final refund = b.refund();
          return held(
            refund,
            testFundedValue - 2 * softDustLimit,
            largest: false,
          );
        },
        SwapErrorKind.noReplacement,
      ),
      (
        "a refund above the claim's ceiling",
        (b) {
          final refund = b.refund();
          return held(
            refund,
            3 * defaultFeeLimits.maxFeeRateShorsPerVB ~/ 2 * refund.vsize(),
            largest: false,
          );
        },
        SwapErrorKind.noReplacement,
      ),
      (
        'a transaction that spends another output',
        (b) {
          final refund = b.refund();
          final w = held(
            refund,
            testFundedValue - refund.outputs[0].value,
            largest: false,
          );
          final other = refund.clone();
          bumpVout(other, 0);
          return w.copyWith(hex: other.serializeHex());
        },
        SwapErrorKind.transient,
      ),
      ('no transaction read', (_) => null, SwapErrorKind.transient),
      // Not in the Go test: an entry of no size is a transient answer, and
      // bytes that are no transaction keep the reader's refusal.
      (
        'a waiting refund the node gives at a size of zero',
        (b) {
          final refund = b.refund();
          final w = held(
            refund,
            testFundedValue - refund.outputs[0].value,
            largest: false,
          );
          return w.copyWith(entry: w.entry.copyWith(size: 0));
        },
        SwapErrorKind.transient,
      ),
      (
        'bytes that are no transaction',
        (b) {
          final refund = b.refund();
          return held(
            refund,
            testFundedValue - refund.outputs[0].value,
            largest: false,
          ).copyWith(hex: '00');
        },
        SwapErrorKind.txMalformed,
      ),
    ];
    // Not in the Go test: what the read of the waiting spend refuses is
    // refused before the signer is asked. A claim over a spend it cannot
    // pay the floor of is signed once at its own rate first.
    const unsigned = {
      'a waiting claim',
      "a refund's bytes with no signal and a lock time of zero",
      'a transaction that spends another output',
      'no transaction read',
      'a waiting refund the node gives at a size of zero',
      'bytes that are no transaction',
    };
    for (final (name, setup, want) in cases) {
      final b = await Bench.create();
      b.at(testLockHeight + 1);
      b.node.mempoolSpends = true;
      b.node.spender = setup(b);
      final e = await refusal(
        claimPublicSecret(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) &&
            e.transaction == null &&
            b.record.isEmpty &&
            b.node.sent.isEmpty,
        isTrue,
        reason:
            '$name: got $e (transaction returned: ${e.transaction != null}, '
            '${b.record.length} records, ${b.node.sent.length} broadcasts), '
            'want $want and nothing sent',
      );
      if (unsigned.contains(name)) {
        expect(
          b.signer.signs,
          0,
          reason: '$name: ${b.signer.signs} signatures before the refusal',
        );
      }
    }
  });

  // claimPublicSecret keeps every check of claimContract but the margin,
  // each before the signer: the output unspent in a block, its script,
  // value and depth, the party, the secret and the destination.
  test('TestClaimPublicSecretRefusesBeforeTheSignerIsAsked', () async {
    final cases =
        <(String, (SwapParty, Uint8List) Function(Bench), SwapErrorKind)>[
          (
            'an output a block spends',
            (b) {
              b.node.out = null;
              return (b.party(b.payee), b.preimage);
            },
            SwapErrorKind.notFunded,
          ),
          (
            'an output below the depth',
            (b) {
              editOut(b, (o) => o.copyWith(confirmations: testDepth - 1));
              return (b.party(b.payee), b.preimage);
            },
            SwapErrorKind.shallow,
          ),
          (
            'an output of less than the amount',
            (b) {
              editOut(b, (o) => o.copyWith(value: testFundedValue - 1));
              return (b.party(b.payee), b.preimage);
            },
            SwapErrorKind.fundedOutput,
          ),
          (
            'another secret',
            (b) {
              final p = Uint8List.fromList(b.preimage);
              p[0] ^= 1;
              return (b.party(b.payee), p);
            },
            SwapErrorKind.preimage,
          ),
          (
            'the payer',
            (b) => (b.party(b.payer), b.preimage),
            SwapErrorKind.wrongKey,
          ),
          (
            'a node on another chain',
            (b) {
              editInfo(b, (i) => i.copyWith(chain: 'stagenet'));
              return (b.party(b.payee), b.preimage);
            },
            SwapErrorKind.wrongChain,
          ),
        ];
    for (final (name, setup, want) in cases) {
      final b = await Bench.create();
      b.at(testLockHeight + 1);
      final (party, preimage) = setup(b);
      final e = await refusal(
        claimPublicSecret(
          b.node,
          party,
          b.terms,
          b.funded.txid,
          b.funded.vout,
          preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) && e.transaction == null,
        isTrue,
        reason:
            '$name: got $e (transaction returned: ${e.transaction != null}), '
            'want $want',
      );
      b.quiet(name);
    }
  });

  // Not in the Go tests: claimPublicSecret reads the output from the
  // blocks alone, then with the mempool to find a waiting spend, and builds
  // its claim on the first read. An outpoint's value and script are fixed
  // by its transaction id, so a second read that gives another value or
  // another script is refused with fundedOutput before the signer is
  // asked: nothing is signed, recorded or sent. A second read at another
  // depth is no refusal.
  test('TestAPublicSecretClaimSignsNothingWhenTheSecondReadDiffers', () async {
    TxOut same(TxOut o) => o;
    TxOut more(TxOut o) => o.copyWith(value: testFundedValue + 7);
    final cases =
        <(String, TxOut Function(TxOut), TxOut Function(TxOut), bool)>[
          ('the first read is 7 shors above the second', more, same, false),
          ('the second read is 7 shors above the first', same, more, false),
          (
            'the second read is another contract',
            same,
            (o) => o.copyWith(scriptPubKeyHex: '5620${'00' * 32}'),
            false,
          ),
          (
            'the second read is one confirmation deeper',
            same,
            (o) => o.copyWith(confirmations: o.confirmations + 1),
            true,
          ),
        ];
    for (final (name, first, second, sent) in cases) {
      final b = await Bench.create();
      b.at(testLockHeight + 1);
      final once = first(b.node.out!);
      final again = second(b.node.out!);
      b.node
        ..out = once
        ..outAgain = again;
      final call = claimPublicSecret(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
        b.keep,
        fees: b.node,
      );
      if (sent) {
        final claim = await call;
        expect(
          () => verifySpend(claim, b.p, once.value, b.verifier),
          returnsNormally,
          reason: '$name: the claim verifies',
        );
        expect(b.node.sent, [
          claim.serializeHex(),
        ], reason: '$name: the claim is sent');
        continue;
      }
      final e = await refusal(call);
      expect(
        e.isKind(SwapErrorKind.fundedOutput) && e.transaction == null,
        isTrue,
        reason:
            '$name: got $e (transaction returned: ${e.transaction != null}), '
            'want fundedOutput',
      );
      b.quiet(name);
      expect(
        b.node.withMempool,
        [false, true],
        reason:
            '$name: the output is read from the blocks alone, then with the '
            'mempool',
      );
      if (once.value != again.value) {
        final text = e.toString();
        expect(
          text.contains('${once.value}') && text.contains('${again.value}'),
          isTrue,
          reason: '$name: the refusal names both values: $e',
        );
      }
      holdsNoItem(name, e, [b.preimage]);
    }
  });
}
