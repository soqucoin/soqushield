// One honest swap on the Soqucoin side and one refund, run by the node calls
// against a real node: a regtest soqucoind this test starts and stops
// (test/support/regtest.dart), reached through the SDK's JSON-RPC client
// (test/support/rpc_node.dart). It takes the steps the SDK's soq-htlc tool
// takes for the same run (cmd/soq-htlc/main.go: fund, audit, claim, secret,
// refund) and expects what it prints: the audit refused at no confirmation
// and passed at the depth, the claim sent and its secret read back from a
// block, the refund refused below the lock height and mined at it.
//
// It runs only when SOQUCOIND names a soqucoind 2.7.0 binary, and is
// skipped otherwise, so the suite needs no node. The keys are fresh for
// each run, from the host library; each party's signer holds its own key
// alone, so a step signed with the wrong party's key fails.
//
// Fee rates: a regtest node has no fee estimate (estimatesmartfee prints a
// rate of -1), so each step names its rate, recommendedFeeRate. The test
// checks first that the estimate the client reads is the fallback and that
// a step at rate 0 takes that same rate, so the run pays what soq-htlc pays
// with no -fee-rate.
@Timeout(Duration(minutes: 5))
library;

import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart' show stepFeeRate;
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/regtest.dart';
import 'support/world.dart';

const SoqNetwork network = SoqNetwork.regtest;

/// 50 SOQ, below the first value line: the swap waits 30 confirmations.
const int amount = 50 * shorsPerSoq;
const int line30 = 100 * shorsPerSoq;
const int line120 = 10000 * shorsPerSoq;
const int depth = 30;

/// The rate every step names, in shors a virtual byte.
const int rate = recommendedFeeRate;

/// A key of the run: a fresh seed, passed over when its key starts with the
/// node's invalid-key marker.
Party freshKey(HostMlDsa44 host, Random random) {
  while (true) {
    final seed = Uint8List.fromList([
      for (var i = 0; i < 32; i++) random.nextInt(256),
    ]);
    final (pk, sk) = host.keypairFromSeed(seed);
    if (pk[0] == 0xff) continue;
    return Party(encodeBech32m(network.hrp, 1, sha256Of(pk)), pk, sk);
  }
}

/// ownInputs (cmd/soq-htlc/main.go:619-652): each outpoint read from the
/// node, its mempool counted, as an input of [address]. It must be
/// unspent, confirmed, pay the address's script and, for a coinbase
/// output, have the network's maturity.
Future<List<Utxo>> ownInputs(
  SoqNode node,
  String address,
  List<(String, int)> outpoints,
) async {
  final script = bytesToHex(scriptFor(address));
  final inputs = <Utxo>[];
  for (final (txid, vout) in outpoints) {
    final out = await node.getTxOut(txid, vout, true);
    if (out == null || out.confirmations < 1 || out.scriptPubKeyHex != script) {
      fail('$txid:$vout is not a confirmed unspent output of $address');
    }
    if (out.coinbase && out.confirmations < network.coinbaseMaturity) {
      fail(
        '$txid:$vout is a coinbase output with ${out.confirmations} '
        'confirmations, spendable at ${network.coinbaseMaturity}',
      );
    }
    inputs.add(
      Utxo(txid: txid, vout: vout, value: out.value, address: address),
    );
  }
  return inputs;
}

/// What [call] throws, which must be a [SwapException].
Future<SwapException> refused(Future<Object?> call) async {
  final e = await failureOf(call);
  if (e is! SwapException) fail('not a SwapException: $e');
  return e;
}

