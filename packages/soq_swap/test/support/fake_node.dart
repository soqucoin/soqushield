// replies (htlc/node_test.go:27-166, 1021-1048): a node that answers from
// recorded values and keeps what it was asked and sent, and block, the
// node's verbose form of a block with one coinbase and the given spends.
import 'dart:convert' show jsonEncode;

import 'package:soq_swap/soq_swap.dart';

/// replies: every field a test sets is a reply, every list what the node
/// was asked or sent. Every method counts in [calls].
///
/// It is the fee source of the tests too, as Go's fake node answers the
/// estimate: a test passes it as the node and as `fees`.
final class FakeNode implements SoqNode, FeeSource {
  FakeNode({required this.info, this.out});

  /// A spend of the output that the mempool holds and no block: gettxout
  /// with the mempool answers null, without it [out].
  bool mempoolSpends = false;
  BlockchainInfo info;
  Object? infoErr;
  TxOut? out;

  /// When set, answers gettxout in place of [out] from the second ask on:
  /// one outpoint read at one value and then at another. Not in Go's fake.
  TxOut? outAgain;
  Object? outErr;
  Object? broadcastErr;

  /// The blocks by height, as getblock prints them at verbosity 2.
  Map<int, String> blocks = {};
  Object? blockErr;

  /// [prev] names, by height, a block whose previousblockhash is not the
  /// hash of the block below it; [moved] names a height whose hash differs
  /// from the second time it is asked for; [asked] counts the asks.
  Map<int, String> prev = {};
  Map<int, String> moved = {};
  Map<int, int> asked = {};

  /// Answers a height asked for a second time.
  Object? againErr;

  /// Answers feeRateShorsPerVB; [targets] keeps the targets asked.
  FeeEstimate estimate = const FeeEstimate();
  Object? estimateErr;

  /// Answers mempoolSpender; [spenderLeast] keeps the least size asked.
  MempoolSpend? spender;
  int spenderLeast = 0;

  /// Answers getMempoolEntry by transaction id; an id it does not hold is
  /// not in the mempool.
  Map<String, MempoolEntry> entries = {};
  Object? entryErr;

  int calls = 0;
  final List<bool> withMempool = [];
  final List<String> sent = [];
  final List<String> ids = [];
  final List<int> read = [];
  final List<int> targets = [];

  @override
  Future<MempoolSpend?> mempoolSpender(
    String txid,
    int vout,
    int minSize,
  ) async {
    calls++;
    spenderLeast = minSize;
    return spender;
  }

  @override
  Future<MempoolEntry?> getMempoolEntry(String txid) async {
    calls++;
    if (entryErr != null) throw entryErr!;
    return entries[txid];
  }

  @override
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget) async {
    calls++;
    targets.add(confTarget);
    if (estimateErr != null) throw estimateErr!;
    return estimate;
  }

  @override
  Future<BlockchainInfo> getBlockchainInfo() async {
    calls++;
    if (infoErr != null) throw infoErr!;
    return info;
  }

  @override
  Future<TxOut?> getTxOut(String txid, int vout, bool includeMempool) async {
    calls++;
    withMempool.add(includeMempool);
    if (outErr != null) throw outErr!;
    // withMempool holds one entry an ask.
    final reply = outAgain != null && withMempool.length > 1 ? outAgain : out;
    if (reply == null || (includeMempool && mempoolSpends)) return null;
    return reply;
  }

  @override
  Future<String> broadcast(String rawTxHex, String txid) async {
    calls++;
    if (broadcastErr != null) throw broadcastErr!;
    sent.add(rawTxHex);
    ids.add(txid);
    return txid;
  }

  @override
  Future<String> getBlockHash(int height) async {
    calls++;
    if (!blocks.containsKey(height)) {
      throw SwapException(SwapErrorKind.permanent, 'no block at $height');
    }
    final n = asked[height] = (asked[height] ?? 0) + 1;
    if (againErr != null && n > 1) throw againErr!;
    if (moved.containsKey(height) && n > 1) return moved[height]!;
    return 'hash-$height';
  }

  /// The hash names its height as `hash-<height>`, as Go's Sscanf reads it.
  static final RegExp _hash = RegExp(r'^hash-([+-]?[0-9]+)');

  @override
  Future<String> getBlock(String hash, int verbosity) async {
    calls++;
    final m = _hash.firstMatch(hash);
    final height = m == null ? null : int.tryParse(m[1]!);
    if (height == null || verbosity != 2) {
      throw SwapException(
        SwapErrorKind.permanent,
        'block "$hash" at verbosity $verbosity',
      );
    }
    read.add(height);
    var block = blocks[height] ?? '';
    if (block.startsWith('{"')) {
      final previous = prev.containsKey(height)
          ? prev[height]!
          : 'hash-${height - 1}';
      block =
          '{"previousblockhash":${jsonEncode(previous)},${block.substring(1)}';
    }
    if (blockErr != null) throw blockErr!;
    return block;
  }
}

/// One spend of a block: the spending transaction's id, the outpoint it
/// spends and its witness.
typedef BlockSpend = ({String txid, Utxo spent, List<List<int>> witness});

/// block (htlc/node_test.go:1021-1048): the node's verbose form of a block
/// with one coinbase and [spends], each spending a further outpoint first.
/// A spend with no witness items prints none, as Go's omitempty does.
String blockJson([List<BlockSpend> spends = const []]) {
  final txs = <Object>[
    {
      'txid': 'c0' * 32,
      'vin': [
        {'coinbase': '01', 'vout': 0},
      ],
    },
    for (final s in spends)
      {
        'txid': s.txid,
        'vin': [
          {'txid': 'ee' * 32, 'vout': s.spent.vout},
          {
            if (s.spent.txid.isNotEmpty) 'txid': s.spent.txid,
            'vout': s.spent.vout,
            if (s.witness.isNotEmpty)
              'txinwitness': [for (final item in s.witness) bytesToHex(item)],
          },
        ],
      },
  ];
  return jsonEncode({'tx': txs});
}
