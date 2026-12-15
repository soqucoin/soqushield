/// The caller of a node call, the terms of its contract, the destination
/// and rate of its spend, the output a node holds, and the record a signed
/// transaction goes to before it is sent (htlc/node.go:39-62, 86-102,
/// 138-151).
library;

import 'dart:async';

import 'fees.dart';
import 'network.dart';
import 'signer.dart';
import 'utxo.dart';
import 'v6_template.dart';
import 'verifier.dart';

/// htlc.Party: the network, the signer and the payment address of the
/// party's own key in that signer, with the verifier every signed
/// transaction is checked with before it leaves the package.
final class SwapParty {
  const SwapParty({
    required this.network,
    required this.signer,
    required this.address,
    required this.verifier,
  });

  final SoqNetwork network;
  final Signer signer;
  final String address;
  final Verifier verifier;

  /// This party with the given fields replaced.
  SwapParty copyWith({
    SoqNetwork? network,
    Signer? signer,
    String? address,
    Verifier? verifier,
  }) => SwapParty(
    network: network ?? this.network,
    signer: signer ?? this.signer,
    address: address ?? this.address,
    verifier: verifier ?? this.verifier,
  );

  @override
  String toString() => 'SwapParty(${network.name}, $address)';
}

/// htlc.Terms: what the two parties agreed about one contract on Soqucoin.
final class SwapTerms {
  const SwapTerms({
    required this.params,
    required this.amount,
    this.depth = 0,
    this.line30 = 0,
    this.line120 = 0,
  });

  final V6Params params;

  /// The value of the contract's output in shors.
  final int amount;

  /// The confirmations the party waits for. Zero selects
  /// minDepth(amount, line30, line120); a depth below it is refused with
  /// `depth`.
  final int depth;

  /// The party's value lines in shors: an amount at or below [line30]
  /// waits 30 confirmations, one at or below [line120] waits 120, and every
  /// other amount [maxReorgDepth]. Zero sets no line. A negative line, or a
  /// [line30] above a set [line120], is refused with `depth`.
  final int line30;
  final int line120;

  /// These terms with the given fields replaced.
  SwapTerms copyWith({
    V6Params? params,
    int? amount,
    int? depth,
    int? line30,
    int? line120,
  }) => SwapTerms(
    params: params ?? this.params,
    amount: amount ?? this.amount,
    depth: depth ?? this.depth,
    line30: line30 ?? this.line30,
    line120: line120 ?? this.line120,
  );

  @override
  String toString() =>
      'SwapTerms($params, amount $amount, depth $depth, '
      'lines $line30 and $line120)';
}

/// htlc.Spend: the destination and the fee rate of a claim or a refund.
final class SwapSpend {
  const SwapSpend({
    required this.payToAddress,
    this.feeRate = 0,
    this.bulk = false,
  });

  final String payToAddress;

  /// In shors a virtual byte. Zero takes the fee source's estimate for
  /// confirmation within [estimateTarget] blocks, never less than
  /// [recommendedFeeRate] and held to the ceiling in force.
  final int feeRate;

  /// Raises the ceiling of the spend from [FeeLimits] to [bulkFeeRate],
  /// which then holds the fee for the spend's size alone.
  final bool bulk;

  /// This spend with the given fields replaced.
  SwapSpend copyWith({String? payToAddress, int? feeRate, bool? bulk}) =>
      SwapSpend(
        payToAddress: payToAddress ?? this.payToAddress,
        feeRate: feeRate ?? this.feeRate,
        bulk: bulk ?? this.bulk,
      );

  @override
  String toString() =>
      'SwapSpend($payToAddress, $feeRate shors/vB, '
      'bulk $bulk)';
}

/// htlc.Funded: the contract's output as the node holds it.
final class Funded {
  const Funded({
    required this.output,
    required this.confirmations,
    required this.tip,
  });

  /// The outpoint with the value the node holds and the height of its
  /// block.
  final Utxo output;

  /// The node's count of confirmations, at the tip [tip].
  final int confirmations;
  final int tip;

  @override
  bool operator ==(Object other) =>
      other is Funded &&
      other.output == output &&
      other.confirmations == confirmations &&
      other.tip == tip;

  @override
  int get hashCode => Object.hash(output, confirmations, tip);

  @override
  String toString() =>
      'Funded($output, $confirmations confirmations at tip $tip)';
}

/// htlc.Record: receives a signed transaction before it is broadcast, its
/// id and its raw bytes in hexadecimal. What it throws stops the
/// broadcast. The bytes of a claim hold the secret. Dart's core library
/// has a type named Record, hence the name.
typedef TransactionRecord = FutureOr<void> Function(String txid, String rawHex);
