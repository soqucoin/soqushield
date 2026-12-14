/// What the node calls ask of a node (htlc.Node, htlc/node.go:24-37), and
/// the replies they read (rpc/client.go). The app passes in its own
/// adapter; the package opens no connection and names no host.
///
/// The node is the party's own: its answers on the state of the chain are
/// taken as given once it reports the party's network and that it is
/// synchronised.
library;

import 'errors.dart';

/// htlc.Node. Every method throws what the node gave: a [SwapException] of
/// an rpc kind ([SwapErrorKind.transient], [SwapErrorKind.permanent],
/// [SwapErrorKind.unknownOutcome], [SwapErrorKind.nodeSyncing],
/// [SwapErrorKind.wrongChain]) from an adapter, or anything else. The node
/// calls pass what it throws on unchanged, except a refusal of [broadcast]:
/// the transaction was signed by then, so the refusal comes back as a
/// [SwapException] with the transaction beside it
/// ([SwapException.transaction]) and the throw as its cause, of the kind of
/// that throw when it is a [SwapException], and of
/// [SwapErrorKind.unknownOutcome] when it is anything else, since the bytes
/// may have reached the node and the caller sends them again. Go returns the
/// broadcast's error as it is, and a plain error there is no
/// rpc.ErrUnknownOutcome.
///
/// Go's context is not carried: the adapter bounds each call in time.
abstract interface class SoqNode {
  /// getblockchaininfo.
  Future<BlockchainInfo> getBlockchainInfo();

  /// gettxout. Null where no unspent output is at the outpoint; with
  /// [includeMempool], also where a spend in the mempool spends it.
  Future<TxOut?> getTxOut(String txid, int vout, bool includeMempool);

  /// sendrawtransaction of [rawTxHex], whose id the caller computed as
  /// [txid]. Returns the id the node accepted.
  Future<String> broadcast(String rawTxHex, String txid);

  /// getblockhash: the hash of the block at [height] in the node's chain.
  Future<String> getBlockHash(int height);

  /// getblock: the raw JSON text of the block [hash] at [verbosity].
  Future<String> getBlock(String hash, int verbosity);

  /// The node's fee estimate for confirmation within [confTarget] blocks.
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget);

  /// getmempoolentry. Null where the mempool does not hold [txid].
  Future<MempoolEntry?> getMempoolEntry(String txid);

  /// The transaction of the node's mempool that spends output [vout] of
  /// [txid], read among the entries of [minSize] virtual bytes or more.
  /// Null where the mempool holds no such spend.
  Future<MempoolSpend?> mempoolSpender(String txid, int vout, int minSize);
}

/// rpc.BlockchainInfo (rpc/client.go:971): the fields the node calls read.
final class BlockchainInfo {
  /// [activationHeights] is copied and held unmodifiable. An empty map is a
  /// node that printed none, as Go's nil map: the node calls read both
  /// alike.
  BlockchainInfo({
    required this.chain,
    required this.blocks,
    required this.headers,
    required this.bestBlockHash,
    this.initialSync = false,
    Map<String, int> activationHeights = const {},
  }) : activationHeights = Map.unmodifiable(activationHeights);

  /// The node's name of its chain: main, stagenet or regtest.
  final String chain;

  /// The height of the node's tip.
  final int blocks;

  /// The height of the best header the node knows.
  final int headers;

  /// The hash of the node's tip.
  final String bestBlockHash;

  /// initialblockdownload.
  final bool initialSync;

  /// The first height each height-gated deployment is active at, by the
  /// node's name of it: 0 from genesis, 2147483647 for one with no height.
  /// A deployment whose height the adapter cannot read is left out.
  final Map<String, int> activationHeights;

  /// This reply with the given fields replaced.
  BlockchainInfo copyWith({
    String? chain,
    int? blocks,
    int? headers,
    String? bestBlockHash,
    bool? initialSync,
    Map<String, int>? activationHeights,
  }) => BlockchainInfo(
    chain: chain ?? this.chain,
    blocks: blocks ?? this.blocks,
    headers: headers ?? this.headers,
    bestBlockHash: bestBlockHash ?? this.bestBlockHash,
    initialSync: initialSync ?? this.initialSync,
    activationHeights: activationHeights ?? this.activationHeights,
  );

  @override
  String toString() =>
      'BlockchainInfo($chain, blocks $blocks, headers $headers, '
      'best $bestBlockHash, initialSync $initialSync, '
      'activationHeights $activationHeights)';
}

/// rpc.TxOut (rpc/client.go:584): an unspent output as gettxout prints it,
/// its value converted exactly to shors.
final class TxOut {
  const TxOut({
    required this.bestBlock,
    required this.confirmations,
    required this.value,
    required this.scriptPubKeyHex,
    this.coinbase = false,
  });

