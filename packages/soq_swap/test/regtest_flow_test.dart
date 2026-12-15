// The whole flow of a swap with both stand-ins of the swap guide's task 7,
// against a real node: one honest swap and one swap that ends in two
// refunds, on a regtest soqucoind this test starts and stops
// (test/support/regtest.dart).
//
// The flow is the functions of the first part of this file. They take a
// party's Soqucoin side as a SoqNode and a FeeSource, and its side on the
// other chain as an OtherChainLeg, and nothing else: no type that says
// what answers either. The second part is the wiring, which does know: the
// fee source is the stub, FixedFeeSource, and the leg is the stand-in,
// SoqStandInLeg, a second contract on the same node. So the "other chain"
// of this run is the regtest chain itself, and a block mined moves both.
//
// It runs only when SOQUCOIND names a soqucoind 2.7.0 binary, and is
// skipped otherwise. The keys are fresh for each run; each party holds
// one key for each chain, and each signer holds its own key alone.
@Timeout(Duration(minutes: 10))
library;

import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:soq_swap/lockpair.dart';
import 'package:soq_swap/other_chain.dart';
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/regtest.dart';
import 'support/regtest_keys.dart';
import 'support/rpc_node.dart';
import 'support/world.dart';

// ---------------------------------------------------------------------
// The flow. Nothing below this line and above the wiring names what is
// behind a FeeSource or an OtherChainLeg.
// ---------------------------------------------------------------------

/// One party of a swap as the flow holds it.
final class Side {
  Side({
    required this.name,
    required this.node,
    required this.fees,
    required this.party,
    required this.inputs,
    required this.record,
    required this.leg,
  });

  final String name;

  /// The party's Soqucoin side: its node, its fee source, itself, the
  /// payment outputs its next funding spends, and its record.
  final SoqNode node;
  final FeeSource fees;
  final SwapParty party;
  final Future<List<Utxo>> Function() inputs;
  final TransactionRecord record;

  /// The party's side on the other chain.
  final OtherChainLeg leg;

  /// The hash of the party's key on Soqucoin, as a contract names it.
  Uint8List get keyHash => v6KeyHash(party.signer.publicKeyFor(party.address));
}

/// What the two parties agree before either funds: the amounts, the
/// blocks each lock lies above its chain's tip when it is funded, the
/// value lines of the Soqucoin side, and the blocks a claim is given to
/// get into a block on either chain.
final class Agreed {
  const Agreed({
    required this.soqAmount,
    required this.otherAmount,
    required this.soqLockBlocks,
    required this.otherLockBlocks,
    required this.line30,
    required this.line120,
    required this.inclusion,
  });

  final int soqAmount;
  final int otherAmount;
  final int soqLockBlocks;
  final int otherLockBlocks;
  final int line30;
  final int line120;
  final int inclusion;

  /// The confirmations the Soqucoin side waits for.
  int get soqDepth => minDepth(soqAmount, line30, line120);
}

/// Both contracts of a swap, funded and audited.
typedef Locked = ({
  Uint8List secret,
  SwapTerms soqTerms,
  Utxo soqOutput,
  LegContract otherContract,
  LegLock fundedLock,
  LegLock auditedLock,
});

/// Waits until [blocks] more blocks lie on both chains.
typedef Wait = Future<void> Function(int blocks);

typedef Say = void Function(String line);

