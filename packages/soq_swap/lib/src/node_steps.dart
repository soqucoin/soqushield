/// The steps the node calls and the raise share: the private functions of
/// htlc/node.go and htlc/raise.go, each in Go's order of checks. Not
/// exported: the node calls reach them from src, and so do the tests.
library;

import 'dart:math' show max, min;
import 'dart:typed_data';

import 'bech32m.dart';
import 'bytes.dart';
import 'errors.dart';
import 'fee_source.dart';
import 'fees.dart';
import 'funding.dart';
import 'network.dart';
import 'node.dart';
import 'party.dart';
import 'signer.dart';
import 'transaction.dart';
import 'v6_template.dart';

/// math.MaxInt64. The VM's int is Go's int64 and wraps as it does.
const int maxInt64 = 0x7fffffffffffffff;

/// math.MinInt64.
const int minInt64 = -maxInt64 - 1;

/// 2^32 virtual bytes, far past any transaction or package a node holds. A
/// size the node reports at or past it is refused. Below it the sizes the
/// raise adds and the products of [replacementFloor] stay in the range of
/// an int.
const int vsizeLimit = 1 << 32;

/// The node's names of the three height-gated deployments the contract
/// needs: the witness version 6 script path, the key hash opcode and the
/// control flow opcodes (htlc/node.go:240).
const List<String> activationDeployments = [
  'p2wsh_dilithium',
  'dilithium_keyhash',
  'v6_controlflow',
];

/// The hash of the party's own key after the checks every node call starts
/// with (Party.keyHash, htlc/node.go:246-262): the party names its network
/// ([SwapErrorKind.network]); its address carries a prefix
/// ([SwapErrorKind.network] with the decoder's refusal inside) and it is
/// the network's ([SwapErrorKind.network]); the signer gives a key for it
/// (what it throws is the cause of a [SwapErrorKind.signer] refusal); and
/// the key passes [v6KeyHash], which refuses a key the node refuses in
/// every spend.
Uint8List partyKeyHash(SwapParty party) {
  if (party.network.chainId.isEmpty) {
    throw const SwapException(
      SwapErrorKind.network,
      'a party names its network and its signer',
    );
  }
  final String hrp;
  try {
    hrp = hrpOf(party.address);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.network, "the party's address", cause: e);
  }
  if (hrp != party.network.hrp) {
    throw SwapException(
      SwapErrorKind.network,
      'prefix "$hrp", want "${party.network.hrp}"',
    );
  }
  final Uint8List publicKey;
  try {
    publicKey = party.signer.publicKeyFor(party.address);
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.signer,
      'public key for ${party.address}',
      cause: e,
    );
  }
  return v6KeyHash(publicKey);
}

/// The depth of [terms] and the contract's output script (Terms.check,
/// htlc/node.go:268-289), after refusing parameters [V6Params.validate]
/// refuses; an amount that is not positive or above [maxMoney]
/// ([SwapErrorKind.txInvalidAmount]); an amount below [minAmount], which no
/// claim at [minAmountFeeRate] could spend ([SwapErrorKind.txBelowDust]);
/// value lines [minDepth] does not take ([SwapErrorKind.depth]); and a
/// depth below the floor ([SwapErrorKind.depth]). A depth of zero is the
/// floor.
({int depth, Uint8List script}) checkTerms(SwapTerms terms) {
  final script = terms.params.outputScript();
  if (terms.amount <= 0 || terms.amount > maxMoney) {
    throw SwapException(
      SwapErrorKind.txInvalidAmount,
      'amount ${terms.amount}',
    );
  }
  if (terms.amount < minAmount) {
    throw SwapException(
      SwapErrorKind.txBelowDust,
      'amount ${terms.amount}, and a claim at minAmountFeeRate spends no '
      'output below minAmount, $minAmount',
    );
  }
  if (valueLinesInvalid(terms.line30, terms.line120)) {
    throw SwapException(
      SwapErrorKind.depth,
      'value lines ${terms.line30} and ${terms.line120}, want neither '
      'negative and the first at or below a set second',
    );
  }
  final floor = minDepth(terms.amount, terms.line30, terms.line120);
  if (terms.depth == 0) return (depth: floor, script: script);
  if (terms.depth < floor) {
    throw SwapException(
      SwapErrorKind.depth,
      'depth ${terms.depth}, floor $floor for ${terms.amount} shors',
    );
  }
  return (depth: terms.depth, script: script);
}