  /// The hash of the tip the reply was given at.
  final String bestBlock;

  /// The output's confirmations at that tip.
  final int confirmations;

  /// The output's value in shors.
  final int value;

  /// The output's script as the node prints it, in hexadecimal.
  final String scriptPubKeyHex;

  /// Whether the output is a coinbase output.
  final bool coinbase;

  /// This output with the given fields replaced.
  TxOut copyWith({
    String? bestBlock,
    int? confirmations,
    int? value,
    String? scriptPubKeyHex,
    bool? coinbase,
  }) => TxOut(
    bestBlock: bestBlock ?? this.bestBlock,
    confirmations: confirmations ?? this.confirmations,
    value: value ?? this.value,
    scriptPubKeyHex: scriptPubKeyHex ?? this.scriptPubKeyHex,
    coinbase: coinbase ?? this.coinbase,
  );

  @override
  String toString() =>
      'TxOut($value shors, $confirmations confirmations at $bestBlock, '
      'script $scriptPubKeyHex, coinbase $coinbase)';
}

/// rpc.FeeEstimate (rpc/client.go:724). The node calls read [nodeRate]
/// alone.
final class FeeEstimate {
  const FeeEstimate({
    this.rate = 0,
    this.nodeRate = 0,
    this.blocks = 0,
    this.fallback = false,
    this.clamped = false,
  });

  /// The rate the adapter builds with, in shors a virtual byte.
  final int rate;

  /// The node's estimate in shors a virtual byte, rounded up, before any
  /// clamp; 0 when the node had none.
  final int nodeRate;

  /// The target the node's estimate was found at; 0 when it had none.
  final int blocks;

  /// Whether the node had no estimate.
  final bool fallback;

  /// Whether [nodeRate] lay outside the adapter's range.
  final bool clamped;

  /// This estimate with the given fields replaced.
  FeeEstimate copyWith({
    int? rate,
    int? nodeRate,
    int? blocks,
    bool? fallback,
    bool? clamped,
  }) => FeeEstimate(
    rate: rate ?? this.rate,
    nodeRate: nodeRate ?? this.nodeRate,
    blocks: blocks ?? this.blocks,
    fallback: fallback ?? this.fallback,
    clamped: clamped ?? this.clamped,
  );

  @override
  String toString() =>
      'FeeEstimate(rate $rate, nodeRate $nodeRate, blocks $blocks, '
      'fallback $fallback, clamped $clamped)';
}

/// rpc.MempoolEntry (rpc/client.go:429): what the mempool holds of one
/// transaction, alone and with its descendants. Sizes are virtual bytes and
/// fees shors; [modifiedFee] and [descendantFees] carry a
/// prioritisetransaction delta, which may be below zero.
final class MempoolEntry {
  const MempoolEntry({
    required this.size,
    required this.fee,
    required this.modifiedFee,
    required this.descendantCount,
    required this.descendantSize,
    required this.descendantFees,
  });

  final int size;
  final int fee;
  final int modifiedFee;
  final int descendantCount;
  final int descendantSize;
  final int descendantFees;

  /// This entry with the given fields replaced.
  MempoolEntry copyWith({
    int? size,
    int? fee,
    int? modifiedFee,
    int? descendantCount,
    int? descendantSize,
    int? descendantFees,
  }) => MempoolEntry(
    size: size ?? this.size,
    fee: fee ?? this.fee,
    modifiedFee: modifiedFee ?? this.modifiedFee,
    descendantCount: descendantCount ?? this.descendantCount,
    descendantSize: descendantSize ?? this.descendantSize,
    descendantFees: descendantFees ?? this.descendantFees,
  );

  @override
  String toString() =>
      'MempoolEntry(size $size, fee $fee, modifiedFee $modifiedFee, '
      'descendants $descendantCount of $descendantSize vB paying '
      '$descendantFees)';
}

/// rpc.MempoolSpend (rpc/client.go:494): a transaction of the mempool that
/// spends an output, its bytes in hexadecimal and its entry.
final class MempoolSpend {
  const MempoolSpend({
    required this.txid,
    required this.hex,
    required this.entry,
  });

  final String txid;
  final String hex;
  final MempoolEntry entry;

  /// This spend with the given fields replaced.
  MempoolSpend copyWith({String? txid, String? hex, MempoolEntry? entry}) =>
      MempoolSpend(
        txid: txid ?? this.txid,
        hex: hex ?? this.hex,
        entry: entry ?? this.entry,
      );

  @override
  String toString() => 'MempoolSpend($txid, $entry)';
}