void main() {
  final binary = soqucoindPath();

  test(
    'an honest swap and a refund on a regtest node',
    () async {
      final clock = Stopwatch()..start();
      void say(String line) => print(
        '[${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s] $line',
      );

      final regtest = await RegtestNode.start(binary!);
      addTearDown(regtest.stop);
      final node = regtest.rpc;
      final about = await node.request('getnetworkinfo');
      say(
        'node ${(about as Map<String, Object?>)['subversion']} on regtest, '
        'JSON-RPC on the loopback address, port ${node.port}',
      );

      final host = await HostMlDsa44.load();
      final random = Random.secure();
      Uint8List randomBytes(int n) =>
          Uint8List.fromList([for (var i = 0; i < n; i++) random.nextInt(256)]);
      final payer = freshKey(host, random);
      final payee = freshKey(host, random);
      SwapParty partyOf(Party who) => SwapParty(
        network: network,
        signer: HostSigner(host, [who]),
        address: who.address,
        verifier: HostVerifier(host),
      );
      say('payer ${payer.address}');
      say('payee ${payee.address}');

      // What each step handed its record, by step.
      final records = <String, ({String txid, String raw})>{};
      TransactionRecord recordAs(String step) =>
          (txid, raw) => records[step] = (txid: txid, raw: raw);
      void recorded(String step, SoqTransaction t) {
        expect(records[step]?.txid, t.txid(), reason: step);
        expect(records[step]?.raw, t.serializeHex(), reason: step);
      }

      // A coinbase of the payer's, spendable once 60 blocks are mined on it:
      // the payer mines one block and the payee mines 61.
      final first = (await regtest.mine(1, payer.address)).single;
      final block = await node.request('getblock', [first]);
      final coinbase =
          ((block as Map<String, Object?>)['tx'] as List<Object?>).first
              as String;
      await regtest.mine(network.coinbaseMaturity + 1, payee.address);
      final tip = await regtest.height();
      expect(tip, 62);
      say('coinbase $coinbase:0, tip $tip');

      final estimate = await node.feeRateShorsPerVB(estimateTarget);
      expect(estimate.fallback, isTrue, reason: '$estimate');
      expect(estimate.nodeRate, 0);
      expect(await stepFeeRate(node, 0, bulk: false), rate);
      say('no fee estimate on regtest ($estimate): each step pays $rate');

      final secret = randomBytes(32);
      final lock = tip + 100;
      final p = V6Params(
        hash: sha256Of(secret),
        payeeKeyHash: v6KeyHash(payee.publicKey),
        payerKeyHash: v6KeyHash(payer.publicKey),
        lockHeight: lock,
      );
      final terms = SwapTerms(
        params: p,
        amount: amount,
        line30: line30,
        line120: line120,
      );
      say('contract with lock height $lock: ${p.address(network.hrp)}');

      // fundContract: 50 SOQ from the coinbase into the contract, first.
      final inputs = await ownInputs(node, payer.address, [(coinbase, 0)]);
      final fund = await fundContract(
        node,
        partyOf(payer),
        terms,
        Funding(
          inputs: inputs,
          changeAddress: payer.address,
          feeRate: rate,
          first: true,
        ),
        recordAs('fund'),
        fees: node,
      );
      final fundTxid = fund.transaction.txid();
      recorded('fund', fund.transaction);
      expect(fund.output, Utxo(txid: fundTxid, vout: 0, value: amount));
      say('funded $fundTxid:0 with ${fund.output.value} shors');

      final entry = await node.getMempoolEntry(fundTxid);
      expect(entry, isNotNull);
      final paid =
          inputs.single.value -
          fund.transaction.outputs.fold<int>(0, (s, o) => s + o.value);
      expect(entry!.fee, paid);
      expect(entry.size, fund.transaction.vsize());
      say('the mempool holds it: $entry');

      // auditFunding at 0 confirmations: 50 SOQ sits under the 30 line.
      final shallow = await refused(
        auditFunding(node, partyOf(payee), terms, fundTxid, 0, depth + 6),
      );
      expect(shallow.isKind(SwapErrorKind.shallow), isTrue, reason: '$shallow');
      expect(shallow.message, '0 confirmations, want $depth');
      say('audit at 0 confirmations refused: $shallow');

      await regtest.mine(depth, payee.address);
      final audited = await auditFunding(
        node,
        partyOf(payee),
        terms,
        fundTxid,
        0,
        depth + 6,
      );
      expect(audited.output.value, amount);
      expect(audited.confirmations, depth);
      expect(audited.tip, tip + depth);
      expect(audited.output.height, tip + 1);
      expect(lock - audited.tip, 70);
      say(
        '$fundTxid:0 holds ${audited.output.value} shors with '
        '${audited.confirmations} confirmations at tip ${audited.tip}, '
        '${lock - audited.tip} blocks below the lock height',
      );

      // claimContract by the payee with the secret, inclusion 6.
      final claim = await claimContract(
        node,
        partyOf(payee),
        terms,
        fundTxid,
        0,
        secret,
        SwapSpend(payToAddress: payee.address, feeRate: rate),
        6,
        recordAs('claim'),
        fees: node,
      );
      recorded('claim', claim);
      say('claim ${claim.txid()} sent');
      await regtest.mine(1, payee.address);
      expect(await node.getTxOut(fundTxid, 0, true), isNull);
      final claimed = await node.getTxOut(claim.txid(), 0, false);
      expect(claimed?.value, claim.outputs.single.value);
      expect(claimed?.scriptPubKeyHex, bytesToHex(scriptFor(payee.address)));

      // findSecret by the payer, from the block after the funding's tip.
      final found = await findSecret(node, p, fundTxid, 0, tip + 1);
      expect(found.secret, secret);
      expect(found.spender, claim.txid());
      say('secret ${bytesToHex(found.secret)} read back from a block');
      say('spent by ${found.spender}, the claim');

      // refundContract: a second contract on the change output (index 1),
      // left unclaimed, refused below its lock height and sent at it.
      final tip2 = await regtest.height();
      final lock2 = tip2 + 5;
      final p2 = V6Params(
        hash: sha256Of(randomBytes(32)),
        payeeKeyHash: v6KeyHash(payee.publicKey),
        payerKeyHash: v6KeyHash(payer.publicKey),
        lockHeight: lock2,
      );
      final terms2 = terms.copyWith(params: p2);
      final inputs2 = await ownInputs(node, payer.address, [(fundTxid, 1)]);
      final fund2 = await fundContract(
        node,
        partyOf(payer),
        terms2,
        Funding(
          inputs: inputs2,
          changeAddress: payer.address,
          feeRate: rate,
          first: true,
        ),
        recordAs('fund2'),
        fees: node,
      );
      final fund2Txid = fund2.transaction.txid();
      recorded('fund2', fund2.transaction);
      say('second contract, lock height $lock2: funded $fund2Txid:0');
      final change = await node.mempoolSpender(fundTxid, 1, 1);
      expect(change?.txid, fund2Txid);
      expect(change?.hex, fund2.transaction.serializeHex());

      final early = await refused(
        refundContract(
          node,
          partyOf(payer),
          p2,
          fund2Txid,
          0,
          SwapSpend(payToAddress: payer.address, feeRate: rate),
          recordAs('refund-early'),
          fees: node,
        ),
      );
      expect(
        early.isKind(SwapErrorKind.beforeLockHeight),
        isTrue,
        reason: '$early',
      );
      expect(early.message, 'tip $tip2, lock height $lock2');
      expect(records, isNot(contains('refund-early')));
      say('refund before the lock height refused: $early');

      await regtest.mine(lock2 - tip2, payee.address);
      expect(await regtest.height(), lock2);
      expect(await node.getMempoolEntry(fund2Txid), isNull);
      final refund = await refundContract(
        node,
        partyOf(payer),
        p2,
        fund2Txid,
        0,
        SwapSpend(payToAddress: payer.address, feeRate: rate),
        recordAs('refund'),
        fees: node,
      );
      recorded('refund', refund);
      expect(refund.lockTime, lock2);
      say('refund ${refund.txid()} sent at tip $lock2');
      final waiting = await node.mempoolSpender(fund2Txid, 0, leastSpendVSize);
      expect(waiting?.txid, refund.txid());
      expect(waiting?.entry.size, refund.vsize());

      final mined = (await regtest.mine(1, payee.address)).single;
      expect(await node.getTxOut(fund2Txid, 0, true), isNull);
      final last = await node.request('getblock', [mined]);
      expect((last as Map<String, Object?>)['tx'], contains(refund.txid()));
      final noSecret = await refused(
        findSecret(node, p2, fund2Txid, 0, tip2 + 1),
      );
      expect(noSecret.isKind(SwapErrorKind.noSecret), isTrue);
      expect(noSecret.spender, refund.txid());
      say(
        'contract 2 output spent: refund ${refund.txid()} mined at '
        '${lock2 + 1}, no secret in its witness',
      );
      say('done in ${clock.elapsed}');
    },
    skip: binary == null
        ? '$soqucoindVariable is not set: name a soqucoind 2.7.0 binary '
              'to run the swap against a regtest node'
        : false,
  );
}