/// The node's state (chain, htlc/node.go:294-307), refused for a node on
/// another chain than [network]'s ([SwapErrorKind.wrongChain]) and for one
/// in initial block download or behind its headers
/// ([SwapErrorKind.nodeSyncing]). What the node throws passes as it is.
///
/// Not in Go: a tip below zero, which no chain has, is refused after those
/// with [SwapErrorKind.nodeReply]. From zero up, the heights and depths
/// the calls subtract from the tip stay in the range of an int.
Future<BlockchainInfo> readChain(SoqNode node, SoqNetwork network) async {
  final info = await node.getBlockchainInfo();
  if (info.chain != network.chainId) {
    throw SwapException(
      SwapErrorKind.wrongChain,
      'node reports "${info.chain}", the party is on "${network.chainId}"',
    );
  }
  if (info.initialSync || info.headers > info.blocks) {
    throw SwapException(
      SwapErrorKind.nodeSyncing,
      'blocks ${info.blocks}, headers ${info.headers}, '
      'initialblockdownload ${info.initialSync}',
    );
  }
  if (info.blocks < 0) {
    throw SwapException(
      SwapErrorKind.nodeReply,
      'the node reports its tip at ${info.blocks}',
    );
  }
  return info;
}

/// Requires the tip to be at least [depth] blocks above the activation
/// height of each deployment the contract needs (active, htlc/node.go:
/// 314-326). A deployment the node does not report, or reports below zero,
/// is [SwapErrorKind.noActivationHeights]: nothing else says whether the
/// node runs the script. A tip below is [SwapErrorKind.notActive]; a
/// deployment with no height is reported as 2147483647 and fails like any
/// height the tip has not reached.
void checkActive(BlockchainInfo info, int depth) {
  for (final name in activationDeployments) {
    final height = info.activationHeights[name];
    if (height == null || height < 0) {
      throw SwapException(SwapErrorKind.noActivationHeights, name);
    }
    if (info.blocks - depth < height) {
      throw SwapException(
        SwapErrorKind.notActive,
        '$name is active from height $height, the tip is at '
        '${info.blocks} and the depth is $depth',
      );
    }
  }
}

/// Refuses a transaction id that is not 64 hexadecimal digits, in either
/// case (outpointID, htlc/node.go:331-336), and an output index outside
/// 0 to 2^32 - 1, which Go's uint32 holds by its type, with
/// [SwapErrorKind.outpoint]. A node reads more spellings than that as one
/// id.
void checkOutpoint(String txid, int vout) {
  if (vout < 0 || vout > 0xffffffff) {
    throw SwapException(SwapErrorKind.outpoint, 'output index $vout');
  }
  Uint8List id;
  try {
    id = hexToBytes(txid);
  } on FormatException {
    id = Uint8List(0);
  }
  if (id.length != 32) {
    throw SwapException(SwapErrorKind.outpoint, 'transaction id "$txid"');
  }
}

/// What the node holds at the outpoint (output, htlc/node.go:343-358), its
/// mempool counted when [mempool] is set and the blocks alone when it is
/// not. Refused before the node is asked: an id that is not 64 hexadecimal
/// digits or an index outside 32 bits ([SwapErrorKind.outpoint]). Refused
/// on the reply: no unspent output ([SwapErrorKind.notFunded]), and a
/// script whose hex is not, as the node prints it in lower case, [want],
/// the contract's 34 bytes ([SwapErrorKind.fundedOutput]). What the node
/// throws passes as it is.
Future<TxOut> readOutput(
  SoqNode node,
  List<int> want,
  String txid,
  int vout,
  bool mempool,
) async {
  checkOutpoint(txid, vout);
  final out = await node.getTxOut(txid, vout, mempool);
  if (out == null) {
    throw SwapException(SwapErrorKind.notFunded, '$txid:$vout');
  }
  if (out.scriptPubKeyHex != bytesToHex(want)) {
    throw SwapException(
      SwapErrorKind.fundedOutput,
      'the script at $txid:$vout is not the one derived from the parameters',
    );
  }
  return out;
}