/// The first half of a swap, the same whether it ends in two claims or two
/// refunds. The initiator draws the secret and funds the contract on
/// Soqucoin first. The participant audits it at the depth and funds the
/// contract on the other chain second, against the lock it audited. The
/// initiator audits that one at its leg's depth.
Future<Locked> lockBoth(
  Side initiator,
  Side participant,
  Agreed a,
  Uint8List secret,
  Wait wait,
  Say say,
) async {
  final hash = sha256Of(secret);

  final soqTip = (await initiator.node.getBlockchainInfo()).blocks;
  final soqTerms = SwapTerms(
    params: V6Params(
      hash: hash,
      payeeKeyHash: participant.keyHash,
      payerKeyHash: initiator.keyHash,
      lockHeight: soqTip + a.soqLockBlocks,
    ),
    amount: a.soqAmount,
    line30: a.line30,
    line120: a.line120,
  );
  final funded = await fundContract(
    initiator.node,
    initiator.party,
    soqTerms,
    Funding(
      inputs: await initiator.inputs(),
      changeAddress: initiator.party.address,
      first: true,
    ),
    initiator.record,
    fees: initiator.fees,
  );
  final soqOutput = funded.output;
  say(
    '${initiator.name} funds ${soqOutput.txid}:${soqOutput.vout} on '
    'Soqucoin first: ${soqOutput.value} shors, lock height '
    '${soqTerms.params.lockHeight}, tip $soqTip',
  );

  await wait(a.soqDepth);
  // The time is taken before the audit is asked: the pair check counts
  // from it.
  final readAt = DateTime.now();
  final audited = await auditFunding(
    participant.node,
    participant.party,
    soqTerms,
    soqOutput.txid,
    soqOutput.vout,
    a.soqDepth + a.inclusion,
  );
  say(
    '${participant.name} audits it: ${audited.output.value} shors at '
    '${audited.confirmations} confirmations, tip ${audited.tip}',
  );

  final otherTip = await participant.leg.tip();
  final otherContract = LegContract(
    secretHash: hash,
    claimKeyHash: initiator.leg.keyHash(),
    refundKeyHash: participant.leg.keyHash(),
    lockHeight: otherTip + a.otherLockBlocks,
  );
  final fundedLock = await participant.leg.fundSecond(
    otherContract,
    a.otherAmount,
    SwapLock(
      chain: LockChain.soqucoin,
      lockHeight: soqTerms.params.lockHeight,
      tip: audited.tip,
      readAt: readAt,
      depth: a.soqDepth,
      inclusion: a.inclusion,
    ),
  );
  say(
    '${participant.name} funds ${fundedLock.outPoint} on the other chain '
    'second: ${fundedLock.value} base units, lock height '
    '${otherContract.lockHeight}, tip ${fundedLock.tip}',
  );

  await wait(fundedLock.depth);
  final auditedLock = await initiator.leg.audit(
    otherContract,
    a.otherAmount,
    fundedLock.outPoint,
    a.inclusion,
  );
  say(
    '${initiator.name} audits it: ${auditedLock.value} base units at the '
    "leg's depth of ${auditedLock.depth}, tip ${auditedLock.tip}",
  );
  return (
    secret: secret,
    soqTerms: soqTerms,
    soqOutput: soqOutput,
    otherContract: otherContract,
    fundedLock: fundedLock,
    auditedLock: auditedLock,
  );
}

/// The honest end. The initiator claims on the other chain, which shows
/// the secret there. The participant reads it from its leg and claims on
/// Soqucoin with it. Returns the two claims' ids and the secret the
/// participant read.
Future<({String otherClaim, SoqTransaction soqClaim, Uint8List shown})>
claimBoth(
  Side initiator,
  Side participant,
  Agreed a,
  Locked l,
  Wait wait,
  Say say,
) async {
  final otherClaim = await initiator.leg.claim(
    l.auditedLock,
    l.secret,
    a.inclusion,
  );
  say('${initiator.name} claims on the other chain: $otherClaim');
  await wait(1);

  final shown = await participant.leg.readSecret(l.fundedLock);
  say('${participant.name} reads the secret from its leg');
  final soqClaim = await claimContract(
    participant.node,
    participant.party,
    l.soqTerms,
    l.soqOutput.txid,
    l.soqOutput.vout,
    shown,
    SwapSpend(payToAddress: participant.party.address),
    a.inclusion,
    participant.record,
    fees: participant.fees,
  );
  say('${participant.name} claims on Soqucoin with it: ${soqClaim.txid()}');
  await wait(1);
  return (otherClaim: otherClaim, soqClaim: soqClaim, shown: shown);
}

/// The other end: the initiator never claims. Each refund is refused
/// while its chain's tip is below its lock height. Once the other chain's
/// tip leaves the initiator's claim too few blocks, that claim is refused
/// and the secret stays private. The participant refunds on the other
/// chain from its lock height, and the initiator on Soqucoin from its own,
/// which comes later. Returns the two refunds and what each early ask was
/// answered.
Future<
  ({
    String otherRefund,
    SoqTransaction soqRefund,
    OtherChainException otherEarly,
    SwapException soqEarly,
    OtherChainException lateClaim,
    OtherChainException noSecret,
  })
