// The other chain's leg of the swap guide's task 7: the interface and the
// stand-in that answers it with a second contract on Soqucoin. No Go test
// has this form. The SDK's leg (package otherchain at SDK 6f003755e) is
// not ported, and its tests come with its port. These hold the stand-in to
// what it claims: each operation is the node call of the same name, a
// refusal of that call is the leg's refusal with it as the cause, and a
// transaction that was signed before a refusal is named.
import 'dart:typed_data';

import 'package:soq_swap/lockpair.dart';
import 'package:soq_swap/other_chain.dart';
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/fake_node.dart';
import 'support/funding.dart';
import 'support/matchers.dart';
import 'support/world.dart';

/// The stand-in leg of [who] on the bench: the bench's node, record, clock
/// and value lines, and the stub as its fee source unless [fees] is given.
SoqStandInLeg legOf(
  Bench b,
  Party who, {
  FeeSource fees = const FixedFeeSource(),
  StandInInputs? inputs,
  Signer? signer,
}) => SoqStandInLeg(
  node: b.node,
  fees: fees,
  party: b.party(who, signer: signer),
  inputs: inputs ?? (_) => b.fundingInputs(),
  line30: testLine30,
  line120: testLine120,
  record: b.keep,
  now: () => b.clock,
);

/// The leg's form of the parameters [p]: the payee claims and the payer
/// refunds.
LegContract contractOf(V6Params p) => LegContract(
  secretHash: p.hash,
  claimKeyHash: p.payeeKeyHash,
  refundKeyHash: p.payerKeyHash,
  lockHeight: p.lockHeight,
);

/// The bench's funded output as the leg names it.
LegOutPoint fundedOf(Bench b) => LegOutPoint(b.funded.txid, b.funded.vout);

/// The lock an audit of the bench's output returns, built by hand.
LegLock lockOf(Bench b, {LegContract? contract, int? value, int? tip}) =>
    LegLock(
      chain: LockChain.soqucoin,
      contract: contract ?? contractOf(b.p),
      outPoint: fundedOf(b),
      value: value ?? testFundedValue,
      tip: tip ?? testTip,
      readAt: b.clock,
      depth: testDepth,
    );

/// What [call] throws, which must be an [OtherChainException].
Future<OtherChainException> legRefusal(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! OtherChainException) fail('not an OtherChainException: $e');
  return e;
}

/// Whether the cause of [e] is a refusal of the node calls of [kind].
bool causedBy(OtherChainException e, SwapErrorKind kind) {
  final cause = e.cause;
  return cause is SwapException && cause.isKind(kind);
}

/// The blocks from [from] to [to], empty but for [spend] at [at].
Map<int, String> blocksWith(int from, int to, int at, BlockSpend spend) => {
  for (var h = from; h <= to; h++)
    h: h == at ? blockJson([spend]) : blockJson(),
};