/// Hands the signed transaction to [record], when one is set (keep,
/// htlc/node.go:361-369). What the record throws is the cause of a
/// [SwapErrorKind.record] refusal with [t] beside it. Nothing was sent.
Future<void> keepTransaction(
  SoqTransaction t,
  TransactionRecord? record,
) async {
  if (record == null) return;
  try {
    await record(t.txid(), t.serializeHex());
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.record,
      'the record refused the transaction',
      cause: e,
      transaction: t,
    );
  }
}

/// Hands the signed transaction to [record] and then to the node (send,
/// htlc/node.go:372-378). A refusal of the broadcast carries [t] beside it:
/// a [SwapException] keeps its kind, with the node's refusal as the cause,
/// and anything else is [SwapErrorKind.unknownOutcome], since the bytes may
/// have reached the node. The caller sends the same bytes again.
Future<void> sendTransaction(
  SoqNode node,
  SoqTransaction t,
  TransactionRecord? record,
) async {
  await keepTransaction(t, record);
  try {
    await node.broadcast(t.serializeHex(), t.txid());
  } on Object catch (e) {
    throwBeside(e, t, message: 'the broadcast failed');
  }
}

/// Throws [error] again with [t] beside it, as Go returns `t, err`: a
/// [SwapException] of [kind], or of the kind of [error] when it is one, or
/// of [SwapErrorKind.unknownOutcome]. [error] is the cause, so
/// [SwapException.isKind] still finds every kind it holds.
Never throwBeside(
  Object error,
  SoqTransaction t, {
  SwapErrorKind? kind,
  String message = 'refused after the transaction was signed',
}) {
  throw SwapException(
    kind ??
        (error is SwapException ? error.kind : SwapErrorKind.unknownOutcome),
    message,
    cause: error,
    transaction: t,
  );
}

/// The rate a step pays (feeRate, htlc/node.go:117-136): [given] when it is
/// not zero, a negative one included, which the builder refuses; else the
/// estimate of [fees] at [estimateTarget], never below [recommendedFeeRate]
/// and held to the ceiling in force, [bulkFeeRate] with [bulk] and
/// [FeeLimits.maxFeeRateShorsPerVB] of [limits] otherwise. What the source
/// throws passes as it is.
///
/// Go reads the estimate from the node. Here it comes from [fees], and this
/// function is the only path from a source's answer to a rate: it reads
/// [FeeEstimate.nodeRate] alone, so the rate an adapter would build with,
/// a fallback among them, takes no part, and no answer gives a rate below
/// [recommendedFeeRate]. [fees] is not asked when [given] is not zero.
Future<int> stepFeeRate(
  FeeSource fees,
  int given, {
  required bool bulk,
  FeeLimits limits = defaultFeeLimits,
}) async {
  if (given != 0) return given;
  final estimate = await fees.feeRateShorsPerVB(estimateTarget);
  final ceiling = bulk ? bulkFeeRate : limits.maxFeeRateShorsPerVB;
  return min(max(estimate.nodeRate, recommendedFeeRate), ceiling);
}

/// Refuses two addresses with different prefixes (sameNetwork,
/// htlc/funding.go:86-99) with [SwapErrorKind.network]; an address with no
/// prefix is the same refusal with the decoder's inside it.
void sameNetwork(String a, String b) {
  final String ha;
  try {
    ha = hrpOf(a);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.network, 'the address $a', cause: e);
  }
  final String hb;
  try {
    hb = hrpOf(b);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.network, 'the address $b', cause: e);
  }
  if (ha != hb) {
    throw SwapException(SwapErrorKind.network, 'prefix "$ha", want "$hb"');
  }
}