>
refundBoth(
  Side initiator,
  Side participant,
  Agreed a,
  Locked l,
  Wait wait,
  Say say,
) async {
  Future<SoqTransaction> soqRefund() => refundContract(
    initiator.node,
    initiator.party,
    l.soqTerms.params,
    l.soqOutput.txid,
    l.soqOutput.vout,
    SwapSpend(payToAddress: initiator.party.address),
    initiator.record,
    fees: initiator.fees,
  );

  final otherEarly = await _legRefusal(participant.leg.refund(l.fundedLock));
  say('${participant.name} is refused a refund on the other chain: early');
  final soqEarly = await _swapRefusal(soqRefund());
  say('${initiator.name} is refused a refund on Soqucoin: $soqEarly');

  // Past the last block a claim may be sent at, the initiator's claim is
  // refused: the depth and the inclusion no longer fit below the lock
  // height.
  final otherLock = l.otherContract.lockHeight;
  final last = otherLock - l.auditedLock.depth - a.inclusion;
  await wait(last + 1 - await initiator.leg.tip());
  final lateClaim = await _legRefusal(
    initiator.leg.claim(l.auditedLock, l.secret, a.inclusion),
  );
  say(
    '${initiator.name} is refused a claim on the other chain, '
    '${otherLock - await initiator.leg.tip()} blocks below its lock height',
  );

  await wait(otherLock - await participant.leg.tip());
  final otherRefund = await participant.leg.refund(l.fundedLock);
  say('${participant.name} refunds on the other chain: $otherRefund');
  await wait(1);
  final noSecret = await _legRefusal(participant.leg.readSecret(l.fundedLock));
  say('${participant.name} reads no secret from its leg: a refund shows none');

  final soqTip = (await initiator.node.getBlockchainInfo()).blocks;
  await wait(l.soqTerms.params.lockHeight - soqTip);
  final refund = await soqRefund();
  say('${initiator.name} refunds on Soqucoin: ${refund.txid()}');
  await wait(1);
  return (
    otherRefund: otherRefund,
    soqRefund: refund,
    otherEarly: otherEarly,
    soqEarly: soqEarly,
    lateClaim: lateClaim,
    noSecret: noSecret,
  );
}

Future<OtherChainException> _legRefusal(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! OtherChainException) fail('not an OtherChainException: $e');
  return e;
}

Future<SwapException> _swapRefusal(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! SwapException) fail('not a SwapException: $e');
  return e;
}

// ---------------------------------------------------------------------
// The wiring: what is behind the two interfaces in this run, and what the
// run left on the node.
// ---------------------------------------------------------------------

const SoqNetwork network = SoqNetwork.regtest;

/// 50 SOQ on Soqucoin against 40 SOQ on the stand-in, both below the first
/// value line, so each side waits 30 confirmations.
const Agreed agreed = Agreed(
  soqAmount: 50 * shorsPerSoq,
  otherAmount: 40 * shorsPerSoq,
  // The pair rule on two Soqucoin locks: the participant's lock, 75 blocks
  // ahead, can hold the secret back (75 + 10) * 90 + 3,600 = 11,250
  // seconds, and the initiator's, 370 blocks ahead when it is funded and
  // 340 when it is audited, leaves (340 - 30 - 10) * 40 = 12,000.
  soqLockBlocks: 370,
  otherLockBlocks: 75,
  line30: 100 * shorsPerSoq,
  line120: 10000 * shorsPerSoq,
  inclusion: 10,
);

/// The payment outputs of one key, kept as a wallet keeps them: a coinbase
/// to start with, then, from each transaction the key's party hands its
/// record, the outputs that pay the key. It gives a funding the ones the
/// node holds unspent and confirmed.
final class Purse {
  Purse(this.rpc, this.key);

  final RpcNode rpc;
  final Party key;
  final List<(String, int)> _outpoints = [];

  /// What the record received, by transaction id.
  final Map<String, String> recorded = {};

  void add(String txid, int vout) => _outpoints.add((txid, vout));

  void record(String txid, String rawHex) {
    recorded[txid] = rawHex;
    final t = deserializeTransactionHex(rawHex);
    for (var i = 0; i < t.outputs.length; i++) {
      if (bytesEqual(t.outputs[i].scriptPubKey, key.paymentScript)) {
        add(txid, i);
      }
    }
  }

  Future<List<Utxo>> inputs() async {
    final script = bytesToHex(key.paymentScript);
    final inputs = <Utxo>[];
    for (final (txid, vout) in _outpoints) {
      final out = await rpc.getTxOut(txid, vout, true);
      if (out == null ||
          out.confirmations < 1 ||
          out.scriptPubKeyHex != script ||
          (out.coinbase && out.confirmations < network.coinbaseMaturity)) {
        continue;
      }
      inputs.add(
        Utxo(txid: txid, vout: vout, value: out.value, address: key.address),
      );
    }
    return inputs;
  }
}

