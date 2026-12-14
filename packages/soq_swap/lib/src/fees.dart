/// The amounts and the fee rules the builders hold to, each one constant:
/// the floors and ceilings of package tx (tx/builder.go:62-112, 142-177),
/// the money range and the recommended rate of package types
/// (types/types.go:120-145), and the fee values of package htlc
/// (htlc/node.go:104-111, 217-235). A value that moves with a node or an
/// SDK release moves here and nowhere else.
library;

import 'dart:math' show max;

import 'bytes.dart';

/// The shors in one SOQ (types.ShorsPerSOQ).
const int shorsPerSoq = 100000000;

/// The node's ceiling on any single amount, in shors: 20 billion SOQ
/// (types.MaxMoney).
const int maxMoney = 20000000000 * shorsPerSoq;

/// The node's per-byte floor on an output's value: a standard output is
/// worth at least this many shors a serialized byte (tx.UTXOCostPerByte).
const int utxoCostPerByte = 6500;

/// The per-byte floor of a standard version 1 output, 43 serialized bytes
/// (tx.DustThreshold). Not the smallest amount the builders pay: that is
/// [minPaymentValue].
const int dustThreshold = utxoCostPerByte * 43;

/// The node's default soft dust limit, 0.01 SOQ (tx.SoftDustLimit): a node
/// asks this much more fee for each output below it before it takes a
/// transaction from a peer. [minPaymentValue] is never lower.
const int softDustLimit = 1000000;

/// The virtual byte added to a measured size before the fee is computed, so
/// a rounding difference against the node's own size never puts a
/// transaction one shor under a floor (tx.FeeMarginVBytes).
const int feeMarginVBytes = 1;

/// The miner's default block-inclusion floor, in shors a virtual byte
/// (types.RecommendedFeeRate).
const int recommendedFeeRate = 1000;

/// The highest rate a claim, a refund or a raise may pay, in shors a
/// virtual byte: the bulk rate of a default block producer, 10 SOQ a
/// kilobyte (htlc.BulkFeeRate). Only the bulk branch of the fee ceiling
/// reads it, and only Raise (task 6) builds with that branch.
const int bulkFeeRate = 1000000;

/// The virtual size a claim is priced at from a lock height of 32,768 up to
/// the largest lock height: the largest form a node relays and
/// [feeMarginVBytes] (htlc.LargestClaimVSize). Below that lock height the
/// script holds the height in fewer bytes and the claim is one virtual byte
/// smaller.
const int largestClaimVSize = 1676;

/// The rate at which a claim of [minAmount] still leaves its output
/// [softDustLimit]: twice [recommendedFeeRate] (htlc.MinAmountFeeRate).
const int minAmountFeeRate = 2 * recommendedFeeRate;

/// The least amount of a contract, in shors: a claim of
/// [largestClaimVSize] at [minAmountFeeRate] and [softDustLimit], which the
/// claim's one output must hold (htlc.MinAmount). The guide names its value
/// today, 4,352,000 shors, and it is derived here and written nowhere.
const int minAmount = largestClaimVSize * minAmountFeeRate + softDustLimit;

/// The fee sanity limits of package tx (tx.MaxFeeShors,
/// tx.MaxFeeRateShorsPerVB). A fee above either is refused before anything
/// is signed. In Go they are variables an operator may tighten; here they
/// are passed to the builders, with the package's values as the default.
final class FeeLimits {
  const FeeLimits({
    this.maxFeeShors = 2 * shorsPerSoq,
    this.maxFeeRateShorsPerVB = 100000,
  });

  /// The largest fee, in shors: 2 SOQ.
  final int maxFeeShors;

  /// The largest rate, in shors a virtual byte: 100 times the recommended
  /// rate.
  final int maxFeeRateShorsPerVB;
}

/// The package's fee limits.
const FeeLimits defaultFeeLimits = FeeLimits();

/// The node's per-byte floor for an output carrying [scriptPubKey]:
/// [utxoCostPerByte] times its serialized size, the 8 value bytes, the
/// length as a compact size and the script (tx.MinOutputValue). An output
/// below it is non-standard.
int minOutputValue(List<int> scriptPubKey) =>
    utxoCostPerByte *
    (8 + compactSize(scriptPubKey.length).length + scriptPubKey.length);

/// The smallest value of an output that pays SOQ to [scriptPubKey] in a
/// transaction the builders make: the larger of [softDustLimit] and
/// [minOutputValue] (tx.MinPaymentValue). That is 1,000,000 shors for an
/// address, and the per-byte floor for a script of 145 bytes or more.
int minPaymentValue(List<int> scriptPubKey) =>
    max(softDustLimit, minOutputValue(scriptPubKey));