void main() {
  // The audit, the claim, the refund and the two readings: each is the
  // node call on the bench's contract, and gives what that call gives.
  test('TestEachOperationOfTheStandInIsTheNodeCall', () async {
    final b = await Bench.create();
    final contract = contractOf(b.p);
    final payee = legOf(b, b.payee);
    expect(payee.keyHash(), b.payee.keyHash);
    expect(await payee.tip(), testTip);

    final lock = await payee.audit(contract, testFundedValue, fundedOf(b), 40);
    expect(lock, lockOf(b));
    expect(lock.chain, LockChain.soqucoin);
    expect(
      lock.asInitiator(inclusion: 12),
      SwapLock(
        chain: LockChain.soqucoin,
        lockHeight: testLockHeight,
        tip: testTip,
        readAt: b.clock,
        depth: testDepth,
        inclusion: 12,
      ),
    );
    b.quiet('an audit');

    // The claim: the builder's claim at the floor of the rule, paid to the
    // party, recorded and then sent.
    final claimed = await payee.claim(lock, b.preimage, 10);
    expect(claimed, b.claim().txid());
    expect(b.node.ids, [claimed]);
    final claim = deserializeTransactionHex(b.node.sent.single);
    expect(claim.outputs.single.value, testFundedValue - testClaimFee);
    expect(claim.outputs.single.scriptPubKey, b.payee.paymentScript);
    expect(claim.lockTime, 0);
    expect(b.record.single, '$claimed ${b.node.sent.single}');
    // The bytes sent carry no value and no script of the output they
    // spend: the audit read both, and the signature commits to them.
    claim.inputs[0]
      ..value = testFundedValue
      ..scriptPubKey = b.p.outputScript();
    verifySpend(claim, b.p, testFundedValue, b.verifier);

    // The refund, by the payer's leg, from the lock height on.
    final r = await Bench.create();
    r.at(testLockHeight);
    final payer = legOf(r, r.payer);
    expect(payer.keyHash(), r.payer.keyHash);
    final refunded = await payer.refund(lockOf(r));
    expect(refunded, r.refund().txid());
    expect(r.node.ids, [refunded]);
    final refund = deserializeTransactionHex(r.node.sent.single);
    expect(refund.outputs.single.value, testFundedValue - testRefundFee);
    expect(refund.outputs.single.scriptPubKey, r.payer.paymentScript);
    expect(refund.lockTime, testLockHeight);
    expect(r.record.single, '$refunded ${r.node.sent.single}');

    // The secret: the search of the blocks from the reorganisation depth
    // below the tip the lock was read at.
    final s = await Bench.create();
    final shown = s.claim();
    s.at(testTip + 3);
    s.node.blocks = blocksWith(
      testTip - maxReorgDepth,
      testTip + 3,
      testTip + 2,
      (txid: shown.txid(), spent: s.funded, witness: shown.inputs[0].witness),
    );
    expect(await legOf(s, s.payer).readSecret(lockOf(s)), s.preimage);
    expect(s.node.read.first, testTip - maxReorgDepth);
    expect(s.node.read.last, testTip + 2);
    s.quiet('a read of the secret');

    // A lock read near the start of a chain is searched from its first
    // block.
    final g = await Bench.create();
    g.at(9);
    g.node.blocks = blocksWith(0, 9, 4, (
      txid: shown.txid(),
      spent: g.funded,
      witness: shown.inputs[0].witness,
    ));
    expect(await legOf(g, g.payer).readSecret(lockOf(g, tip: 7)), g.preimage);
    expect(g.node.read, [0, 1, 2, 3, 4]);
  });

  // The party that funds first states no other lock, and the party that
  // funds second states the initiator's: the two roles of fundContract,
  // each its own operation. The funding pays the amount to output 0 and
  // the change to the party, at the fee source's rate.
  test('TestTheStandInFundsByRole', () async {
    final first = await Bench.create();
    final p = first.p.copyWith(lockHeight: testTip + 600);
    final contract = contractOf(p);
    final lock = await legOf(
      first,
      first.payer,
    ).fundFirst(contract, testFundedValue);
    final funding = deserializeTransactionHex(first.node.sent.single);
    expect(
      lock,
      LegLock(
        chain: LockChain.soqucoin,
        contract: contract,
        outPoint: LegOutPoint(funding.txid(), 0),
        value: testFundedValue,
        tip: testTip,
        readAt: first.clock,
        depth: testDepth,
      ),
    );
    expect(first.node.ids, [funding.txid()]);
    expect(first.record.single, '${funding.txid()} ${first.node.sent.single}');
    expect(funding.outputs[0].value, testFundedValue);
    expect(funding.outputs[0].scriptPubKey, p.outputScript());
    expect(funding.outputs[1].scriptPubKey, first.payer.paymentScript);
    expect(
      2 * testFundedValue - funding.outputs[0].value - funding.outputs[1].value,
      recommendedFeeRate * (funding.vsize() + feeMarginVBytes),
    );

    // Second, against a Litecoin lock: (600 + 10) * 90 + 3,600 seconds on
    // this side, so 506 blocks on Litecoin pass and 505 do not
    // (lock_pair_test.dart).
    final second = await Bench.create();
    final funded = await legOf(
      second,
      second.payer,
    ).fundSecond(contract, testFundedValue, litecoinLock(second, 506));
    expect(second.node.ids, [funded.outPoint.txid]);
    expect(funded.outPoint.index, 0);

    final late = await Bench.create();
    final e = await legRefusal(
      legOf(
        late,
        late.payer,
      ).fundSecond(contract, testFundedValue, litecoinLock(late, 505)),
    );
    expect(causedBy(e, SwapErrorKind.pair), isTrue, reason: '$e');
    expect(e.txid, '');
    late.quiet('a second funding whose lock ends too late');

    // The initiator's lock is counted from the time it was read to the
    // leg's clock: 506 blocks leave 60 seconds, so a lock read 60 seconds
    // ago passes and one read 61 seconds ago does not.
    for (final (seconds, passes) in [(60, true), (61, false)]) {
      final b = await Bench.create();
      final read = litecoinLock(b, 506);
      b.clock = b.clock.add(Duration(seconds: seconds));
      final fund = legOf(
        b,
        b.payer,
      ).fundSecond(contract, testFundedValue, read);
      if (passes) {
        await fund;
        expect(b.node.sent, hasLength(1), reason: '$seconds seconds');
        continue;
      }
      final stale = await legRefusal(fund);
      expect(causedBy(stale, SwapErrorKind.pair), isTrue, reason: '$stale');
      b.quiet('a second funding against a lock read $seconds seconds ago');
    }

    // The inputs are asked for the amount, and what they throw is the
    // leg's refusal.
    final asked = <int>[];
    final i = await Bench.create();
    await legOf(
      i,
      i.payer,
      inputs: (amount) {
        asked.add(amount);
        return i.fundingInputs();
      },
    ).fundFirst(contract, testFundedValue);
    expect(asked, [testFundedValue]);
    const none = FormatException('no outputs');
    final n = await Bench.create();
    final without = await legRefusal(
      legOf(
        n,
        n.payer,
        inputs: (_) => throw none,
      ).fundFirst(contract, testFundedValue),
    );
    expect(identical(without.cause, none), isTrue, reason: '$without');
    n.quiet('a funding with no inputs');
  });

  // A funding whose lock height the tip leaves the depth or fewer blocks
  // before is one no audit at the depth can pass with a block left. The
  // stand-in refuses it before it signs, as the SDK's leg does
  // (otherchain.Participate, ErrLockTooNear), in either role.
  test('TestTheStandInRefusesAFundingNoAuditCanPass', () async {
    for (final (left, passes) in [
      (1, false),
      (testDepth, false),
      (testDepth + 1, true),
    ]) {
      for (final second in [false, true]) {
        final b = await Bench.create();
        final contract = contractOf(b.p.copyWith(lockHeight: testTip + left));
        final leg = legOf(b, b.payer);
        final fund = second
            ? leg.fundSecond(contract, testFundedValue, litecoinLock(b, 5000))
            : leg.fundFirst(contract, testFundedValue);
        final name = '$left blocks before the lock height, second $second';
        if (passes) {
          await fund;
          expect(b.node.sent, hasLength(1), reason: name);
          continue;
        }
        final e = await legRefusal(fund);
        expect(causedBy(e, SwapErrorKind.lockTooNear), isTrue, reason: '$e');
        b.quiet(name);
      }
    }
  });

  // What the node call refuses the leg refuses: the call's refusal is the
  // cause, nothing was signed, and no transaction is named.
  test('TestTheStandInRefusesWhatTheNodeCallRefuses', () async {
    final cases = <(String, SwapErrorKind, Future<Object?> Function(Bench b))>[
      (
        'an audit of another script',
        SwapErrorKind.fundedOutput,
        (b) {
          editOut(b, (o) => o.copyWith(scriptPubKeyHex: '51'));
          return legOf(
            b,
            b.payee,
          ).audit(contractOf(b.p), testFundedValue, fundedOf(b), 1);
        },
      ),
      (
        'an audit of a lower value',
        SwapErrorKind.fundedOutput,
        (b) => legOf(
          b,
          b.payee,
        ).audit(contractOf(b.p), testFundedValue + 1, fundedOf(b), 1),
      ),
      (
        'an audit above the depth',
        SwapErrorKind.shallow,
        (b) {
          editOut(b, (o) => o.copyWith(confirmations: testDepth - 1));
          return legOf(
            b,
            b.payee,
          ).audit(contractOf(b.p), testFundedValue, fundedOf(b), 1);
        },
      ),
      (
        'an audit asked for no blocks before the lock height',
        SwapErrorKind.lockTooNear,
        (b) => legOf(
          b,
          b.payee,
        ).audit(contractOf(b.p), testFundedValue, fundedOf(b), 0),
      ),
      (
        'an audit by a key the contract does not name',
        SwapErrorKind.wrongKey,
        (b) => legOf(
          b,
          b.stranger,
        ).audit(contractOf(b.p), testFundedValue, fundedOf(b), 1),
      ),
      (
        'an audit of an amount no claim can spend',
        SwapErrorKind.txBelowDust,
        (b) => legOf(
          b,
          b.payee,
        ).audit(contractOf(b.p), minAmount - 1, fundedOf(b), 1),
      ),
      (
        'a funding by the payee',
        SwapErrorKind.wrongKey,
        (b) => legOf(b, b.payee).fundFirst(contractOf(b.p), testFundedValue),
      ),
      (
        'a claim by the payer',
        SwapErrorKind.wrongKey,
        (b) => legOf(b, b.payer).claim(lockOf(b), b.preimage, 10),
      ),
      (
        'a claim with another secret',
        SwapErrorKind.preimage,
        (b) => legOf(b, b.payee).claim(lockOf(b), Uint8List(32), 10),
      ),
      (
        'a claim with no block for it',
        SwapErrorKind.lockTooNear,
        (b) => legOf(b, b.payee).claim(lockOf(b), b.preimage, 0),
      ),
      (
        'a claim too near the lock height',
        SwapErrorKind.lockTooNear,
        (b) {
          b.at(testLockHeight - testDepth - 9);
          return legOf(b, b.payee).claim(lockOf(b), b.preimage, 10);
        },
      ),
      (
        'a claim of a lock whose value the node does not hold',
        SwapErrorKind.fundedOutput,
        (b) => legOf(
          b,
          b.payee,
        ).claim(lockOf(b, value: testFundedValue + 1), b.preimage, 10),
      ),
      (
        'a refund below the lock height',
        SwapErrorKind.beforeLockHeight,
        (b) {
          b.at(testLockHeight - 1);
          return legOf(b, b.payer).refund(lockOf(b));
        },
      ),
      (
        'a refund by the payee',
        SwapErrorKind.wrongKey,
        (b) {
          b.at(testLockHeight);
          return legOf(b, b.payee).refund(lockOf(b));
        },
      ),
      (
        'a read of the secret with no spend',
        SwapErrorKind.noSpend,
        (b) {
          b.at(3);
          b.node.blocks = {for (var h = 0; h <= 3; h++) h: blockJson()};
          return legOf(b, b.payer).readSecret(lockOf(b, tip: 2));
        },
      ),
      (
        'a read of the secret from a refund',
        SwapErrorKind.noSecret,
        (b) {
          final refund = b.refund();
          b.at(3);
          b.node.blocks = blocksWith(0, 3, 2, (
            txid: refund.txid(),
            spent: b.funded,
            witness: refund.inputs[0].witness,
          ));
          return legOf(b, b.payer).readSecret(lockOf(b, tip: 2));
        },
      ),
      (
        'the tip of a node on another chain',
        SwapErrorKind.wrongChain,
        (b) {
          editInfo(b, (i) => i.copyWith(chain: 'stagenet'));
          return legOf(b, b.payee).tip();
        },
      ),
      (
        'an operation of a lock height of zero',
        SwapErrorKind.lockHeight,
        (b) => legOf(b, b.payee).audit(
          contractOf(b.p.copyWith(lockHeight: 0)),
          testFundedValue,
          fundedOf(b),
          1,
        ),
      ),
    ];
    for (final (name, kind, call) in cases) {
      final b = await Bench.create();
      final e = await legRefusal(call(b));
      expect(causedBy(e, kind), isTrue, reason: '$name: $e');
      expect(e.txid, '', reason: name);
      b.quiet(name);
    }

    // The key hash of a party whose signer holds no key for its address.
    final b = await Bench.create();
    expect(
      () => legOf(b, b.payee, signer: HostSigner(b.host, [b.payer])).keyHash(),
      throwsA(
        isA<OtherChainException>().having(
          (e) => causedBy(e, SwapErrorKind.signer),
          'caused by signer',
          isTrue,
        ),
      ),
    );
  });

  // The stand-in's hashes are 32 bytes. A contract with a hash of another
  // length, as the 20 bytes of the SDK's leg, is refused by every
  // operation before the node is asked.
  test('TestTheStandInRefusesAHashOfAnotherLength', () async {
    final b = await Bench.create();
    final good = contractOf(b.p);
    for (final (name, contract) in [
      (
        'a secret hash of 20 bytes',
        LegContract(
          secretHash: good.secretHash.sublist(0, 20),
          claimKeyHash: good.claimKeyHash,
          refundKeyHash: good.refundKeyHash,
          lockHeight: good.lockHeight,
        ),
      ),
      (
        'a claim key hash of 20 bytes',
        LegContract(
          secretHash: good.secretHash,
          claimKeyHash: good.claimKeyHash.sublist(0, 20),
          refundKeyHash: good.refundKeyHash,
          lockHeight: good.lockHeight,
        ),
      ),
      (
        'a refund key hash of 33 bytes',
        LegContract(
          secretHash: good.secretHash,
          claimKeyHash: good.claimKeyHash,
          refundKeyHash: [...good.refundKeyHash, 0],
          lockHeight: good.lockHeight,
        ),
      ),
      (
        'no hashes',
        LegContract(
          secretHash: const [],
          claimKeyHash: const [],
          refundKeyHash: const [],
          lockHeight: good.lockHeight,
        ),
      ),
    ]) {
      final lock = lockOf(b, contract: contract);
      final payee = legOf(b, b.payee);
      final payer = legOf(b, b.payer);
      for (final MapEntry(key: operation, value: call) in {
        'audit': () => payee.audit(contract, testFundedValue, fundedOf(b), 1),
        'claim': () => payee.claim(lock, b.preimage, 10),
        'refund': () => payer.refund(lock),
        'readSecret': () => payer.readSecret(lock),
        'fundFirst': () => payer.fundFirst(contract, testFundedValue),
        'fundSecond': () =>
            payer.fundSecond(contract, testFundedValue, litecoinLock(b, 5000)),
      }.entries) {
        final e = await legRefusal(call());
        expect(e.cause, isNull, reason: '$operation of $name: $e');
        expect(e.message, contains('this leg takes 32'), reason: '$e');
        expect(b.node.calls, 0, reason: '$operation of $name asked the node');
      }
      b.quiet(name);
    }

    // The contract keeps its own copy of the bytes it was given.
    final given = Uint8List.fromList(b.p.hash);
    final held = LegContract(
      secretHash: given,
      claimKeyHash: b.p.payeeKeyHash,
      refundKeyHash: b.p.payerKeyHash,
      lockHeight: 1,
    );
    given[0] ^= 0xff;
    expect(held.secretHash, b.p.hash);
    expect(() => held.secretHash[0] = 0, throwsUnsupportedError);
    expect(
      () => LegContract(
        secretHash: const [256],
        claimKeyHash: const [],
        refundKeyHash: const [],
        lockHeight: 1,
      ),
      throwsArgumentError,
    );
  });

  // A transaction that was signed and then refused may have reached a
  // node. The leg's refusal names it, and prints neither the secret nor
  // the transaction's bytes.
  test('TestARefusalAfterTheSignatureNamesTheTransaction', () async {
    const down = FormatException('the connection closed');

    final c = await Bench.create();
    c.node.broadcastErr = down;
    final claim = await legRefusal(
      legOf(c, c.payee).claim(lockOf(c), c.preimage, 10),
    );
    expect(claim.txid, c.claim().txid());
    expect(causedBy(claim, SwapErrorKind.unknownOutcome), isTrue);
    expect(c.record.single, startsWith('${claim.txid} '));
    final raw = c.record.single.substring(claim.txid.length + 1);
    final read = {'the secret': bytesToHex(c.preimage), 'the claim': raw};
    printsNoRunOf('a claim the node did not answer', claim, read);
    printsNoRunOf('its cause', claim.cause!, read);

    // The record's refusal stops the broadcast, and the claim it was
    // handed is named all the same.
    final k = await Bench.create();
    final kept = <String>[];
    final refusedByRecord = await legRefusal(
      SoqStandInLeg(
        node: k.node,
        fees: const FixedFeeSource(),
        party: k.party(k.payee),
        inputs: (_) => const [],
        line30: testLine30,
        line120: testLine120,
        record: (txid, raw) {
          kept.add(txid);
          throw const FormatException('the disk is full');
        },
      ).claim(lockOf(k), k.preimage, 10),
    );
    expect(refusedByRecord.txid, kept.single);
    expect(k.node.sent, isEmpty);

    final r = await Bench.create();
    r.at(testLockHeight);
    r.node.broadcastErr = down;
    final refund = await legRefusal(legOf(r, r.payer).refund(lockOf(r)));
    expect(refund.txid, r.refund().txid());

    final f = await Bench.create();
    f.node.broadcastErr = down;
    final funding = await legRefusal(
      legOf(f, f.payer).fundFirst(
        contractOf(f.p.copyWith(lockHeight: testTip + 600)),
        testFundedValue,
      ),
    );
    expect(f.record.single, startsWith('${funding.txid} '));
    expect(funding.txid, hasLength(64));

    // A second funding whose pair no longer holds once it is signed:
    // nothing was sent, and the signed funding is named.
    final s = await Bench.create();
    final signer = SlowSigner(
      s.signer,
      () => s.clock = s.clock.add(const Duration(hours: 2)),
    );
    final late = await legRefusal(
      legOf(s, s.payer, signer: signer).fundSecond(
        contractOf(s.p.copyWith(lockHeight: testTip + 600)),
        testFundedValue,
        litecoinLock(s, 506 + 30),
      ),
    );
    expect(causedBy(late, SwapErrorKind.pair), isTrue, reason: '$late');
    expect(s.record.single, startsWith('${late.txid} '));
    expect(s.node.sent, isEmpty);
  });

  // An exception of the node's adapter that is no refusal of the package
  // is the cause of the leg's refusal as it is. An Error is no refusal: it
  // passes.
  test('TestWhatTheNodeThrowsIsTheCauseAndAnErrorPasses', () async {
    const closed = FormatException('the connection closed');
    final b = await Bench.create();
    b.node.infoErr = closed;
    final leg = legOf(b, b.payee);
    for (final MapEntry(key: name, value: call) in {
      'tip': () => leg.tip(),
      'audit': () =>
          leg.audit(contractOf(b.p), testFundedValue, fundedOf(b), 1),
      'claim': () => leg.claim(lockOf(b), b.preimage, 10),
    }.entries) {
      final e = await legRefusal(call());
      expect(identical(e.cause, closed), isTrue, reason: '$name: $e');
      expect(e.txid, '');
    }
    b.quiet('a node that does not answer');

    final fault = StateError('a fault of the adapter');
    b.node.infoErr = fault;
    expect(identical(await failureOf(leg.tip()), fault), isTrue);
  });

  // An output can hold more than the agreed amount, and so much more that
  // it lies above a value line the amount lies below. The audit passes at
  // the amount's depth, as auditFunding does, and the claim is held to the
  // depth of the value. The lock names the claim's depth, so a pair check
  // that takes it counts the blocks that claim needs.
  test('TestALockNamesTheDepthItsClaimWaitsFor', () async {
    final b = await Bench.create();
    const held = testLine30 + 1;
    editOut(b, (o) => o.copyWith(value: held));
    // The bench's tip is 30 above the activation heights, and a depth of
    // 120 is asked of them too.
    b.heights((h) => h - 90);
    final leg = legOf(b, b.payee);
    final lock = await leg.audit(
      contractOf(b.p),
      testFundedValue,
      fundedOf(b),
      1,
    );
    expect(lock.value, held);
    expect(lock.depth, 120);
    expect(lock.asInitiator().depth, 120);
    final shallow = await legRefusal(leg.claim(lock, b.preimage, 10));
    expect(
      causedBy(shallow, SwapErrorKind.shallow),
      isTrue,
      reason: '$shallow',
    );
    b.quiet('a claim above the depth of the value held');

    editOut(b, (o) => o.copyWith(confirmations: 120));
    expect(await leg.claim(lock, b.preimage, 10), b.node.ids.single);

    // A funding names the depth of its amount.
    final f = await Bench.create();
    f.heights((h) => h - 90);
    final funded = await legOf(
      f,
      f.payer,
      inputs: (amount) => [
        f.fundingInputs().single.copyWith(value: 2 * amount),
      ],
    ).fundFirst(contractOf(f.p.copyWith(lockHeight: testTip + 600)), held);
    expect(funded.depth, 120);
  });

  // The stand-in prices with the fee source it was given, through the
  // rate of a step: a claim, a refund and a funding under a source of
  // 3,000 shors a virtual byte each pay it, and the source is asked once,
  // for two blocks.
  test('TestTheStandInPricesWithItsFeeSource', () async {
    const estimate = FeeEstimate(rate: 3000, nodeRate: 3000, blocks: 2);
    final b = await Bench.create();
    b.node.estimate = estimate;
    final id = await legOf(
      b,
      b.payee,
      fees: b.node,
    ).claim(lockOf(b), b.preimage, 10);
    final claim = deserializeTransactionHex(b.node.sent.single);
    expect(claim.txid(), id);
    expect(
      testFundedValue - claim.outputs.single.value,
      3000 * pricedVSize(claim),
    );
    expect(b.node.targets, [estimateTarget]);

    final r = await Bench.create();
    r.at(testLockHeight);
    r.node.estimate = estimate;
    final refunded = await legOf(r, r.payer, fees: r.node).refund(lockOf(r));
    final refund = deserializeTransactionHex(r.node.sent.single);
    expect(refund.txid(), refunded);
    expect(
      testFundedValue - refund.outputs.single.value,
      3000 * pricedVSize(refund),
    );
    expect(r.node.targets, [estimateTarget]);

    final f = await Bench.create();
    f.node.estimate = estimate;
    await legOf(f, f.payer, fees: f.node).fundFirst(
      contractOf(f.p.copyWith(lockHeight: testTip + 600)),
      testFundedValue,
    );
    final funding = deserializeTransactionHex(f.node.sent.single);
    expect(
      2 * testFundedValue - funding.outputs[0].value - funding.outputs[1].value,
      3000 * (funding.vsize() + feeMarginVBytes),
    );
    expect(f.node.targets, [estimateTarget]);
  });
}
