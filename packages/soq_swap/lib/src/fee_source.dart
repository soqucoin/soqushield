/// Where the rate of a step comes from when its caller names none: a fee
/// source the app passes in beside the node, and the stub that stands in
/// for one.
library;

import 'fees.dart';

/// The source of the rate a funding, a claim, a refund or a raise pays when
/// its caller names none. Each of those calls takes one beside the node,
/// and `SoqNode` answers no fee estimate: which service prices a spend is
/// the app's choice, and no call knows what is behind this interface.
///
/// In Go the estimate is a method of htlc.Node (htlc/node.go:24-37), read
/// by feeRate (htlc/node.go:117-136). The port reads it here, in one
/// function, the rate of a step (node_steps.dart): it takes
/// [FeeEstimate.nodeRate] alone, never less than [recommendedFeeRate], and
/// holds it to the ceiling in force. No answer of a source lowers a step
/// below that floor, so a relay-floor fallback an adapter returns reaches
/// no claim, no refund and no raise.
///
/// The real source is the node's estimatesmartfee for the target, read as
/// the SDK's client reads it (Client.FeeRateShorsPerVB,
/// rpc/client.go:756-792): the figure in SOQ a kilobyte read exactly, with
/// no double, and rounded up to shors a virtual byte, and a node with no
/// estimate reported as [FeeEstimate.fallback] with no node rate. The
/// package opens no connection, so that reading is the adapter's.
///
/// Like the node's adapter, a source bounds each call in time. It is asked
/// only when the caller names no rate, and before the signer is asked. What
/// it throws passes through the call as it is; nothing was signed.
abstract interface class FeeSource {
  /// The source's estimate for confirmation within [confTarget] blocks.
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget);
}

/// The stub: a source that reads nothing. It reports no estimate, as a node
/// that has none does, with [recommendedFeeRate] as the rate to build with.
/// A step under it pays 1,000 shors a virtual byte, the floor of the rule,
/// held to the ceiling in force like any estimate.
///
/// It follows no lane: a claim priced under it can wait in a full one, and
/// a claim that waits is raised.
final class FixedFeeSource implements FeeSource {
  const FixedFeeSource();

  @override
  Future<FeeEstimate> feeRateShorsPerVB(int confTarget) async =>
      const FeeEstimate(rate: recommendedFeeRate, fallback: true);
}

/// rpc.FeeEstimate (rpc/client.go:724): what a [FeeSource] answers. The
/// rate of a step reads [nodeRate] alone.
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
