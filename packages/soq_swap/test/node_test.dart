// htlc/node_test.go at SDK 6f003755e: reading a spend's secret, and the
// node calls run against a node that answers from recorded values
// (test/support/fake_node.dart) on the bench of test/support/bench.dart.
// TestMinDepthAtTheAmountLines is in min_depth_test.dart and
// TestBuildFundingPaysTheContractFirst in funding_test.dart. The two tests
// that read a node through the SDK's JSON-RPC client over a stand-in
// server (TestAHeightPrintedAsNullIsNoActivationHeight,
// TestAHeightTheClientCannotReadIsNoActivationHeight) have no counterpart:
// the package has no client, and the app's adapter reads the heights.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart'
    show activationDeployments, maxInt64;
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/fake_node.dart';
import 'support/funding.dart';
import 'support/matchers.dart';
import 'support/world.dart';

/// The maturity of a network built by hand that names none. The audit then
/// holds a coinbase output to mainnet's figure.
const int namesNone = 0;

/// A call of fundContract, changed one field at a time by a case.
final class FundCall {
  FundCall(this.b)
    : party = b.party(b.payer),
      terms = b.terms,
      f = benchFunding(b);

  final Bench b;
  SwapParty party;
  SwapTerms terms;
  Funding f;

  /// Sets input 0 to [edit] of it.
  void input(Utxo Function(Utxo u) edit) =>
      f = f.copyWith(inputs: [edit(f.inputs[0]), ...f.inputs.skip(1)]);
}

/// A call of auditFunding.
final class AuditCall {
  AuditCall(this.b) : party = b.party(b.payee), terms = b.terms;

  final Bench b;
  SwapParty party;
  SwapTerms terms;
  int blocksToLock = 1;
}