void main() {
  final binary = soqucoindPath();

  test(
    'a swap and a refunded swap on a regtest node, with both stand-ins',
    () async {
      final clock = Stopwatch()..start();
      void say(String line) => print(
        '[${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s] $line',
      );

      final regtest = await RegtestNode.start(binary!);
      addTearDown(regtest.stop);
      final rpc = regtest.rpc;
      final about = await rpc.request('getnetworkinfo');
      say(
        'node ${(about as Map<String, Object?>)['subversion']} on regtest, '
        'JSON-RPC on the loopback address, port ${rpc.port}',
      );

      final host = await HostMlDsa44.load();
      final random = Random.secure();
      Uint8List randomBytes(int n) =>
          Uint8List.fromList([for (var i = 0; i < n; i++) random.nextInt(256)]);
      SwapParty partyOf(Party key) => SwapParty(
        network: network,
        signer: HostSigner(host, [key]),
        address: key.address,
        verifier: HostVerifier(host),
      );

      // Four keys: each party's on Soqucoin and on the "other chain".
      final aliceSoq = freshKey(host, random);
      final aliceOther = freshKey(host, random);
      final bobSoq = freshKey(host, random);
      final bobOther = freshKey(host, random);
      final miner = freshKey(host, random);

      // A coinbase for each key that funds, spendable once the network's
      // maturity is mined on it.
      Future<String> coinbaseTo(Party key) async {
        final hash = (await regtest.mine(1, key.address)).single;
        final block = await rpc.request('getblock', [hash]);
        return ((block as Map<String, Object?>)['tx'] as List<Object?>).first
            as String;
      }

      final alicePurse = Purse(rpc, aliceSoq)
        ..add(await coinbaseTo(aliceSoq), 0);
      final bobPurse = Purse(rpc, bobOther)..add(await coinbaseTo(bobOther), 0);
      // The keys that only receive keep a record too.
      final aliceLegRecord = Purse(rpc, aliceOther);
      final bobSoqRecord = Purse(rpc, bobSoq);
      await regtest.mine(network.coinbaseMaturity + 1, miner.address);
      say('tip ${await regtest.height()}: a mature coinbase for each funder');

      // Both stand-ins. The fee source of every step is the stub, and each
      // party's leg is a second Soqucoin contract on the same node.
      const FeeSource fees = FixedFeeSource();
      expect((await rpc.feeRateShorsPerVB(estimateTarget)).fallback, isTrue);
      OtherChainLeg standIn(Party key, Purse purse) => SoqStandInLeg(
        node: rpc,
        fees: fees,
        party: partyOf(key),
        inputs: (_) => purse.inputs(),
        line30: agreed.line30,
        line120: agreed.line120,
        record: purse.record,
      );
      final alice = Side(
        name: 'Alice',
        node: rpc,
        fees: fees,
        party: partyOf(aliceSoq),
        inputs: alicePurse.inputs,
        record: alicePurse.record,
        leg: standIn(aliceOther, aliceLegRecord),
      );
      final bob = Side(
        name: 'Bob',
        node: rpc,
        fees: fees,
        party: partyOf(bobSoq),
        inputs: () async => const [],
        record: bobSoqRecord.record,
        leg: standIn(bobOther, bobPurse),
      );
      Future<void> wait(int blocks) async {
        if (blocks > 0) await regtest.mine(blocks, miner.address);
      }

      /// The value and the script the node holds at an outpoint, mined.
      Future<TxOut> mined(String txid, int vout) async {
        final out = await rpc.getTxOut(txid, vout, false);
        if (out == null) fail('$txid:$vout is not an unspent mined output');
        return out;
      }

      Future<void> spent(String txid, int vout) async =>
          expect(await rpc.getTxOut(txid, vout, true), isNull);

      // ---- One honest swap.
      say('--- the swap');
      final secret = randomBytes(32);
      final l = await lockBoth(alice, bob, agreed, secret, wait, say);
      final c = await claimBoth(alice, bob, agreed, l, wait, say);
      expect(c.shown, secret);

      // What the node holds afterwards. Both contracts are spent, each
      // claim pays the claimant's own key, and each pays the fee the
      // guide names for a claim at 1,000 shors a virtual byte below a
      // lock height of 32,768.
      await spent(l.soqOutput.txid, l.soqOutput.vout);
      await spent(l.fundedLock.outPoint.txid, l.fundedLock.outPoint.index);
      final soqClaimed = await mined(c.soqClaim.txid(), 0);
      expect(soqClaimed.scriptPubKeyHex, bytesToHex(bobSoq.paymentScript));
      expect(agreed.soqAmount - soqClaimed.value, 1675000);
      expect(
        agreed.soqAmount - soqClaimed.value,
        recommendedFeeRate * pricedVSize(c.soqClaim),
      );
      final otherClaimed = await mined(c.otherClaim, 0);
      expect(
        otherClaimed.scriptPubKeyHex,
        bytesToHex(aliceOther.paymentScript),
      );
      expect(agreed.otherAmount - otherClaimed.value, 1675000);
      // Each transaction went to its signer's record before it was sent.
      expect(alicePurse.recorded.keys, [l.soqOutput.txid]);
      expect(bobPurse.recorded.keys, [l.fundedLock.outPoint.txid]);
      expect(aliceLegRecord.recorded.keys, [c.otherClaim]);
      expect(bobSoqRecord.recorded, {
        c.soqClaim.txid(): c.soqClaim.serializeHex(),
      });
      // The pair the participant funded under.
      expect(l.soqTerms.params.lockHeight - l.fundedLock.tip, 340);
      expect(l.otherContract.lockHeight - l.fundedLock.tip, 75);
      expect(l.fundedLock.chain, LockChain.soqucoin);
      expect(l.auditedLock.depth, 30);
      say(
        'both contracts spent: Bob holds ${soqClaimed.value} shors on '
        'Soqucoin and Alice ${otherClaimed.value} base units on the other '
        'chain, each claim paid 1,675,000',
      );

      // ---- One swap that ends in two refunds, from the change of the
      // first.
      say('--- the refunded swap');
      final secret2 = randomBytes(32);
      final l2 = await lockBoth(alice, bob, agreed, secret2, wait, say);
      final r = await refundBoth(alice, bob, agreed, l2, wait, say);

      expect(r.otherEarly.txid, '');
      expect(r.soqEarly.isKind(SwapErrorKind.beforeLockHeight), isTrue);
      expect(r.soqEarly.transaction, isNull);
      expect(r.lateClaim.txid, '', reason: 'a refused claim signed nothing');
      await spent(l2.soqOutput.txid, l2.soqOutput.vout);
      await spent(l2.fundedLock.outPoint.txid, l2.fundedLock.outPoint.index);
      final soqRefunded = await mined(r.soqRefund.txid(), 0);
      expect(soqRefunded.scriptPubKeyHex, bytesToHex(aliceSoq.paymentScript));
      expect(agreed.soqAmount - soqRefunded.value, 1667000);
      expect(
        agreed.soqAmount - soqRefunded.value,
        recommendedFeeRate * pricedVSize(r.soqRefund),
      );
      expect(r.soqRefund.lockTime, l2.soqTerms.params.lockHeight);
      final otherRefunded = await mined(r.otherRefund, 0);
      expect(otherRefunded.scriptPubKeyHex, bytesToHex(bobOther.paymentScript));
      expect(agreed.otherAmount - otherRefunded.value, 1667000);
      // The secret of the second swap was shown on neither chain: the
      // claimants' records hold the first swap's claims and nothing more,
      // and the spend of each contract shows no secret.
      expect(aliceLegRecord.recorded.keys, [c.otherClaim]);
      expect(bobSoqRecord.recorded.keys, [c.soqClaim.txid()]);
      final none = await _swapRefusal(
        findSecret(
          rpc,
          l2.soqTerms.params,
          l2.soqOutput.txid,
          l2.soqOutput.vout,
          l2.soqTerms.params.lockHeight,
        ),
      );
      expect(none.isKind(SwapErrorKind.noSecret), isTrue, reason: '$none');
      expect(none.spender, r.soqRefund.txid());
      for (final raw in [
        ...alicePurse.recorded.values,
        ...bobPurse.recorded.values,
      ]) {
        expect(raw, isNot(contains(bytesToHex(secret2))));
      }
      say(
        'both contracts refunded: Alice holds ${soqRefunded.value} shors '
        'on Soqucoin and Bob ${otherRefunded.value} base units on the other '
        'chain, each refund paid 1,667,000',
      );
      say('tip ${await regtest.height()}, done in ${clock.elapsed}');
    },
    skip: binary == null
        ? '$soqucoindVariable is not set: name a soqucoind 2.7.0 binary '
              'to run the flow against a regtest node'
        : false,
  );
}
