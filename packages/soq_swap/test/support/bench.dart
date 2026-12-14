// bench (htlc/node_test.go:168-234) and the helpers of the node-call tests
// (public_secret_test.go:50-160, raise_test.go:20-33, 650-670,
// node_test.go:820-830): the fixture of world.dart on a node whose tip is
// exactly the depth above the three activation heights, with the contract
// funded at the outpoint of the fixture and confirmed to the depth.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:soq_swap/src/node_steps.dart';
import 'package:test/test.dart';

import 'fake_node.dart';
import 'mldsa.dart';
import 'world.dart';

const int testTip = 1000;

/// The depth of testFundedValue below the tip.
const int testActivation = testTip - 30;
const int testDepth = 30;

/// The bench's value lines: testFundedValue waits 30 confirmations.
const int testLine30 = 100 * shorsPerSoq;
const int testLine120 = 10000 * shorsPerSoq;

final class Bench {
  Bench._(this.world, this.node, this.signer, this.terms);

  /// newBench: the world, its node and its terms.
  static Future<Bench> create() async {
    final w = await World.create();
    final node = FakeNode(
      info: BlockchainInfo(
        chain: SoqNetwork.mainnet.chainId,
        blocks: testTip,
        headers: testTip,
        bestBlockHash: 'tip',
        activationHeights: {
          for (final name in activationDeployments) name: testActivation,
        },
      ),
      out: TxOut(
        bestBlock: 'tip',
        confirmations: testDepth,
        value: testFundedValue,
        scriptPubKeyHex: bytesToHex(w.p.outputScript()),
      ),
    );
    return Bench._(
      w,
      node,
      CountingSigner(w.signer),
      SwapTerms(
        params: w.p,
        amount: testFundedValue,
        line30: testLine30,
        line120: testLine120,
      ),
    );
  }

  final World world;
  final FakeNode node;

  /// The signer of [party]: the world's, counting what it signs.
  final CountingSigner signer;
  SwapTerms terms;

  /// The funded output, '7a' * 32 : 1 of testFundedValue. A test may set
  /// another value.
  Utxo funded = Utxo(txid: '7a' * 32, vout: 1, value: testFundedValue);

  /// What the record received, one 'txid rawHex' line each.
  final List<String> record = [];

  /// The time a call that reads the clock is given: `now: () => b.clock`.
  DateTime clock = DateTime.utc(2027, 1, 13, 12);

  Party get payee => world.payee;
  Party get payer => world.payer;
  Party get stranger => world.stranger;
  Party get elsewhere => world.elsewhere;
  Uint8List get preimage => world.preimage;
  V6Params get p => world.p;
  HostMlDsa44 get host => world.host;
  Verifier get verifier => world.verifier;

  /// w.m: the signer that holds the four keys, counting nothing.
  HostSigner get m => world.signer;

  /// The party of [who]'s key, with the counting signer unless [signer] is
  /// given, on [network].
  SwapParty party(
    Party who, {
    Signer? signer,
    SoqNetwork network = SoqNetwork.mainnet,
  }) => SwapParty(
    network: network,
    signer: signer ?? this.signer,
    address: who.address,
    verifier: world.verifier,
  );

  /// The bench's record: keeps each transaction it is handed.
  void keep(String txid, String rawHex) => record.add('$txid $rawHex');

  /// Puts the node's tip and best header at [tip].
  void at(int tip) => node.info = node.info.copyWith(blocks: tip, headers: tip);

  /// Replaces every activation height the node reports with [edit] of it.
  void heights(int Function(int height) edit) => node.info = node.info.copyWith(
    activationHeights: {
      for (final MapEntry(:key, :value) in node.info.activationHeights.entries)
        key: edit(value),
    },
  );

  /// The inputs of b.funding(): one payment output of the payer worth
  /// twice testFundedValue.
  List<Utxo> fundingInputs() => [
    Utxo(
      txid: '3c' * 32,
      vout: 0,
      value: 2 * testFundedValue,
      address: payer.address,
    ),
  ];

  /// The payee's claim of [funded] to the payee, at testFeeRate, signed by
  /// [m].
  SoqTransaction claim() => buildClaim(
    params: p,
    funded: funded,
    preimage: preimage,
    payToAddress: payee.address,
    feeRateShorsPerVB: testFeeRate,
    signer: m,
    signerAddress: payee.address,
    verifier: verifier,
  );

  /// The payer's refund of [funded] to the payer, at testFeeRate, signed
  /// by [m].
  SoqTransaction refund() => buildRefund(
    params: p,
    funded: funded,
    payToAddress: payer.address,
    feeRateShorsPerVB: testFeeRate,
    signer: m,
    signerAddress: payer.address,
    verifier: verifier,
  );