/// Refuses [address] unless the key [signer] gives for it hashes to
/// [program], the address's program (signsFor, htlc/raise.go:409-422): a
/// signer may give its key for any address. Every refusal is
/// [SwapErrorKind.destination], with what the signer or [v6KeyHash] threw
/// inside it.
void signsFor(Signer signer, String address, List<int> program) {
  final Uint8List key;
  try {
    key = signer.publicKeyFor(address);
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.destination,
      'the signer holds no key for $address',
      cause: e,
    );
  }
  final Uint8List hash;
  try {
    hash = v6KeyHash(key);
  } on SwapException catch (e) {
    throw SwapException(
      SwapErrorKind.destination,
      "the signer's key for $address",
      cause: e,
    );
  }
  if (!bytesEqual(hash, program)) {
    throw SwapException(
      SwapErrorKind.destination,
      "the signer's key for $address is not the key the address pays",
    );
  }
}

/// The address of the party's network whose script [script] is
/// (spendDestination, htlc/raise.go:391-405): OP_1 and 32 bytes, else
/// [SwapErrorKind.destination]. With [own] the party's signer must hold the
/// address's key ([signsFor]): the child of a claim spends that output.
String spendDestination(
  SwapParty party,
  List<int> script, {
  required bool own,
}) {
  if (script.length != 34 || script[0] != 0x51 || script[1] != 0x20) {
    throw const SwapException(
      SwapErrorKind.destination,
      'the spend pays a script that is not a payment address',
    );
  }
  final program = Uint8List.fromList(script.sublist(2));
  final String address;
  try {
    address = encodeBech32m(party.network.hrp, 1, program);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.destination, 'the spend', cause: e);
  }
  if (own) signsFor(party.signer, address, program);
  return address;
}

/// A transaction id held in internal byte order as the node prints it:
/// reversed, in lower-case hex (displayID, htlc/raise.go:426-432).
String displayId(List<int> internalId) =>
    bytesToHex(internalId.reversed.toList());

/// The least rate, in shors a virtual byte of [priced], at which a spend
/// priced at [priced] virtual bytes and sent at [own] replaces a waiting
/// one at a node (replacementFloor, htlc/raise.go:368-386): its fee covers
/// [conflicting], the fees of the waiting spend and of what the mempool
/// holds below it, and [incrementalRelayRate] for [priced]; and its fee for
/// [own] is a higher rate than [fee] for [size], the waiting spend's,
/// compared as the node compares rates, in shors a 1,000 virtual bytes
/// rounded down. A waiting rate above [bulkFeeRate], fees above
/// [maxMoney] or a size below one give [maxInt64], which every ceiling
/// refuses. Go's `%` keeps the sign of the dividend, and so does
/// [int.remainder]: a fee lowered below zero by a delta is read as Go
/// reads it.
///
/// Not in Go: a size at [vsizeLimit] or past it gives [maxInt64] too. A
/// waiting rate below -[bulkFeeRate], which only a delta sets, takes the
/// rate term through [BigInt]: its products pass the range of an int there.
/// The floor is the value the formula gives with no bound on its products,
/// there as for every other input that does not give [maxInt64].
int replacementFloor(int conflicting, int fee, int size, int priced, int own) {
  if (size < 1 ||
      priced < 1 ||
      own < 1 ||
      size >= vsizeLimit ||
      priced >= vsizeLimit ||
      own >= vsizeLimit ||
      conflicting > maxMoney ||
      fee ~/ size > bulkFeeRate) {
    return maxInt64;
  }
  final floor = (conflicting + priced - 1) ~/ priced + incrementalRelayRate;
  if (fee ~/ size < -bulkFeeRate) {
    // fee ~/ size * 1000 + fee.remainder(size) * 1000 ~/ size is
    // fee * 1000 ~/ size: both round toward zero. The rate term is at most
    // zero here, and the result at least the floor, which an int holds.
    final k = BigInt.from(1000);
    final p = BigInt.from(priced);
    final old = BigInt.from(fee) * k ~/ BigInt.from(size);
    final byRate =
        ((old + BigInt.one) * BigInt.from(own) + BigInt.from(999)) ~/ k;
    final term = (byRate + p - BigInt.one) ~/ p;
    return term > BigInt.from(floor) ? term.toInt() : floor;
  }
  final old = fee ~/ size * 1000 + fee.remainder(size) * 1000 ~/ size;
  final byRate = ((old + 1) * own + 999) ~/ 1000; // the least fee above old
  return max(floor, (byRate + priced - 1) ~/ priced);
}