/// A call of claimContract.
final class ClaimCall {
  ClaimCall(this.b)
    : party = b.party(b.payee),
      terms = b.terms,
      preimage = Uint8List.fromList(b.preimage),
      s = SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate);

  final Bench b;
  SwapParty party;
  SwapTerms terms;
  Uint8List preimage;
  SwapSpend s;
  int inclusion = 6;
}

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  test('TestSecretFromWitnessTakesTheItemThatHashesToTheHash', () {
    final claim = w.claim().inputs[0].witness;
    final refund = w.refund().inputs[0].witness;
    expect(
      secretFromWitness(claim, w.p),
      w.preimage,
      reason: "a claim's witness",
    );
    expect(
      secretFromWitness([
        Uint8List.fromList([0x01]),
        w.preimage,
      ], w.p),
      w.preimage,
      reason: 'the secret as the last of two items',
    );
    final long = Uint8List.fromList([...w.preimage, 0x00]);
    final forLong = w.p.copyWith(hash: sha256Of(long));
    final other = Uint8List.fromList(w.preimage);
    other[0] ^= 1;
    final cases = <String, (List<Uint8List>, V6Params)>{
      "a refund's witness": (refund, w.p),
      'no items': (const [], w.p),
      '32 other bytes': ([other], w.p),
      "33 bytes that hash to the contract's hash": ([long], forLong),
      "the secret's first 31 bytes": ([w.preimage.sublist(0, 31)], w.p),
    };
    cases.forEach((name, c) {
      final (items, p) = c;
      expect(
        () => secretFromWitness(items, p),
        throwsKind(SwapErrorKind.noSecret),
        reason: name,
      );
    });
  });

  // A reorganisation while the blocks are read can put the spend into a
  // height already read. findSecret gives a negative answer only for one
  // chain: each block read names the one before it, and the last is still
  // at its height.
  test('TestFindSecretGivesNoNegativeAnswerForAChainThatMoved', () async {
    final b = await Bench.create();
    final claim = b.claim();
    final refund = b.refund();
    b.at(8);
    Future<({Uint8List secret, String spender})> find() {
      b.node.asked.clear();
      return findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 5);
    }

    void empty() => b.node.blocks = {
      5: blockJson(),
      6: blockJson(),
      7: blockJson(),
      8: blockJson(),
    };

    empty();
    var e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.noSpend),
      isTrue,
      reason: 'one chain with no spend: got $e, want noSpend',
    );
    b.node.prev = {7: 'hash-of-another-6'};
    e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.tipMoved) &&
          !e.isKind(SwapErrorKind.noSpend) &&
          e.spender == '',
      isTrue,
      reason:
          'block 7 does not name the block read at 6: got "${e.spender}" '
          'and $e, want tipMoved',
    );
    b.node.prev = {};
    b.node.moved = {8: 'hash-of-another-8'};
    e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.tipMoved) &&
          !e.isKind(SwapErrorKind.noSpend) &&
          e.spender == '',
      isTrue,
      reason:
          'the last block read is no longer at its height: got '
          '"${e.spender}" and $e, want tipMoved',
    );

    // A refund in a block that has left the chain says nothing: the chain
    // that replaced it may hold the claim.
    b.node.blocks[7] = blockJson([
      (txid: refund.txid(), spent: b.funded, witness: refund.inputs[0].witness),
    ]);
    b.node.moved = {7: 'hash-of-another-7'};
    e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.tipMoved) &&
          !e.isKind(SwapErrorKind.noSecret) &&
          e.spender == '',
      isTrue,
      reason:
          'a refund in a block no longer at its height: got '
          '"${e.spender}" and $e, want tipMoved',
    );
    b.node.moved = {};
    b.node.prev = {7: 'hash-of-another-6'};
    e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.tipMoved) &&
          !e.isKind(SwapErrorKind.noSecret) &&
          e.spender == '',
      isTrue,
      reason:
          'a refund in a block that does not name the block read below '
          'it: got "${e.spender}" and $e, want tipMoved',
    );
    b.node.prev = {};
    e = await refusal(find());
    expect(
      e.isKind(SwapErrorKind.noSecret) && e.spender == refund.txid(),
      isTrue,
      reason:
          'a refund on one chain: got "${e.spender}" and $e, want noSecret '
          'with its id',
    );

    // The node's error for the height asked again is the answer, for a
    // refund and for no spend.
    final again = SwapException(SwapErrorKind.transient, 'asked again');
    b.node.againErr = again;
    e = await refusal(find());
    expect(
      wraps(e, again) && !e.isKind(SwapErrorKind.noSecret) && e.spender == '',
      isTrue,
      reason:
          'a refund, and the node fails on its height asked again: got '
          '"${e.spender}" and $e, want the node\'s error',
    );
    empty();
    e = await refusal(find());
    expect(
      wraps(e, again) && !e.isKind(SwapErrorKind.noSpend),
      isTrue,
      reason:
          'no spend, and the node fails on the last height asked again: '
          'got $e, want the node\'s error',
    );
    b.node.againErr = null;

    // The secret is accepted by its hash, so a claim is returned from any
    // block, one that has moved included.
    b.node.blocks[7] = blockJson([
      (txid: claim.txid(), spent: b.funded, witness: claim.inputs[0].witness),
    ]);
    b.node.prev = {7: 'hash-of-another-6'};
    b.node.moved = {7: 'hash-of-another-7'};
    final found = await find();
    expect(found.secret, b.preimage, reason: 'a claim in a block that moved');
    expect(found.spender, claim.txid(), reason: 'its spender');
  });

  // Every refusal of fundContract, one change at a time on a call that
  // funds. None asks the signer to sign, calls the record or sends, and a
  // refusal that needs no reply of the node is made before the node is
  // asked.
  test('TestFundRefusesBeforeTheSignerIsAsked', () async {
    final noKey = StateError('keys: no key for the address');
    void invalid(FundCall c) {
      final key = Uint8List.fromList([0xff, ...c.b.payer.publicKey.sublist(1)]);
      c.party = c.party.copyWith(
        signer: CountingSigner(FaultySigner(c.b.m, otherKey: key)),
      );
      c.terms = c.terms.copyWith(
        params: c.terms.params.copyWith(payerKeyHash: sha256Of(key)),
      );
    }

    void Function(FundCall) height(String name, int h) =>
        (c) => setHeight(c.b, name, h);
    // Go's case "the party names no signer" has no counterpart: a
    // SwapParty always holds a signer.
    final cases = <(String, void Function(FundCall), Object, bool)>[
      (
        'the party is the payee',
        (c) => c.party = c.party.copyWith(address: c.b.payee.address),
        SwapErrorKind.wrongKey,
        true,
      ),
      (
        'the party is a stranger',
        (c) => c.party = c.party.copyWith(address: c.b.stranger.address),
        SwapErrorKind.wrongKey,
        true,
      ),
      (
        "the party's key begins 0xff and the contract commits to it",
        invalid,
        SwapErrorKind.invalidPublicKey,
        true,
      ),
      (
        "the party's address is of another network",
        (c) => c.party = c.party.copyWith(address: c.b.elsewhere.address),
        SwapErrorKind.network,
        true,
      ),
      (
        'the party names no network',
        (c) => c.party = c.party.copyWith(
          network: const SoqNetwork(
            name: '',
            chainId: '',
            genesisHash: '',
            hrp: '',
            coinbaseMaturity: namesNone,
          ),
        ),
        SwapErrorKind.network,
        true,
      ),
      (
        'the party names a prefix and no chain',
        (c) => c.party = c.party.copyWith(
          network: SoqNetwork(
            name: '',
            chainId: '',
            genesisHash: '',
            hrp: SoqNetwork.mainnet.hrp,
            coinbaseMaturity: namesNone,
          ),
        ),
        SwapErrorKind.network,
        true,
      ),
      (
        "the party's address is no address",
        (c) => c.party = c.party.copyWith(address: 'payer'),
        SwapErrorKind.network,
        true,
      ),
      (
        'a depth one below the floor',
        (c) => c.terms = c.terms.copyWith(depth: testDepth - 1),
        SwapErrorKind.depth,
        true,
      ),
      (
        'a negative depth',
        (c) => c.terms = c.terms.copyWith(depth: -1),
        SwapErrorKind.depth,
        true,
      ),
      (
        'a lock height of zero',
        (c) => c.terms = c.terms.copyWith(
          params: c.terms.params.copyWith(lockHeight: 0),
        ),
        SwapErrorKind.lockHeight,
        true,
      ),
      (
        'an amount of zero',
        (c) => c.terms = c.terms.copyWith(amount: 0),
        SwapErrorKind.txInvalidAmount,
        true,
      ),
      (
        "an amount above the node's range",
        (c) => c.terms = c.terms.copyWith(amount: maxMoney + 1),
        SwapErrorKind.txInvalidAmount,
        true,
      ),
      (
        'change on another network',
        (c) => c.f = c.f.copyWith(changeAddress: c.b.elsewhere.address),
        SwapErrorKind.network,
        true,
      ),
      (
        'a change address that is no address',
        (c) => c.f = c.f.copyWith(changeAddress: 'change'),
        SwapErrorKind.network,
        true,
      ),
      (
        "the signer holds no key for the party's address",
        (c) => c.party = c.party.copyWith(
          signer: CountingSigner(FaultySigner(c.b.m, publicKeyError: noKey)),
        ),
        noKey,
        true,
      ),
      (
        'the node fails',
        (c) => c.b.node.infoErr = const SwapException(
          SwapErrorKind.transient,
          'the node fails',
        ),
        SwapErrorKind.transient,
        false,
      ),
      (
        'the node is on another chain',
        (c) => editInfo(c.b, (i) => i.copyWith(chain: 'stagenet')),
        SwapErrorKind.wrongChain,
        false,
      ),
      (
        'the node is in initial block download',
        (c) => editInfo(c.b, (i) => i.copyWith(initialSync: true)),
        SwapErrorKind.nodeSyncing,
        false,
      ),
      (
        'the node is one block behind its headers',
        (c) => editInfo(c.b, (i) => i.copyWith(headers: i.headers + 1)),
        SwapErrorKind.nodeSyncing,
        false,
      ),
      (
        'the node prints no activation heights',
        (c) => editInfo(c.b, (i) => i.copyWith(activationHeights: {})),
        SwapErrorKind.noActivationHeights,
        false,
      ),
      (
        'the lock height is the tip',
        (c) => c.terms = c.terms.copyWith(
          params: c.terms.params.copyWith(lockHeight: testTip),
        ),
        SwapErrorKind.lockTooNear,
        false,
      ),
      (
        'the lock height is one block short of the margin',
        (c) {
          c.terms = c.terms.copyWith(
            params: c.terms.params.copyWith(lockHeight: testTip + 9),
          );
          c.f = c.f.copyWith(lockMargin: 10);
        },
        SwapErrorKind.lockTooNear,
        false,
      ),
      (
        'inputs worth less than the amount',
        (c) => c.input((u) => u.copyWith(value: testFundedValue)),
        SwapErrorKind.txInsufficientFunds,
        false,
      ),
      (
        'no inputs',
        (c) => c.f = c.f.copyWith(inputs: const []),
        SwapErrorKind.txInsufficientFunds,
        false,
      ),
      (
        'an input of another network than the change',
        (c) => c.input((u) => u.copyWith(address: c.b.elsewhere.address)),
        SwapErrorKind.network,
        false,
      ),
      (
        'an input whose address is no address',
        (c) => c.input((u) => u.copyWith(address: 'input')),
        SwapErrorKind.network,
        false,
      ),
      (
        'a negative fee rate',
        (c) => c.f = c.f.copyWith(feeRate: -1),
        SwapErrorKind.txInvalidAmount,
        false,
      ),
      (
        'a depth of 31 with the tip 30 above the heights',
        (c) => c.terms = c.terms.copyWith(depth: testDepth + 1),
        SwapErrorKind.notActive,
        false,
      ),
      for (final name in activationDeployments) ...[
        (
          '$name is not reported',
          (c) => editInfo(
            c.b,
            (i) => i.copyWith(
              activationHeights: {...i.activationHeights}..remove(name),
            ),
          ),
          SwapErrorKind.noActivationHeights,
          false,
        ),
        (
          '$name is reported below zero',
          height(name, -1),
          SwapErrorKind.noActivationHeights,
          false,
        ),
        (
          '$name is active one block short of the depth',
          height(name, testActivation + 1),
          SwapErrorKind.notActive,
          false,
        ),
        (
          '$name has no height',
          height(name, 2147483647),
          SwapErrorKind.notActive,
          false,
        ),
        (
          '$name is reported at the largest number',
          height(name, maxInt64),
          SwapErrorKind.notActive,
          false,
        ),
      ],
    ];
    for (final (name, change, want, beforeNode) in cases) {
      final b = await Bench.create();
      final c = FundCall(b);
      change(c);
      final e = await refusal(
        fundContract(b.node, c.party, c.terms, c.f, b.keep, fees: b.node),
      );
      expect(isLike(e, want), isTrue, reason: '$name: got $e, want $want');
      expect(
        e.transaction,
        isNull,
        reason: '$name: a refused funding returned a transaction',
      );
      b.quiet(name);
      if (c.party.signer case CountingSigner s) {
        expect(
          s.signs,
          0,
          reason: '$name: the signer was asked for ${s.signs} signatures',
        );
      }
      if (beforeNode) {
        expect(
          b.node.calls,
          0,
          reason:
              '$name: the node was asked ${b.node.calls} times before the '
              'refusal',
        );
      }
    }
  });

  // fundContract at the first tip the rule allows: the record receives the
  // bytes before the node does, and the outpoint returned is output 0 of
  // what was sent.
  test('TestFundRecordsThenSends', () async {
    var b = await Bench.create();
    var sentAtRecord = -1;
    void record(String txid, String rawHex) {
      sentAtRecord = b.node.sent.length;
      b.keep(txid, rawHex);
    }

    var terms = b.terms.copyWith(
      params: b.terms.params.copyWith(lockHeight: testTip + 1),
    );
    final funded = await fundContract(
      b.node,
      b.party(b.payer),
      terms,
      benchFunding(b),
      record,
      fees: b.node,
    );
    final tr = funded.transaction;
    expect(
      tr.outputs[0].scriptPubKey,
      terms.params.outputScript(),
      reason: 'output 0 is the contract',
    );
    expect(tr.outputs[0].value, testFundedValue, reason: 'output 0 value');
    expect(
      () => verifyAll(tr, b.verifier),
      returnsNormally,
      reason: 'the funding verifies',
    );
    expect(
      funded.output,
      Utxo(txid: tr.txid(), vout: 0, value: testFundedValue),
      reason: 'the outpoint returned',
    );
    expect(
      b.record.length == 1 &&
          b.record[0] == '${tr.txid()} ${tr.serializeHex()}' &&
          sentAtRecord == 0,
      isTrue,
      reason:
          '${b.record.length} records, $sentAtRecord broadcasts before the '
          'record; want the id and the bytes recorded once, before any '
          'broadcast',
    );
    expect(
      b.node.sent.length == 1 &&
          b.node.sent[0] == tr.serializeHex() &&
          b.node.ids[0] == tr.txid(),
      isTrue,
      reason:
          'the node was sent ${b.node.sent.length} transactions under the '
          'ids ${b.node.ids}, want the one returned under its id, by which '
          'a lost reply is resolved',
    );

    // A lock margin holds at its own figure, and a depth above the floor
    // holds when the tip is that far above the heights.
    b = await Bench.create();
    final f = benchFunding(b).copyWith(lockMargin: 10);
    terms = terms.copyWith(
      params: terms.params.copyWith(lockHeight: testTip + 10),
      depth: 100,
    );
    b.heights((_) => testTip - 100);
    await fundContract(b.node, b.party(b.payer), terms, f, null, fees: b.node);
    setHeight(
      b,
      'v6_controlflow',
      b.node.info.activationHeights['v6_controlflow']! + 1,
    );
    await expectLater(
      fundContract(b.node, b.party(b.payer), terms, f, null, fees: b.node),
      throwsKind(SwapErrorKind.notActive),
      reason: 'a depth of 100 with one deployment 99 below the tip',
    );
  });

  // A record that refuses stops the broadcast, and a broadcast that fails
  // passes the node's error on. In both the signed transaction rides on the
  // refusal: after an unknown outcome the caller sends those bytes again.
  test('TestFundReturnsTheTransactionBesideARecordOrBroadcastError', () async {
    var b = await Bench.create();
    final full = Exception('disk full');
    var e = await refusal(
      fundContract(
        b.node,
        b.party(b.payer),
        b.terms,
        benchFunding(b),
        (_, _) => throw full,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.record) &&
          wraps(e, full) &&
          e.transaction != null &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'a refusing record: got $e, transaction returned '
          '${e.transaction != null}, ${b.node.sent.length} broadcasts; want '
          'record with the cause, the transaction and none',
    );

    b = await Bench.create();
    final unknown = SwapException(SwapErrorKind.unknownOutcome, 'no reply');
    b.node.broadcastErr = unknown;
    e = await refusal(
      fundContract(
        b.node,
        b.party(b.payer),
        b.terms,
        benchFunding(b),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.unknownOutcome) &&
          wraps(e, unknown) &&
          e.transaction != null &&
          b.record.length == 1,
      isTrue,
      reason:
          'an unknown outcome: got $e, transaction returned '
          '${e.transaction != null}, ${b.record.length} records; want the '
          "node's error, the transaction and one record",
    );

    // Not in the Go test: Go returns the broadcast's error as it is. A
    // refusal of a kind keeps its kind, and a throw of no kind may have left
    // the bytes at the node, so it is unknownOutcome and the caller sends
    // the same bytes again.
    for (final (name, thrown, want) in <(String, Object, SwapErrorKind)>[
      (
        'a permanent refusal',
        const SwapException(SwapErrorKind.permanent, 'rejected'),
        SwapErrorKind.permanent,
      ),
      (
        'a throw that is no SwapException',
        StateError('the connection closed'),
        SwapErrorKind.unknownOutcome,
      ),
    ]) {
      b = await Bench.create();
      b.node.broadcastErr = thrown;
      e = await refusal(
        fundContract(
          b.node,
          b.party(b.payer),
          b.terms,
          benchFunding(b),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.kind == want &&
            e.isKind(SwapErrorKind.unknownOutcome) ==
                (want == SwapErrorKind.unknownOutcome) &&
            wraps(e, thrown) &&
            e.transaction != null &&
            b.record.length == 1,
        isTrue,
        reason:
            '$name: got $e, transaction returned ${e.transaction != null}, '
            '${b.record.length} records; want $want with the throw inside, '
            'the transaction and one record',
      );
    }
  });

  // A funding whose inputs do not verify is neither recorded nor sent: a
  // signer that signs another digest, and inputs of a key the signer does
  // not hold.
  test('TestFundSendsNothingAnInputDoesNotVerifyIn', () async {
    var b = await Bench.create();
    final party = b.party(b.payer, signer: FaultySigner(b.m, flipDigest: true));
    var e = await refusal(
      fundContract(
        b.node,
        party,
        b.terms,
        benchFunding(b),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.txSignature) &&
          e.transaction == null &&
          b.record.isEmpty &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'a signature over another digest: got $e, ${b.record.length} '
          'records, ${b.node.sent.length} broadcasts; want txSignature and '
          'nothing',
    );

    b = await Bench.create();
    final f = benchFunding(b);
    final unheld = f.copyWith(
      inputs: [f.inputs[0].copyWith(address: unheldAddress(0x5a))],
    );
    e = await refusal(
      fundContract(
        b.node,
        b.party(b.payer),
        b.terms,
        unheld,
        b.keep,
        fees: b.node,
      ),
    );
    // keys.ErrNoKey in Go: the world's signer throws a StateError for a key
    // it does not hold.
    expect(
      e.isKind(SwapErrorKind.signer) &&
          e.cause is StateError &&
          e.transaction == null &&
          b.record.isEmpty &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'an input of a key the signer does not hold: got $e, '
          '${b.record.length} records, ${b.node.sent.length} broadcasts; '
          "want the signer's refusal and nothing",
    );
  });

  // Every refusal of auditFunding, one change at a time on an output that
  // passes.
  test('TestAuditRefusesAnOutputThatIsNotTheAgreedOne', () async {
    final cases = <(String, void Function(AuditCall), SwapErrorKind)>[
      (
        'the party is a stranger',
        (c) => c.party = c.party.copyWith(address: c.b.stranger.address),
        SwapErrorKind.wrongKey,
      ),
      (
        "the party's address is of another network",
        (c) => c.party = c.party.copyWith(address: c.b.elsewhere.address),
        SwapErrorKind.network,
      ),
      (
        'a depth below the floor',
        (c) => c.terms = c.terms.copyWith(depth: testDepth - 1),
        SwapErrorKind.depth,
      ),
      (
        'an amount of zero',
        (c) => c.terms = c.terms.copyWith(amount: 0),
        SwapErrorKind.txInvalidAmount,
      ),
      (
        'the node is on another chain',
        (c) => editInfo(c.b, (i) => i.copyWith(chain: 'regtest')),
        SwapErrorKind.wrongChain,
      ),
      (
        'the node is behind its headers',
        (c) => editInfo(c.b, (i) => i.copyWith(headers: i.headers + 1)),
        SwapErrorKind.nodeSyncing,
      ),
      (
        'the node prints no activation heights',
        (c) => editInfo(c.b, (i) => i.copyWith(activationHeights: {})),
        SwapErrorKind.noActivationHeights,
      ),
      (
        'one deployment is a block short of the depth',
        (c) => setHeight(c.b, 'dilithium_keyhash', testActivation + 1),
        SwapErrorKind.notActive,
      ),
      (
        'no unspent output at the outpoint',
        (c) => c.b.node.out = null,
        SwapErrorKind.notFunded,
      ),
      (
        'the node fails on the output',
        (c) => c.b.node.outErr = const SwapException(
          SwapErrorKind.transient,
          'the node fails',
        ),
        SwapErrorKind.transient,
      ),
      (
        'the terms name another lock height than the output',
        (c) => c.terms = c.terms.copyWith(
          params: c.terms.params.copyWith(
            lockHeight: c.terms.params.lockHeight + 1,
          ),
        ),
        SwapErrorKind.fundedOutput,
      ),
      (
        'the terms name another hash than the output',
        (c) {
          final hash = Uint8List.fromList(c.terms.params.hash);
          hash[0] ^= 1;
          c.terms = c.terms.copyWith(
            params: c.terms.params.copyWith(hash: hash),
          );
        },
        SwapErrorKind.fundedOutput,
      ),
      (
        "the output's script in upper case",
        (c) => editOut(
          c.b,
          (o) => o.copyWith(scriptPubKeyHex: o.scriptPubKeyHex.toUpperCase()),
        ),
        SwapErrorKind.fundedOutput,
      ),
      (
        'a value one shor below the amount',
        (c) => editOut(c.b, (o) => o.copyWith(value: o.value - 1)),
        SwapErrorKind.fundedOutput,
      ),
      (
        'one confirmation below the depth',
        (c) =>
            editOut(c.b, (o) => o.copyWith(confirmations: o.confirmations - 1)),
        SwapErrorKind.shallow,
      ),
      (
        'in the mempool',
        (c) => editOut(c.b, (o) => o.copyWith(confirmations: 0)),
        SwapErrorKind.shallow,
      ),
      (
        'a coinbase output at the depth and below maturity',
        (c) => editOut(c.b, (o) => o.copyWith(coinbase: true)),
        SwapErrorKind.shallow,
      ),
      (
        'a coinbase output one below maturity',
        (c) =>
            editOut(c.b, (o) => o.copyWith(coinbase: true, confirmations: 287)),
        SwapErrorKind.shallow,
      ),
      (
        'a coinbase output one below maturity on a network that names none',
        (c) {
          c.party = c.party.copyWith(
            network: SoqNetwork(
              name: '',
              chainId: SoqNetwork.mainnet.chainId,
              genesisHash: '',
              hrp: SoqNetwork.mainnet.hrp,
              coinbaseMaturity: namesNone,
            ),
          );
          editOut(c.b, (o) => o.copyWith(coinbase: true, confirmations: 287));
        },
        SwapErrorKind.shallow,
      ),
      (
        'the output was read at another tip',
        (c) => editOut(c.b, (o) => o.copyWith(bestBlock: 'earlier')),
        SwapErrorKind.tipMoved,
      ),
      (
        'one block short of the blocks asked before the lock height',
        (c) => c.blocksToLock = testLockHeight - testTip + 1,
        SwapErrorKind.lockTooNear,
      ),
    ];
    for (final (name, change, want) in cases) {
      final b = await Bench.create();
      final c = AuditCall(b);
      change(c);
      await expectLater(
        auditFunding(
          b.node,
          c.party,
          c.terms,
          b.funded.txid,
          b.funded.vout,
          c.blocksToLock,
        ),
        throwsKind(want),
        reason: name,
      );
    }
    expect(
      const SwapException(
        SwapErrorKind.tipMoved,
        '',
      ).isKind(SwapErrorKind.transient),
      isTrue,
      reason: 'tipMoved is not transient',
    );
  });

  // auditFunding passes for either party of the contract and returns what
  // the node holds: its value where that is above the amount, and the
  // funding height.
  test('TestAuditReturnsTheOutputAsTheNodeHoldsIt', () async {
    for (final who in ['payee', 'payer']) {
      final b = await Bench.create();
      final p = who == 'payer' ? b.payer : b.payee;
      editOut(
        b,
        (o) => o.copyWith(value: testFundedValue + 7, confirmations: 41),
      );
      final got = await auditFunding(
        b.node,
        b.party(p),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        testLockHeight - testTip,
      );
      expect(
        got,
        Funded(
          output: Utxo(
            txid: b.funded.txid,
            vout: b.funded.vout,
            value: testFundedValue + 7,
            height: testTip - 40,
          ),
          confirmations: 41,
          tip: testTip,
        ),
        reason: who,
      );
      expect(b.node.withMempool, [
        true,
      ], reason: '$who: the output is read once with the mempool');
      b.quiet(who);
    }

    final b = await Bench.create();
    editOut(b, (o) => o.copyWith(coinbase: true, confirmations: 288));
    await auditFunding(
      b.node,
      b.party(b.payee),
      b.terms,
      b.funded.txid,
      b.funded.vout,
      1,
    );
  });

  // A coinbase output needs the depth and its network's maturity,
  // whichever is the greater: at maturity it is still refused below a
  // depth above it, and on a network with a shorter maturity it passes at
  // that maturity.
  test(
    'TestAuditHoldsACoinbaseOutputToTheDepthAndToItsNetworksMaturity',
    () async {
      var b = await Bench.create();
      final deep = b.terms.copyWith(depth: 300);
      b.heights((_) => testTip - 300);
      editOut(
        b,
        (o) => o.copyWith(
          coinbase: true,
          confirmations: SoqNetwork.mainnet.coinbaseMaturity,
        ),
      );
      await expectLater(
        auditFunding(
          b.node,
          b.party(b.payee),
          deep,
          b.funded.txid,
          b.funded.vout,
          1,
        ),
        throwsKind(SwapErrorKind.shallow),
        reason: 'a coinbase output at maturity under a depth of 300',
      );
      editOut(b, (o) => o.copyWith(confirmations: 300));
      await auditFunding(
        b.node,
        b.party(b.payee),
        deep,
        b.funded.txid,
        b.funded.vout,
        1,
      );

      b = await Bench.create();
      editInfo(b, (i) => i.copyWith(chain: SoqNetwork.regtest.chainId));
      final party = b.party(b.payee, network: SoqNetwork.regtest);
      final maturity = SoqNetwork.regtest.coinbaseMaturity;
      expect(
        maturity < SoqNetwork.mainnet.coinbaseMaturity && maturity > testDepth,
        isTrue,
        reason:
            "the case needs a regtest maturity between the depth and "
            "mainnet's, got $maturity",
      );
      editOut(b, (o) => o.copyWith(coinbase: true, confirmations: maturity));
      await auditFunding(
        b.node,
        party,
        b.terms,
        b.funded.txid,
        b.funded.vout,
        1,
      );
      editOut(b, (o) => o.copyWith(confirmations: maturity - 1));
      await expectLater(
        auditFunding(b.node, party, b.terms, b.funded.txid, b.funded.vout, 1),
        throwsKind(SwapErrorKind.shallow),
        reason: "a regtest coinbase output one below regtest's maturity",
      );
    },
  );

  // claimContract sends a claim of the output as the node holds it,
  // recorded first.
  test('TestClaimBuildsOnTheNodesValue', () async {
    final b = await Bench.create();
    // Exactly depth and inclusion above the tip.
    final terms = b.terms.copyWith(
      params: b.terms.params.copyWith(lockHeight: testTip + testDepth + 6),
    );
    editOut(
      b,
      (o) => o.copyWith(
        value: testFundedValue + 7,
        scriptPubKeyHex: bytesToHex(terms.params.outputScript()),
      ),
    );
    final tr = await claimContract(
      b.node,
      b.party(b.payee),
      terms,
      b.funded.txid,
      b.funded.vout,
      b.preimage,
      SwapSpend(payToAddress: b.stranger.address, feeRate: testFeeRate),
      6,
      b.keep,
      fees: b.node,
    );
    expect(
      () => verifySpend(tr, terms.params, testFundedValue + 7, b.verifier),
      returnsNormally,
      reason: "the claim verifies against the node's value",
    );
    expect(
      tr.outputs[0].scriptPubKey,
      paymentOf(b.stranger),
      reason: 'the claim pays the destination',
    );
    expect(
      testFundedValue + 7 - tr.outputs[0].value,
      largestForm(tr).estimateFee(testFeeRate),
      reason: 'the fee at the rate asked',
    );
    expect(
      b.record.length == 1 &&
          b.record[0] == '${tr.txid()} ${tr.serializeHex()}' &&
          b.node.sent.length == 1 &&
          b.node.sent[0] == tr.serializeHex(),
      isTrue,
      reason:
          '${b.record.length} records and ${b.node.sent.length} broadcasts, '
          'want the claim recorded once and sent once',
    );
    expect(b.node.ids, [
      tr.txid(),
    ], reason: 'the claim is sent under its own id');
    expect(b.node.withMempool, [
      true,
      true,
    ], reason: 'the output is read twice with the mempool');
  });

  // Every refusal of claimContract comes before the signer is asked, so no
  // refused claim shows the secret, and no refusal prints it.
  test('TestClaimRefusesBeforeTheSignerIsAsked', () async {
    final cases = <(String, void Function(ClaimCall), SwapErrorKind, bool)>[
      (
        'the party is the payer',
        (c) => c.party = c.party.copyWith(address: c.b.payer.address),
        SwapErrorKind.wrongKey,
        true,
      ),
      (
        'the party is a stranger',
        (c) => c.party = c.party.copyWith(address: c.b.stranger.address),
        SwapErrorKind.wrongKey,
        true,
      ),
      (
        "the party's address is of another network",
        (c) => c.party = c.party.copyWith(address: c.b.elsewhere.address),
        SwapErrorKind.network,
        true,
      ),
      (
        'another preimage',
        (c) => c.preimage[31] ^= 1,
        SwapErrorKind.preimage,
        true,
      ),
      (
        'a depth below the floor',
        (c) => c.terms = c.terms.copyWith(depth: 1),
        SwapErrorKind.depth,
        true,
      ),
      (
        'no block allowed for inclusion',
        (c) => c.inclusion = 0,
        SwapErrorKind.lockTooNear,
        true,
      ),
      (
        'an inclusion that leaves int64 when the depth is added',
        (c) => c.inclusion = maxInt64,
        SwapErrorKind.lockTooNear,
        true,
      ),
      (
        'the largest inclusion that does not',
        (c) => c.inclusion = maxInt64 - testDepth,
        SwapErrorKind.lockTooNear,
        false,
      ),
      (
        'the node is on another chain',
        (c) => editInfo(c.b, (i) => i.copyWith(chain: 'stagenet')),
        SwapErrorKind.wrongChain,
        false,
      ),
      (
        'the node prints no activation heights',
        (c) => editInfo(c.b, (i) => i.copyWith(activationHeights: {})),
        SwapErrorKind.noActivationHeights,
        false,
      ),
      (
        'one deployment is a block short of the depth',
        (c) => setHeight(c.b, 'p2wsh_dilithium', testActivation + 1),
        SwapErrorKind.notActive,
        false,
      ),
      (
        'the output is spent or absent',
        (c) => c.b.node.out = null,
        SwapErrorKind.notFunded,
        false,
      ),
      (
        'the output is another contract',
        (c) => editOut(
          c.b,
          (o) => o.copyWith(scriptPubKeyHex: '5620${'00' * 32}'),
        ),
        SwapErrorKind.fundedOutput,
        false,
      ),
      (
        'the output holds less than the amount',
        (c) => editOut(c.b, (o) => o.copyWith(value: o.value - 1)),
        SwapErrorKind.fundedOutput,
        false,
      ),
      (
        'the funding is one confirmation below the depth',
        (c) =>
            editOut(c.b, (o) => o.copyWith(confirmations: o.confirmations - 1)),
        SwapErrorKind.shallow,
        false,
      ),
      (
        'a depth of 31, active for 31 blocks, on a funding at the floor of 30',
        (c) {
          c.terms = c.terms.copyWith(depth: testDepth + 1);
          c.b.heights((_) => testTip - testDepth - 1);
        },
        SwapErrorKind.shallow,
        false,
      ),
      (
        'the tip is one block inside depth and inclusion of the lock height',
        (c) => c.b.at(testLockHeight - testDepth - 5),
        SwapErrorKind.lockTooNear,
        false,
      ),
      (
        'the destination is of another network',
        (c) => c.s = c.s.copyWith(payToAddress: c.b.elsewhere.address),
        SwapErrorKind.destination,
        false,
      ),
      (
        'a negative fee rate',
        (c) => c.s = c.s.copyWith(feeRate: -1),
        SwapErrorKind.txInvalidAmount,
        false,
      ),
    ];
    for (final (name, change, want, beforeNode) in cases) {
      final b = await Bench.create();
      final c = ClaimCall(b);
      change(c);
      final e = await refusal(
        claimContract(
          b.node,
          c.party,
          c.terms,
          b.funded.txid,
          b.funded.vout,
          c.preimage,
          c.s,
          c.inclusion,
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
      if (beforeNode) {
        expect(
          b.node.calls,
          0,
          reason:
              '$name: the node was asked ${b.node.calls} times before the '
              'refusal',
        );
      }
      holdsNoItem(name, e, [b.preimage]);
    }

    // A record that refuses keeps the claim from the node. The claim rides
    // on the refusal; its bytes hold the secret and the caller chose the
    // record.
    final b = await Bench.create();
    final e = await refusal(
      claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
        6,
        (_, _) => throw Exception('no'),
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.record) &&
          e.transaction != null &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'a refusing record: got $e, transaction returned '
          '${e.transaction != null}, ${b.node.sent.length} broadcasts',
    );
  });

  // claimContract audits, then asks the signer and the record, and neither
  // is bounded in time. It audits a second time after the record, the tip
  // and the output, and sends only while the margin and the output still
  // hold, so a slow signer or a slow record does not put the secret on the
  // network at a tip from which the refund can win, or for an output that
  // is gone. The claim rides on the refusal: it is signed and the record
  // holds it.
  test('TestClaimReadsTheTipAgainBeforeItSends', () async {
    const inclusion = 6;
    // The last tip that leaves the margin.
    const edge = testLockHeight - testDepth - inclusion;
    void Function(Bench) at(int tip) =>
        (b) => b.at(tip);
    const down = SwapException(SwapErrorKind.transient, 'connection refused');
    bool kind(SwapException e, SwapErrorKind k) => e.isKind(k);
    final cases =
        <(String, void Function(Bench), bool Function(SwapException e)?, bool)>[
          (
            'the tip reaches the last block that leaves the margin',
            at(edge),
            null,
            true,
          ),
          (
            'the tip moves one block inside the margin',
            at(edge + 1),
            null,
            false,
          ),
          (
            'the tip passes the lock height',
            at(testLockHeight + 1),
            null,
            false,
          ),
          (
            'the node does not answer',
            (b) => b.node.infoErr = down,
            (e) => wraps(e, down),
            false,
          ),
          (
            'the node is on another chain',
            (b) => editInfo(b, (i) => i.copyWith(chain: 'stagenet')),
            (e) => kind(e, SwapErrorKind.wrongChain),
            false,
          ),
          (
            'the node is behind its headers',
            (b) => editInfo(b, (i) => i.copyWith(headers: i.headers + 1)),
            (e) => kind(e, SwapErrorKind.nodeSyncing),
            false,
          ),
          (
            'the node is in initial block download',
            (b) => editInfo(b, (i) => i.copyWith(initialSync: true)),
            (e) => kind(e, SwapErrorKind.nodeSyncing),
            false,
          ),
          (
            'the output is spent',
            (b) => b.node.out = null,
            (e) => kind(e, SwapErrorKind.notFunded),
            false,
          ),
          (
            'the funding loses its depth',
            (b) => editOut(b, (o) => o.copyWith(confirmations: testDepth - 1)),
            (e) => kind(e, SwapErrorKind.shallow),
            false,
          ),
        ];
    for (final (caseName, meanwhile, cause, sent) in cases) {
      for (final during in ['the record', 'the signature']) {
        final name = '$caseName during $during';
        final b = await Bench.create();
        var party = b.party(b.payee);
        TransactionRecord record = b.keep;
        if (during == 'the record') {
          record = (txid, rawHex) {
            meanwhile(b);
            b.keep(txid, rawHex);
          };
        } else {
          party = b.party(
            b.payee,
            signer: SlowSigner(b.signer, () => meanwhile(b)),
          );
        }
        SoqTransaction? tr;
        SwapException? err;
        try {
          tr = await claimContract(
            b.node,
            party,
            b.terms,
            b.funded.txid,
            b.funded.vout,
            b.preimage,
            SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
            inclusion,
            record,
            fees: b.node,
          );
        } on SwapException catch (e) {
          err = e;
          tr = e.transaction;
        }
        if (tr == null || b.signer.signs != 1 || b.record.length != 1) {
          fail(
            '$name: transaction returned ${tr != null}, ${b.signer.signs} '
            'signatures, ${b.record.length} records; want the claim signed '
            'and recorded once',
          );
        }
        if (sent) {
          expect(
            err == null &&
                b.node.sent.length == 1 &&
                b.node.sent[0] == tr.serializeHex() &&
                b.node.calls == 5,
            isTrue,
            reason:
                '$name: got $err, ${b.node.sent.length} broadcasts and '
                '${b.node.calls} calls of the node; want the claim sent '
                'after a second audit of two reads',
          );
          continue;
        }
        expect(
          err != null &&
              err.isKind(SwapErrorKind.lockTooNear) &&
              b.node.sent.isEmpty,
          isTrue,
          reason:
              '$name: got $err and ${b.node.sent.length} broadcasts, want '
              'lockTooNear and none',
        );
        if (err == null) continue;
        if (cause != null) {
          expect(cause(err), isTrue, reason: '$name: got $err, the cause kept');
        }
        expect(
          err.toString(),
          contains('nothing was sent'),
          reason: '$name: the refusal says that nothing was sent',
        );
        holdsNoItem(name, err, [b.preimage]);
      }
    }

    // The second read is made with no record too: the signer alone can
    // take the tip into the margin.
    var b = await Bench.create();
    final party = b.party(
      b.payee,
      signer: SlowSigner(b.signer, () => at(edge + 1)(b)),
    );
    var e = await refusal(
      claimContract(
        b.node,
        party,
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
        inclusion,
        null,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.lockTooNear) &&
          e.transaction != null &&
          b.signer.signs == 1 &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'no record, the tip moves one block inside the margin during the '
          'signature: got $e, transaction returned ${e.transaction != null}, '
          '${b.signer.signs} signatures, ${b.node.sent.length} broadcasts; '
          'want lockTooNear beside the signed claim and no broadcast',
    );

    // A record that refuses ends the call there: the node is not asked
    // again.
    b = await Bench.create();
    e = await refusal(
      claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
        inclusion,
        (_, _) => throw Exception('no'),
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.record) &&
          !e.isKind(SwapErrorKind.lockTooNear) &&
          b.node.calls == 2,
      isTrue,
      reason:
          'a refusing record: got $e after ${b.node.calls} calls of the '
          'node, want record after the two of the audit',
    );
  });

  // Not in the Go tests, whose client gives rpc.ErrUnknownOutcome from a
  // broadcast alone: an adapter may throw unknownOutcome from a read. A
  // second audit that fails so is no outcome to send again: nothing was
  // sent, and the audit did not run at the new tip. The refusal is
  // lockTooNear beside the signed claim, and unknownOutcome is nowhere in
  // it, at the read of the chain and at the read of the output alike. Any
  // other kind an adapter throws is still found in the refusal.
  test('TestClaimSecondAuditFailingAfterTheRecordIsNoOutcomeToSend', () async {
    const inclusion = 6;
    const unknown = SwapException(SwapErrorKind.unknownOutcome, 'no reply');
    const down = SwapException(SwapErrorKind.transient, 'connection refused');
    final cases = <(String, void Function(Bench), SwapErrorKind?)>[
      (
        "the adapter's unknownOutcome at the read of the chain",
        (b) => b.node.infoErr = unknown,
        null,
      ),
      (
        "the adapter's unknownOutcome at the read of the output",
        (b) => b.node.outErr = unknown,
        null,
      ),
      (
        "the adapter's transient at the read of the chain",
        (b) => b.node.infoErr = down,
        SwapErrorKind.transient,
      ),
    ];
    for (final (name, meanwhile, kept) in cases) {
      final b = await Bench.create();
      void failing(String txid, String rawHex) {
        meanwhile(b);
        b.keep(txid, rawHex);
      }

      final e = await refusal(
        claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
          inclusion,
          failing,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(SwapErrorKind.lockTooNear) &&
            !e.isKind(SwapErrorKind.unknownOutcome) &&
            (kept == null || e.isKind(kept)) &&
            e.transaction != null &&
            b.signer.signs == 1 &&
            b.record.length == 1 &&
            b.node.sent.isEmpty,
        isTrue,
        reason:
            '$name: got $e, transaction returned ${e.transaction != null}, '
            '${b.signer.signs} signatures, ${b.record.length} records, '
            '${b.node.sent.length} broadcasts; want lockTooNear and no '
            'unknownOutcome beside the claim signed and recorded once, '
            'nothing sent',
      );
      expect(
        e.toString(),
        contains('nothing was sent'),
        reason: '$name: the refusal says that nothing was sent',
      );
      holdsNoItem(name, e, [b.preimage]);
    }
  });

  // Not in the Go tests: an outpoint's value and script are fixed by its
  // transaction id, so a node gives one of each at every read.
  // claimContract builds the claim on the output of the first audit, and
  // the claim's signature commits to its value. A second audit that reads
  // another value, or another script, ends the call with lockTooNear and
  // the refusal inside it, the signed claim beside it: the signer was asked
  // once, the record holds the claim, and nothing was sent. A second read
  // at another depth is no refusal: the claim does not commit to the
  // height of the output's block.
  test('TestClaimSendsNothingWhenTheSecondAuditReadsAnotherOutput', () async {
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
      final once = first(b.node.out!);
      final again = second(b.node.out!);
      b.node
        ..out = once
        ..outAgain = again;
      SoqTransaction? tr;
      SwapException? err;
      try {
        tr = await claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          b.funded.vout,
          b.preimage,
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate),
          6,
          b.keep,
          fees: b.node,
        );
      } on SwapException catch (e) {
        err = e;
        tr = e.transaction;
      }
      if (tr == null || b.signer.signs != 1 || b.record.length != 1) {
        fail(
          '$name: got $err, transaction returned ${tr != null}, '
          '${b.signer.signs} signatures, ${b.record.length} records; want '
          'the claim signed and recorded once',
        );
      }
      expect(
        b.record[0],
        '${tr.txid()} ${tr.serializeHex()}',
        reason: '$name: the record holds the claim',
      );
      expect(
        () => verifySpend(tr!, b.terms.params, once.value, b.verifier),
        returnsNormally,
        reason: '$name: the claim is built on the value of the first audit',
      );
      expect(b.node.withMempool, [
        true,
        true,
      ], reason: '$name: the output is read twice with the mempool');
      if (sent) {
        expect(
          err == null && b.node.sent.length == 1,
          isTrue,
          reason:
              '$name: got $err and ${b.node.sent.length} broadcasts, want '
              'the claim sent',
        );
        expect(b.node.sent[0], tr.serializeHex(), reason: '$name: the claim');
        continue;
      }
      expect(
        err != null &&
            err.kind == SwapErrorKind.lockTooNear &&
            err.isKind(SwapErrorKind.fundedOutput) &&
            b.node.sent.isEmpty,
        isTrue,
        reason:
            '$name: got $err and ${b.node.sent.length} broadcasts, want '
            'lockTooNear with fundedOutput inside and none',
      );
      if (err == null) continue;
      final text = err.toString();
      expect(
        text,
        contains('nothing was sent'),
        reason: '$name: the refusal says that nothing was sent',
      );
      if (once.value != again.value) {
        expect(
          text.contains('${once.value}') && text.contains('${again.value}'),
          isTrue,
          reason: '$name: the refusal names both values: $err',
        );
      }
      holdsNoItem(name, err, [b.preimage]);
    }
  });

  // refundContract sends from the lock height on and refuses below it.
  // Not in the Go tests, where the index is a uint32: an output index
  // outside 32 bits is refused with the id, before the output is read, by
  // every call that names one. A Dart int would otherwise reach the node
  // and the audit's answer, or fail at the transaction's input with an
  // error of no kind.
  test('TestAnOutputIndexOutside32BitsIsRefused', () async {
    for (final vout in [-1, 0, 0xffffffff, 1 << 32]) {
      final refused = vout < 0 || vout > 0xffffffff;
      final spend = SwapSpend(
        payToAddress: (await Bench.create()).payee.address,
        feeRate: testFeeRate,
      );
      final calls = <String, Future<Object?> Function(Bench)>{
        'auditFunding': (b) => auditFunding(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          vout,
          1,
        ),
        'claimContract': (b) => claimContract(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          vout,
          b.preimage,
          spend,
          1,
          b.keep,
          fees: b.node,
        ),
        'claimPublicSecret': (b) => claimPublicSecret(
          b.node,
          b.party(b.payee),
          b.terms,
          b.funded.txid,
          vout,
          b.preimage,
          spend,
          b.keep,
          fees: b.node,
        ),
        'refundContract': (b) {
          b.at(testLockHeight);
          return refundContract(
            b.node,
            b.party(b.payer),
            b.p,
            b.funded.txid,
            vout,
            SwapSpend(payToAddress: b.stranger.address, feeRate: testFeeRate),
            b.keep,
            fees: b.node,
          );
        },
        'findSecret': (b) => findSecret(b.node, b.p, b.funded.txid, vout, 5),
      };
      for (final MapEntry(key: name, value: call) in calls.entries) {
        final b = await Bench.create();
        if (!refused) {
          // The ends of the range pass the check: each call reads the
          // output, or the chain for findSecret, and goes on.
          Object? e;
          try {
            await call(b);
          } on SwapException catch (x) {
            e = x;
          }
          expect(
            e is SwapException && e.isKind(SwapErrorKind.outpoint),
            isFalse,
            reason: '$name at vout $vout: got $e, want no outpoint refusal',
          );
          expect(
            name == 'findSecret'
                ? b.node.calls > 0
                : b.node.withMempool.isNotEmpty,
            isTrue,
            reason: '$name at vout $vout: the node was not read',
          );
          continue;
        }
        final e = await refusal(call(b));
        expect(
          e.isKind(SwapErrorKind.outpoint) && e.transaction == null,
          isTrue,
          reason: '$name at vout $vout: got $e, want outpoint',
        );
        expect(
          b.node.withMempool,
          isEmpty,
          reason: '$name at vout $vout: the output was read',
        );
        b.quiet('$name at vout $vout');
      }
    }
  });

  test('TestRefundFromTheLockHeightOn', () async {
    SwapSpend spend(Bench b) =>
        SwapSpend(payToAddress: b.stranger.address, feeRate: testFeeRate);

    var b = await Bench.create();
    b.at(testLockHeight - 1);
    var e = await refusal(
      refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        spend(b),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.beforeLockHeight) && e.transaction == null,
      isTrue,
      reason: 'one block below the lock height: got $e',
    );
    b.quiet('one block below the lock height');

    // At the lock height, on a node that prints no activation heights: the
    // refund asks for no activation rule and no depth.
    b = await Bench.create();
    b.at(testLockHeight);
    editInfo(b, (i) => i.copyWith(activationHeights: {}));
    editOut(b, (o) => o.copyWith(value: testFundedValue + 7, confirmations: 0));
    final tr = await refundContract(
      b.node,
      b.party(b.payer),
      b.p,
      b.funded.txid,
      b.funded.vout,
      spend(b),
      b.keep,
      fees: b.node,
    );
    expect(
      () => verifySpend(tr, b.p, testFundedValue + 7, b.verifier),
      returnsNormally,
      reason: "the refund verifies against the node's value",
    );
    expect(
      testFundedValue + 7 - tr.outputs[0].value,
      largestForm(tr).estimateFee(testFeeRate),
      reason: 'the fee at the rate asked',
    );
    expect(tr.inputs[0].witness, hasLength(refundItems));
    expect(
      b.record.length == 1 &&
          b.node.sent.length == 1 &&
          b.node.sent[0] == tr.serializeHex() &&
          b.node.withMempool[0],
      isTrue,
      reason:
          '${b.record.length} records, ${b.node.sent.length} broadcasts, '
          'mempool read ${b.node.withMempool}; want the refund recorded '
          'once, sent once, the output read with the mempool',
    );

    // Not in the Go test: a record that refuses stops the broadcast, and the
    // signed refund rides on the refusal.
    b = await Bench.create();
    b.at(testLockHeight);
    final full = Exception('disk full');
    e = await refusal(
      refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        spend(b),
        (_, _) => throw full,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.record) &&
          wraps(e, full) &&
          e.transaction != null &&
          b.node.sent.isEmpty,
      isTrue,
      reason:
          'a refusing record: got $e, transaction returned '
          '${e.transaction != null}, ${b.node.sent.length} broadcasts; want '
          'record, the refund and nothing sent',
    );

    b = await Bench.create();
    b.at(testLockHeight);
    e = await refusal(
      refundContract(
        b.node,
        b.party(b.payer),
        b.p,
        b.funded.txid,
        b.funded.vout,
        SwapSpend(payToAddress: b.elsewhere.address, feeRate: testFeeRate),
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.destination) && e.transaction == null,
      isTrue,
      reason: 'a destination of another network: got $e',
    );
    b.quiet('a destination of another network');

    void otherScript(Bench b) =>
        editOut(b, (o) => o.copyWith(scriptPubKeyHex: '5620${'11' * 32}'));
    final cases =
        <String, ((SwapParty, V6Params) Function(Bench), SwapErrorKind, bool)>{
          'the party is the payee': (
            (b) => (b.party(b.payee), b.p),
            SwapErrorKind.wrongKey,
            true,
          ),
          "the party's address is of another network": (
            (b) => (b.party(b.elsewhere), b.p),
            SwapErrorKind.network,
            true,
          ),
          'a lock height of zero': (
            (b) => (b.party(b.payer), b.p.copyWith(lockHeight: 0)),
            SwapErrorKind.lockHeight,
            true,
          ),
          'the node is on another chain': (
            (b) {
              editInfo(b, (i) => i.copyWith(chain: 'stagenet'));
              return (b.party(b.payer), b.p);
            },
            SwapErrorKind.wrongChain,
            false,
          ),
          'the node is in initial sync': (
            (b) {
              editInfo(b, (i) => i.copyWith(initialSync: true));
              return (b.party(b.payer), b.p);
            },
            SwapErrorKind.nodeSyncing,
            false,
          ),
          'the output is spent or absent': (
            (b) {
              b.node.out = null;
              return (b.party(b.payer), b.p);
            },
            SwapErrorKind.notFunded,
            false,
          ),
          'the output is another contract': (
            (b) {
              otherScript(b);
              return (b.party(b.payer), b.p);
            },
            SwapErrorKind.fundedOutput,
            false,
          ),
        };
    for (final MapEntry(key: name, value: (change, want, beforeNode))
        in cases.entries) {
      final b = await Bench.create();
      b.at(testLockHeight);
      final (party, p) = change(b);
      final e = await refusal(
        refundContract(
          b.node,
          party,
          p,
          b.funded.txid,
          b.funded.vout,
          spend(b),
          b.keep,
          fees: b.node,
        ),
      );
      expect(
        e.isKind(want) && e.transaction == null,
        isTrue,
        reason: '$name: got $e, want $want',
      );
      if (beforeNode) {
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
  });

  test('TestFindSecretReadsTheMinedSpendOfTheOutpoint', () async {
    final b = await Bench.create();
    final claim = b.claim();
    final refund = b.refund();
    final other = b.funded.copyWith(vout: b.funded.vout + 1);
    b.at(8);
    b.node.blocks = {
      5: blockJson(),
      6: blockJson([
        (
          txid: 'spend-of-another-output',
          spent: other,
          witness: claim.inputs[0].witness,
        ),
      ]),
      7: blockJson([
        (txid: claim.txid(), spent: b.funded, witness: claim.inputs[0].witness),
      ]),
      8: blockJson(),
    };
    final found = await findSecret(
      b.node,
      b.p,
      b.funded.txid,
      b.funded.vout,
      5,
    );
    expect(found.secret, b.preimage, reason: 'the secret from the claim');
    expect(found.spender, claim.txid(), reason: 'the claim is the spender');
    expect(b.node.read, [5, 6, 7], reason: 'blocks read');

    // A node takes a transaction id in either case, so auditFunding passes
    // with one in upper case. findSecret finds the same spend under it.
    final upper = await findSecret(
      b.node,
      b.p,
      b.funded.txid.toUpperCase(),
      b.funded.vout,
      5,
    );
    expect(upper.secret, b.preimage, reason: "the outpoint's id in upper case");
    expect(upper.spender, claim.txid());
    // An id that is not 64 hexadecimal digits is refused, and the node is
    // not asked: a node reads some such spellings as an id, and no block
    // prints one of them. The empty id equals the absent id of a coinbase
    // input, so without the refusal output 0 of it reads as refunded by the
    // coinbase.
    for (final id in [
      '',
      b.funded.txid.substring(0, 62),
      '${b.funded.txid}7a',
      'zz${b.funded.txid.substring(2)}',
    ]) {
      final calls = b.node.calls;
      final e = await refusal(findSecret(b.node, b.p, id, 0, 5));
      expect(
        e.isKind(SwapErrorKind.outpoint) &&
            e.spender == '' &&
            b.node.calls == calls,
        isTrue,
        reason:
            'the id "$id": got "${e.spender}" and $e after '
            '${b.node.calls - calls} calls of the node; want outpoint, no '
            'spender and no call',
      );
    }

    var e = await refusal(
      findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 8),
    );
    expect(
      e.isKind(SwapErrorKind.noSpend) && e.spender == '',
      isTrue,
      reason: "from above the claim's block: got $e, want noSpend",
    );
    await expectLater(
      findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 9),
      throwsKind(SwapErrorKind.noSpend),
      reason: 'from above the tip',
    );
    await expectLater(
      findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 4),
      throwsKind(SwapErrorKind.permanent),
      reason: "from a height the node has no block for: the node's error",
    );

    // A node that is behind its headers or in initial block download has
    // not read the chain to its end: where it finds no spend it says so in
    // place of noSpend, and a spend it does hold is returned all the same.
    // Each case sets both fields.
    final behind = <String, void Function()>{
      'behind its headers': () =>
          editInfo(b, (i) => i.copyWith(headers: 9, initialSync: false)),
      'in initial block download': () =>
          editInfo(b, (i) => i.copyWith(headers: 8, initialSync: true)),
    };
    for (final MapEntry(key: name, value: edit) in behind.entries) {
      edit();
      final e = await refusal(
        findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 8),
      );
      expect(
        e.isKind(SwapErrorKind.nodeSyncing) &&
            !e.isKind(SwapErrorKind.noSpend) &&
            e.spender == '',
        isTrue,
        reason:
            'no spend on a node $name: got "${e.spender}" and $e, want '
            'nodeSyncing',
      );
      final found = await findSecret(
        b.node,
        b.p,
        b.funded.txid,
        b.funded.vout,
        5,
      );
      expect(found.secret, b.preimage, reason: 'the claim on a node $name');
    }
    editInfo(b, (i) => i.copyWith(headers: 8, initialSync: false));

    // The block at the tip is read.
    b.node.blocks[7] = blockJson();
    b.node.blocks[8] = blockJson([
      (txid: claim.txid(), spent: b.funded, witness: claim.inputs[0].witness),
    ]);
    final atTip = await findSecret(
      b.node,
      b.p,
      b.funded.txid,
      b.funded.vout,
      5,
    );
    expect(
      atTip.secret,
      b.preimage,
      reason: 'the claim in the block at the tip',
    );
    b.node.blocks[8] = blockJson();

    b.node.blocks[7] = blockJson([
      (txid: refund.txid(), spent: b.funded, witness: refund.inputs[0].witness),
    ]);
    e = await refusal(findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 5));
    expect(
      e.isKind(SwapErrorKind.noSecret) && e.spender == refund.txid(),
      isTrue,
      reason:
          'a refund: got "${e.spender}" and $e; want noSecret with the '
          "refund's id",
    );

    b.node.blocks[7] = blockJson([
      (
        txid: claim.txid(),
        spent: b.funded,
        witness: [
          [0xab],
        ],
      ),
    ]).replaceFirst('"ab"', '"zz"');
    e = await refusal(findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 7));
    expect(
      !e.isKind(SwapErrorKind.noSecret) && !e.isKind(SwapErrorKind.noSpend),
      isTrue,
      reason: 'a witness item that is not hexadecimal: got $e',
    );
    // Not in the Go test: the refusal is nodeReply with the spender.
    expect(
      e.isKind(SwapErrorKind.nodeReply) && e.spender == claim.txid(),
      isTrue,
      reason: 'a witness item that is not hexadecimal: got $e',
    );
    b.node.blocks[7] = '{';
    e = await refusal(findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 7));
    expect(
      !e.isKind(SwapErrorKind.noSpend),
      isTrue,
      reason: 'a block that is not JSON: got $e',
    );
    // Not in the Go test: the refusal is nodeReply with no spender.
    expect(
      e.isKind(SwapErrorKind.nodeReply) && e.spender == '',
      isTrue,
      reason: 'a block that is not JSON: got $e',
    );
    b.node.blockErr = const SwapException(
      SwapErrorKind.unknownOutcome,
      'the node fails on a block',
    );
    await expectLater(
      findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 5),
      throwsKind(SwapErrorKind.unknownOutcome),
      reason: 'a node that fails on a block',
    );
    b.node.infoErr = const SwapException(
      SwapErrorKind.transient,
      'the node fails',
    );
    await expectLater(
      findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 5),
      throwsKind(SwapErrorKind.transient),
      reason: 'a node that fails',
    );
  });

  // A node started with -witnessprune prints an old block without witness
  // data. The claim in such a block shows no items at all, which is no
  // refund: every spend of the contract that a node runs carries the
  // witnessScript. findSecret gives that spend a refusal of its own, with
  // the spender's id.
  test('TestFindSecretNamesASpendPrintedWithoutItsWitness', () async {
    final b = await Bench.create();
    final claim = b.claim();
    b.at(8);
    final absent = blockJson([
      (txid: claim.txid(), spent: b.funded, witness: const []),
    ]);
    final outpoint = '"txid":"${b.funded.txid}","vout":${b.funded.vout}';
    final empty = absent.replaceFirst(
      '$outpoint}',
      '$outpoint,"txinwitness":[]}',
    );
    expect(
      !absent.contains('txinwitness') && empty.contains('"txinwitness":[]'),
      isTrue,
      reason: 'the fixture: $absent and $empty',
    );
    for (final MapEntry(key: name, value: printed) in {
      'no txinwitness field': absent,
      'an empty txinwitness': empty,
    }.entries) {
      b.node.blocks = {7: printed, 8: blockJson()};
      b.node.asked.clear();
      final e = await refusal(
        findSecret(b.node, b.p, b.funded.txid, b.funded.vout, 7),
      );
      expect(
        e.isKind(SwapErrorKind.noWitness) &&
            !e.isKind(SwapErrorKind.noSecret) &&
            e.spender == claim.txid(),
        isTrue,
        reason:
            '$name: got "${e.spender}" and $e; want noWitness with the '
            "spender's id",
      );
    }
  });

  // A node's gettxout reads "0x" before an id, and characters after it, as
  // the id alone. The calls that read an output hold the id to 64
  // hexadecimal digits, as findSecret does, so the outpoint they return is
  // one the builders and findSecret take.
  test(
    'TestAnOutpointIdIsSixtyFourHexadecimalDigitsWhereverAnOutputIsRead',
    () async {
      SwapSpend spend(Bench b) =>
          SwapSpend(payToAddress: b.payee.address, feeRate: testFeeRate);
      final id = '7a' * 32;
      for (final spelled in [
        '0x$id',
        '${id}zz',
        ' $id',
        id.substring(0, 62),
        '',
      ]) {
        final b = await Bench.create();
        await expectLater(
          auditFunding(b.node, b.party(b.payee), b.terms, spelled, 1, 1),
          throwsKind(SwapErrorKind.outpoint),
          reason: 'auditFunding of the id "$spelled"',
        );
        final claim = await refusal(
          claimContract(
            b.node,
            b.party(b.payee),
            b.terms,
            spelled,
            1,
            b.preimage,
            spend(b),
            6,
            b.keep,
            fees: b.node,
          ),
        );
        expect(
          claim.isKind(SwapErrorKind.outpoint) && claim.transaction == null,
          isTrue,
          reason: 'claimContract of the id "$spelled": got $claim',
        );
        b.at(testLockHeight);
        final refund = await refusal(
          refundContract(
            b.node,
            b.party(b.payer),
            b.p,
            spelled,
            1,
            spend(b),
            b.keep,
            fees: b.node,
          ),
        );
        expect(
          refund.isKind(SwapErrorKind.outpoint) && refund.transaction == null,
          isTrue,
          reason: 'refundContract of the id "$spelled": got $refund',
        );
        expect(
          b.node.withMempool,
          isEmpty,
          reason: 'the id "$spelled": the node was asked for the output',
        );
        b.quiet('the id $spelled');
      }
      final b = await Bench.create();
      await auditFunding(
        b.node,
        b.party(b.payee),
        b.terms,
        id.toUpperCase(),
        1,
        1,
      );
    },
  );

  // The terms refuse an amount below minAmount before the node is asked.
  // minAmount is the least value buildClaim takes at minAmountFeeRate,
  // twice recommendedFeeRate, at every lock height the terms allow: the fee
  // of the largest claim, largestClaimVSize at maxLockHeight, and
  // softDustLimit for its one output. A refund is the smaller transaction
  // and takes it too.
  test('TestTermsRefuseAnAmountNoClaimCanSpend', () async {
    final b = await Bench.create();
    Utxo at(int amount) => b.funded.copyWith(value: amount);
    final p = b.p.copyWith(lockHeight: maxLockHeight);
    expect(
      minAmount == 4352000 && minAmountFeeRate == 2 * recommendedFeeRate,
      isTrue,
      reason:
          'minAmount $minAmount at minAmountFeeRate $minAmountFeeRate, want '
          '4,352,000 at 2,000',
    );
    SoqTransaction claimAt(int amount, int rate) => buildClaim(
      params: p,
      funded: at(amount),
      preimage: b.preimage,
      payToAddress: b.payee.address,
      feeRateShorsPerVB: rate,
      signer: b.m,
      signerAddress: b.payee.address,
      verifier: b.verifier,
    );
    final one = claimAt(minAmount, 1);
    expect(
      minAmount - one.outputs[0].value,
      largestClaimVSize,
      reason: 'a claim at 1 shor a vB and maxLockHeight pays largestClaimVSize',
    );
    final claim = claimAt(minAmount, minAmountFeeRate);
    expect(
      claim.outputs[0].value,
      softDustLimit,
      reason:
          'a claim of minAmount at minAmountFeeRate and maxLockHeight leaves '
          'softDustLimit',
    );
    expect(
      () => claimAt(minAmount - 1, minAmountFeeRate),
      throwsKind(SwapErrorKind.txBelowDust),
      reason:
          'a claim of one shor less at maxLockHeight: minAmount is the '
          'least amount a claim takes at minAmountFeeRate',
    );
    buildRefund(
      params: p,
      funded: at(minAmount),
      payToAddress: b.payer.address,
      feeRateShorsPerVB: minAmountFeeRate,
      signer: b.m,
      signerAddress: b.payer.address,
      verifier: b.verifier,
    );

    final small = b.terms.copyWith(amount: minAmount - 1);
    final f = benchFunding(b);
    final e = await refusal(
      fundContract(b.node, b.party(b.payer), small, f, b.keep, fees: b.node),
    );
    expect(
      e.isKind(SwapErrorKind.txBelowDust) &&
          e.transaction == null &&
          b.node.calls == 0,
      isTrue,
      reason:
          'fundContract of minAmount less one shor: got $e, '
          '${b.node.calls} calls of the node; want txBelowDust before the '
          'node is asked',
    );
    b.quiet('an amount below minAmount');
    await expectLater(
      auditFunding(
        b.node,
        b.party(b.payee),
        small,
        b.funded.txid,
        b.funded.vout,
        1,
      ),
      throwsKind(SwapErrorKind.txBelowDust),
      reason: 'auditFunding of terms below minAmount',
    );

    final least = b.terms.copyWith(amount: minAmount);
    await fundContract(b.node, b.party(b.payer), least, f, null, fees: b.node);
  });

  // Not in the Go tests: a tip below zero is a chain no node holds. A call
  // that reads the tip through readChain, every call but findSecret, refuses
  // it with nodeReply once the chain and the sync are read, before the
  // signer is asked and before anything is sent. A tip of zero is read as
  // it stands.
  test('TestANodeCallReadsNoTipBelowZero', () async {
    for (final tip in [-1, -maxInt64 - 1]) {
      final b = await Bench.create();
      b.at(tip);
      final audit = await failureOf(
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
        audit is SwapException && audit.isKind(SwapErrorKind.nodeReply),
        isTrue,
        reason: 'tip $tip: auditFunding got $audit, want nodeReply',
      );
      final public = await failureOf(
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
        public is SwapException && public.isKind(SwapErrorKind.nodeReply),
        isTrue,
        reason: 'tip $tip: claimPublicSecret got $public, want nodeReply',
      );
      final claim = b.claim();
      b.waiting(claim, testClaimFee);
      final raise = await failureOf(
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
        raise is SwapException && raise.isKind(SwapErrorKind.nodeReply),
        isTrue,
        reason: 'tip $tip: raiseSpend got $raise, want nodeReply',
      );
      b.quiet('tip $tip');
    }

    // A tip of zero, a chain of its first block alone, is read as it
    // stands: the audit finds the deployments the depth above it inactive,
    // and a waiting claim is raised.
    final b = await Bench.create();
    b.at(0);
    final audit = await failureOf(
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
      audit is SwapException && audit.isKind(SwapErrorKind.notActive),
      isTrue,
      reason: 'tip 0: auditFunding got $audit, want notActive',
    );
    b.quiet('tip 0');
    final claim = b.claim();
    b.waiting(claim, testClaimFee);
    final child = await raiseSpend(
      b.node,
      b.party(b.payee),
      b.terms,
      claim,
      const Raising(feeRate: 20000),
      b.keep,
      fees: b.node,
    );
    expect(b.node.sent, [
      child.serializeHex(),
    ], reason: 'tip 0: the child of the claim is sent');
  });
}