  /// waiting (raise_test.go:20-28): puts [spend] in the node's mempool
  /// alone, at its size, paying [paid]. Not in the Go helper: the mempool
  /// then spends the contract's output, so gettxout with the mempool answers
  /// null, as a node's does while a spend of the output waits.
  void waiting(SoqTransaction spend, int paid) {
    node.mempoolSpends = true;
    final size = spend.vsize();
    node.entries[spend.txid()] = MempoolEntry(
      size: size,
      fee: paid,
      modifiedFee: paid,
      descendantCount: 1,
      descendantSize: size,
      descendantFees: paid,
    );
  }

  /// quiet: a refused call signed nothing, recorded nothing and sent
  /// nothing.
  void quiet(String name) {
    expect(
      signer.signs == 0 && record.isEmpty && node.sent.isEmpty,
      isTrue,
      reason:
          '$name: ${signer.signs} signatures, ${record.length} records, '
          '${node.sent.length} broadcasts after a refusal',
    );
  }
}

/// held (public_secret_test.go:70-76): what the node's mempool holds of a
/// waiting spend, its bytes and its entry at the size the node holds, the
/// honest one or the [largest] relayed.
MempoolSpend held(SoqTransaction spend, int paid, {required bool largest}) {
  final size = largest ? largestForm(spend).vsize() : spend.vsize();
  return MempoolSpend(
    txid: spend.txid(),
    hex: spend.serializeHex(),
    entry: MempoolEntry(
      size: size,
      fee: paid,
      modifiedFee: paid,
      descendantCount: 1,
      descendantSize: size,
      descendantFees: paid,
    ),
  );
}

/// reformed (public_secret_test.go:151-157): a copy of [spend] with
/// another sequence and lock time. Its signature no longer verifies.
SoqTransaction reformed(SoqTransaction spend, int sequence, int lockTime) {
  final s = spend.clone();
  s.inputs[0].sequence = sequence;
  s.lockTime = lockTime;
  return s;
}

/// nodeTakesReplacement (public_secret_test.go:51-59): the node's rule for
/// a spend of [own] virtual bytes that pays [fee] over a waiting one: at
/// least the fees it replaces and incrementalRelayRate for its own size,
/// and a higher rate than the waiting spend's, in shors a 1,000 virtual
/// bytes rounded down.
bool nodeTakesReplacement(int fee, int own, MempoolEntry waiting) =>
    fee >= waiting.descendantFees + incrementalRelayRate * own &&
    fee * 1000 ~/ own > waiting.modifiedFee * 1000 ~/ waiting.size;

/// floorRule (public_secret_test.go:61-66): replacementFloor's rule,
/// stricter than the node's: incrementalRelayRate on the size the spend is
/// priced at.
bool floorRule(int fee, int priced, int own, MempoolEntry waiting) =>
    fee >= waiting.descendantFees + incrementalRelayRate * priced &&
    nodeTakesReplacement(fee, own, waiting);

/// spends (raise_test.go:30-33): whether input [i] of [t] spends output
/// [vout] of the transaction [id].
bool spends(SoqTransaction t, int i, String id, int vout) =>
    displayId(t.inputs[i].txid) == id && t.inputs[i].vout == vout;

/// parseRecorded (raise_test.go:660-670): a record line of the bench,
/// 'txid rawHex', read back into a transaction.
SoqTransaction parseRecorded(String line) {
  final space = line.indexOf(' ');
  return deserializeTransactionHex(space < 0 ? '' : line.substring(space + 1));
}

/// The payment address on the 'sq' prefix of a program of 32 [fill]
/// bytes: no key of the world's signer, the address of a key the Go tests
/// generate afresh.
String unheldAddress(int fill) =>
    encodeBech32m('sq', 1, List<int>.filled(32, fill));

/// oneKey (raise_test.go:651-658): a signer that gives the key of
/// [address] for any address it is asked.
final class OneKeySigner implements Signer {
  OneKeySigner(this.inner, this.address);

  final Signer inner;
  final String address;

  @override
  Uint8List publicKeyFor(String address) => inner.publicKeyFor(this.address);

  @override
  Uint8List sign(String address, Uint8List digest) =>
      inner.sign(address, digest);
}

/// slow (node_test.go:820-830): a signer during whose signature
/// [meanwhile] happens.
final class SlowSigner implements Signer {
  SlowSigner(this.inner, this.meanwhile);

  final Signer inner;
  final void Function() meanwhile;

  @override
  Uint8List publicKeyFor(String address) => inner.publicKeyFor(address);

  @override
  Uint8List sign(String address, Uint8List digest) {
    meanwhile();
    return inner.sign(address, digest);
  }
}
