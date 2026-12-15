/// The raise of a waiting claim or refund (htlc/raise.go:87-366): a child
/// that pays for a waiting claim and for itself, or a refund that replaces
/// the waiting one.
library;

import 'dart:math' show max, min;
import 'dart:typed_data';

import 'bech32m.dart';
import 'bytes.dart';
import 'deserialize.dart';
import 'errors.dart';
import 'fee_source.dart';
import 'fees.dart';
import 'node.dart';
import 'node_calls.dart';
import 'node_steps.dart';
import 'party.dart';
import 'payment.dart';
import 'spend.dart';
import 'transaction.dart';
import 'utxo.dart';
import 'v6_template.dart';

/// How [raiseSpend] raises the fee of a waiting claim or refund
/// (htlc.Raising, htlc/raise.go:87-101).
final class Raising {
  const Raising({this.feeRate = 0, this.bulk = false, this.inputs = const []});

  /// The rate in shors a virtual byte that a claim and its child pay
  /// together, or that the new refund pays. Zero takes the fee source's
  /// estimate, as [SwapSpend.feeRate] does, and for a claim in its last
  /// [bulkBlocks] blocks [bulkFeeRate] with [bulk]. At zero the spend and
  /// any child pay at most the contract amount together.
  final int feeRate;

  /// Raises the ceiling to [bulkFeeRate], as [SwapSpend.bulk] does.
  final bool bulk;

  /// Payment outputs of keys the party's signer holds. A child takes them,
  /// in this order, only while the claim's output and the ones before
  /// leave less than [minPaymentValue] after the child's fee, or pass the
  /// ceiling.
  final List<Utxo> inputs;

  @override
  String toString() =>
      'Raising($feeRate shors/vB, bulk $bulk, ${inputs.length} inputs)';
}

/// Raises the fee of a claim or a refund of the party's own that waits in
/// the node's mempool, and returns the transaction it sent (htlc.Raise,
/// htlc/raise.go:103-250).
///
/// [waiting] is the spend as [claimContract] or [refundContract] returned
/// it, or as its record holds it, read back with
/// [deserializeTransactionHex]. A spend of six witness items is a claim
/// and the party must be the payee; any other is a refund and the party
/// must be the payer. Its input is checked against the contract's output as
/// the blocks hold it: the output must be unspent in a block
/// ([SwapErrorKind.spent] otherwise), carry the contract's script
/// ([SwapErrorKind.fundedOutput]), and the spend must pass [verifySpend] at
/// the output's value. The node's mempool must hold the spend
/// ([SwapErrorKind.notWaiting]): nothing is sent for a claim the mempool
/// does not hold.
///
/// At no rate a claim is raised at the estimate of [fees] until the tip is
/// within the depth and [bulkBlocks] blocks of the lock height, and at
/// [bulkFeeRate] with bulk from there on, past the lock height too. A
/// refund at no rate is raised at the estimate. At no rate the spend and
/// any child pay at most the contract amount together, [SwapTerms.amount]
/// or the output's value when that is less. A child that would pay more
/// pays that amount less the claim's fee, and one whose share is below
/// what the node takes as a child is refused with [SwapErrorKind.raiseCap].
/// A refund pays its fee out of its one output, and one whose replacement
/// the amount cannot pay is refused with [SwapErrorKind.raiseCap]. A rate
/// the caller gives is not capped.
///
/// A claim does not signal replacement, so it is not signed again: the
/// raise is a child that spends the claim's one output, with
/// [Raising.inputs] where that output alone cannot pay, to the claim's own
/// destination, signalling replacement ([childSequence]). The child pays
/// the rate for its own size and the claim's size, less what the claim
/// pays. A child the mempool already holds is replaced: the new one pays at
/// least its fees and [incrementalRelayRate] for its own size, at a higher
/// rate. A claim with more than one transaction below it is refused with
/// [SwapErrorKind.descendants]. The party's signer must hold the key of the
/// claim's destination ([SwapErrorKind.destination]). A refund signals
/// replacement: the raise is a new refund to the same destination at the
/// rate, and at least at [replacementFloor] over the waiting one.
///
/// Refused before the signer is asked, in this order: a spend without
/// exactly one input and one output ([SwapErrorKind.spendForm]); what
/// [partyKeyHash] refuses; a party whose key the spend's branch does not
/// name ([SwapErrorKind.wrongKey]); terms [checkTerms] refuses; what
/// [readChain] refuses; the output and the spend as above; a figure no node
/// holds ([SwapErrorKind.nodeReply], below); a rate of zero or below once
/// the estimate is read ([SwapErrorKind.txInvalidAmount]) or above the
/// ceiling, [bulkFeeRate] with bulk and [FeeLimits.maxFeeRateShorsPerVB] of
/// [limits] without ([SwapErrorKind.txFeeTooHigh]), both held before any
/// fee is computed; a destination as above; a waiting spend that already
/// pays the rate ([SwapErrorKind.raised]); and a child its inputs cannot
/// pay ([SwapErrorKind.txInsufficientFunds]). What the node throws passes
/// as it is.
///
/// Not in Go, whose ceilings are the package values tx.MaxFeeShors and
/// tx.MaxFeeRateShorsPerVB (tx/builder.go:109-111), which an operator may
/// tighten: whatever [limits] a caller raises, the rate is held to the range of
/// an int before it multiplies a size. A rate whose fee passes that range asks
/// a fee above every bound, and the raise pays the most it may, as for any fee
/// above that: a child what the claim and it may pay together less the claim's
/// fee, a refund the most the raise may pay at its size, the range of an int
/// for a rate given and at no rate the contract amount or the output's value,
/// whichever is less. The limits and the output then refuse what they refuse of
/// any fee. At no rate a claim is raised at [bulkFeeRate] at every tip from the
/// last blocks on, a tip at the end of the range past a lock height of 8 or
/// less among them. The node's figures are read only within the range a node
/// holds them in, and any other is refused with [SwapErrorKind.nodeReply] once
/// the mempool is read: the output's value outside 0 to [maxMoney]; a waiting
/// spend that keeps less than zero or more than its input holds; a size below
/// one virtual byte, a size with descendants below that, and either at
/// [vsizeLimit] or past it; and a fee past [maxMoney] either way.
///
/// [record], when set, receives the signed transaction before it is sent.
/// A refusal of the record or of the broadcast carries the signed
/// transaction beside it, as [sendTransaction] throws it.
///
/// Go takes [waiting] and [r] by value: the spend is read from a copy, and
/// the rate and bulk the call settles on are its own and never written
/// back.
Future<SoqTransaction> raiseSpend(
  SoqNode node,
  SwapParty party,
  SwapTerms terms,
  SoqTransaction waiting,
  Raising r,
  TransactionRecord? record, {
  required FeeSource fees,
  FeeLimits limits = defaultFeeLimits,
}) async {
  final spend = waiting.clone();
  final more = List<Utxo>.of(r.inputs);
  if (spend.inputs.length != 1 || spend.outputs.length != 1) {
    throw const SwapException(
      SwapErrorKind.spendForm,
      'want one input and one output',
    );
  }
  final claim = spend.inputs[0].witness.length == claimItems;
  final own = partyKeyHash(party);
  if ((claim && !bytesEqual(own, terms.params.payeeKeyHash)) ||
      (!claim && !bytesEqual(own, terms.params.payerKeyHash))) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      "the spend is not the party's own",
    );
  }
  final (:depth, :script) = checkTerms(terms);
  final info = await readChain(node, party.network);

  // The contract's output as the blocks hold it, and the spend against it.
  final input = spend.inputs[0];
  final id = displayId(input.txid);
  final vout = input.vout;
  final out = await node.getTxOut(id, vout, false);
  if (out == null) {
    throw SwapException(SwapErrorKind.spent, '$id:$vout');
  }
  if (out.scriptPubKeyHex != bytesToHex(script)) {
    throw SwapException(
      SwapErrorKind.fundedOutput,
      'the script at $id:$vout is not the one derived from the parameters',
    );
  }
  final funded = Utxo(txid: id, vout: vout, value: out.value);
  input
    ..scriptPubKey = Uint8List.fromList(script)
    ..value = out.value;
  verifySpend(spend, terms.params, out.value, party.verifier);

  final entry = await node.getMempoolEntry(spend.txid());
  if (entry == null) {
    throw SwapException(SwapErrorKind.notWaiting, spend.txid());
  }
  _checkWaiting(out.value, spend.outputs[0].value, entry);
  // At no rate the spend and any child pay at most the contract amount
  // together, and never more than the output holds.
  var limit = maxInt64;
  if (r.feeRate == 0) limit = min(terms.amount, out.value);
  var given = r.feeRate;
  var bulk = r.bulk;
  // Go's lockHeight - tip - depth <= bulkBlocks (htlc/raise.go:209), with
  // no difference past the range of an int: the tip is zero or above, the
  // depth one or above. A tip at or past last is in the last blocks, and
  // last less a tip below it is above zero.
  final last = terms.params.lockHeight - bulkBlocks;
  if (claim &&
      given == 0 &&
      (info.blocks >= last || last - info.blocks <= depth)) {
    given = bulkFeeRate;
    bulk = true;
  }
  final rate = await stepFeeRate(fees, given, bulk: bulk, limits: limits);
  // The rate is held before any fee is computed from it.
  final ceiling = bulk ? bulkFeeRate : limits.maxFeeRateShorsPerVB;
  if (rate <= 0) {
    throw SwapException(
      SwapErrorKind.txInvalidAmount,
      'fee rate $rate shors/vB',
    );
  }
  if (rate > ceiling) {
    throw SwapException(
      SwapErrorKind.txFeeTooHigh,
      'fee rate $rate shors/vB exceeds the ceiling $ceiling',
    );
  }
  final destination = spendDestination(
    party,
    spend.outputs[0].scriptPubKey,
    own: claim,
  );

  // The size the spend is priced at, or the size the node holds it at when
  // that is larger.
  final size = max(pricedVSize(spend), entry.size);
  final paid = out.value - spend.outputs[0].value;
  if (claim && entry.descendantCount > 2) {
    throw SwapException(
      SwapErrorKind.descendants,
      '${entry.descendantCount - 1} transactions below the claim',
    );
  }
  final t = claim
      ? _child(
          party,
          spend,
          destination,
          entry.descendantFees - entry.modifiedFee,
          entry.descendantSize - entry.size,
          size,
          paid,
          rate,
          ceiling,
          limit,
          more,
          bulk,
          limits,
        )
      : _replacement(
          party,
          terms.params,
          funded,
          destination,
          entry,
          size,
          spend.vsize(),
          paid,
          rate,
          limit,
          bulk,
          limits,
        );
  await sendTransaction(node, t, record);
  return t;
}

/// Refuses, with [SwapErrorKind.nodeReply], figures of the node no node
/// holds (not in Go, which reads them as they come): the output's [value]
/// outside 0 to [maxMoney]; a waiting spend that keeps, in [kept], less
/// than zero or more than [value]; the spend's size in [entry] below one
/// virtual byte or at [vsizeLimit] or past it; its size with what the
/// mempool holds below it below its own size or at [vsizeLimit] or past
/// it; and its fee or its fees with what the mempool holds below it past
/// [maxMoney] either way. A delta can move a fee the node counts below
/// zero; one past [maxMoney] is not read. Within these, the sums and
/// differences of the raise stay in the range of an int.
void _checkWaiting(int value, int kept, MempoolEntry entry) {
  final String figure;
  if (value < 0 || value > maxMoney) {
    figure = 'the output holds $value';
  } else if (kept < 0 || kept > value) {
    figure = 'the waiting spend keeps $kept of $value';
  } else if (entry.size < 1 || entry.size >= vsizeLimit) {
    figure = 'the waiting spend is ${entry.size} virtual bytes';
  } else if (entry.descendantSize < entry.size ||
      entry.descendantSize >= vsizeLimit) {
    figure =
        'the waiting spend is ${entry.size} virtual bytes, '
        '${entry.descendantSize} with what is below it';
  } else if (entry.modifiedFee < -maxMoney ||
      entry.modifiedFee > maxMoney ||
      entry.descendantFees < -maxMoney ||
      entry.descendantFees > maxMoney) {
    figure =
        'the waiting spend pays ${entry.modifiedFee}, '
        '${entry.descendantFees} with what is below it';
  } else {
    return;
  }
  throw SwapException(SwapErrorKind.nodeReply, figure);
}

/// Builds and signs the payment that raises a waiting claim (child,
/// htlc/raise.go:252-346). [children] and [childrenSize] are the fees and
/// virtual size of what the mempool holds below the claim, [size] the
/// claim's size and [paid] its fee, [ceiling] the rate the two may pay
/// together and [limit] what they may pay together: a child that would pay
/// more pays [limit] less [paid], and one for which that is below what the
/// node takes is refused ([SwapErrorKind.raiseCap]). [more] are the
/// further inputs the caller named, tried one at a time while the child
/// passes the ceiling or leaves its output below [minPaymentValue]. Without
/// [bulk] the fee is held to [FeeLimits.maxFeeShors] of [limits], and with
/// it to [nodeMaxTxFee] alone.
///
/// Not in Go: the rate and the ceiling are held to [maxInt64] ~/ the size
/// of the two before they multiply it. A rate past that asks a fee no int
/// holds, above every bound: the fee is held at [maxInt64], and [limit]
/// brings it to [limit] less [paid] as it would the fee itself. A ceiling
/// past that holds every fee within [limit]. The least fee of a
/// replacement is taken through [BigInt], and one past [maxInt64], which
/// is past [limit] less [paid] too, is refused with
/// [SwapErrorKind.raiseCap] as Go's order of checks would refuse it.
SoqTransaction _child(
  SwapParty party,
  SoqTransaction claim,
  String destination,
  int children,
  int childrenSize,
  int size,
  int paid,
  int rate,
  int ceiling,
  int limit,
  List<Utxo> more,
  bool bulk,
  FeeLimits limits,
) {
  // [_checkWaiting] holds paid, children, size and childrenSize, so the
  // sums stay in the range of an int, and a rate past maxInt64 ~/ both asks
  // more than the claim and its children pay.
  final both = size + childrenSize;
  if (rate <= maxInt64 ~/ both && paid + children >= rate * both) {
    throw SwapException(
      SwapErrorKind.raised,
      'the claim and its children pay ${paid + children} for $both virtual '
      'bytes, $rate shors a vB asked',
    );
  }
  final payTo = claim.outputs[0].scriptPubKey;
  final inputs = [
    Utxo(
      txid: claim.txid(),
      vout: 0,
      value: claim.outputs[0].value,
      address: destination,
    ),
  ];
  for (final u in more) {
    try {
      sameNetwork(u.address, party.address);
    } on SwapException catch (e) {
      throw SwapException(
        SwapErrorKind.network,
        'input ${u.txid}:${u.vout}',
        cause: e,
      );
    }
  }
  for (var n = 0; ; n++) {
    final t = SoqTransaction(version: txVersion);
    var total = 0;
    for (final u in [...inputs, ...more.take(n)]) {
      if (u.value <= 0 || u.value > maxMoney - total) {
        throw SwapException(
          SwapErrorKind.txInvalidAmount,
          'input ${u.txid}:${u.vout} of ${u.value} shors, $total before it',
        );
      }
      final Uint8List script;
      try {
        script = scriptFor(u.address);
      } on SwapException catch (e) {
        throw SwapException(
          SwapErrorKind.destination,
          'input ${u.txid}:${u.vout}',
          cause: e,
        );
      }
      t.addInput(
        txid: u.txid,
        vout: u.vout,
        value: u.value,
        scriptPubKey: script,
        address: u.address,
      );
      total += u.value;
    }
    for (final input in t.inputs) {
      input.sequence = childSequence;
    }
    t.addOutput(0, payTo);
    final own = t.vsize() + feeMarginVBytes;
    final weight = 4 * t.vsize();
    if (weight > maxTxLaneWeight) {
      throw SwapException(
        SwapErrorKind.txTooHeavy,
        'the child weighs $weight with ${t.inputs.length} inputs, bound '
        '$maxTxLaneWeight',
      );
    }
    final priced = size + own;
    // A rate past maxInt64 ~/ priced asks a fee no int holds: it is held at
    // maxInt64, above every bound below, and the limit takes it as it would
    // take the fee.
    var fee = rate > maxInt64 ~/ priced ? maxInt64 : rate * priced - paid;
    var least = 1;
    if (childrenSize > 0) {
      // A replacement pays the fees it replaces and the relay increment for
      // its own size, at a higher rate than the child it replaces. The
      // second is taken through BigInt: children * own can pass the range
      // of an int.
      final byRate =
          BigInt.from(children) *
              BigInt.from(own) ~/
              BigInt.from(childrenSize) +
          BigInt.one;
      if (byRate > BigInt.from(maxInt64)) {
        // Above any limit less what the claim pays: Go's fee then passes
        // limit and its least is above limit - paid.
        throw SwapException(
          SwapErrorKind.raiseCap,
          'the claim and its child may pay $limit, the claim pays $paid and '
          'the node takes a child of $own virtual bytes at $byRate or more',
        );
      }
      least = max(
        children + incrementalRelayRate * own,
        byRate.isValidInt ? byRate.toInt() : minInt64,
      );
      fee = max(fee, least);
    }
    if (fee < 1) {
      // A delta below zero on a waiting child can leave nothing owed: the
      // claim alone pays the rate.
      throw SwapException(
        SwapErrorKind.raised,
        'the claim pays $paid and owes its child $fee at $rate shors a vB',
      );
    }
    // A node relays no child below the relay floor for its own size.
    least = max(least, minRelayFeeRate * own);
    fee = max(fee, least);
    if (fee > limit - paid) {
      if (limit - paid < least) {
        throw SwapException(
          SwapErrorKind.raiseCap,
          'the claim and its child may pay $limit, the claim pays $paid and '
          'the node takes a child of $own virtual bytes at $least or more',
        );
      }
      fee = limit - paid;
    }
    // Past the ceiling a child with a further input can still be within
    // it: the fee a replacement owes grows with the child's size more
    // slowly than the ceiling does. paid + fee is at most limit here, and a
    // ceiling past maxInt64 ~/ priced holds it.
    if (ceiling <= maxInt64 ~/ priced && paid + fee > ceiling * priced) {
      if (n < more.length) continue;
      throw SwapException(
        SwapErrorKind.txFeeTooHigh,
        'a child fee of $fee for $priced virtual bytes with the claim, '
        'above $ceiling shors a vB with every input named',
      );
    }
    if ((!bulk && fee > limits.maxFeeShors) || fee > nodeMaxTxFee) {
      throw SwapException(
        SwapErrorKind.txFeeTooHigh,
        'a child fee of $fee for $priced virtual bytes with the claim',
      );
    }
    final value = total - fee;
    final floor = minPaymentValue(payTo);
    if (value < floor) {
      if (n < more.length) continue;
      throw SwapException(
        SwapErrorKind.txInsufficientFunds,
        "the claim's output and $n inputs hold $total, the child's fee is "
        '$fee and its output must hold $floor; name another output of the '
        "party's own key",
      );
    }
    t.outputs[0].value = value;
    signAll(t, party.signer);
    verifyAll(t, party.verifier);
    return t;
  }
}

/// Builds and signs the refund that replaces a waiting one (replacement,
/// htlc/raise.go:348-366). [waiting] is the waiting refund's mempool
/// entry, [size] the size it is priced at, [own] its size as it stands and
/// [paid] its fee. The new refund has the waiting one's form and size, pays
/// at least [replacementFloor] over it, and pays at most [limit]: a floor
/// above that is refused ([SwapErrorKind.raiseCap]).
SoqTransaction _replacement(
  SwapParty party,
  V6Params p,
  Utxo funded,
  String destination,
  MempoolEntry waiting,
  int size,
  int own,
  int paid,
  int rate,
  int limit,
  bool bulk,
  FeeLimits limits,
) {
  // A rate past maxInt64 ~/ size asks more than the refund pays.
  if (rate <= maxInt64 ~/ size && paid >= rate * size) {
    throw SwapException(
      SwapErrorKind.raised,
      'the refund pays $paid for $size virtual bytes, $rate shors a vB '
      'asked',
    );
  }
  final floor = replacementFloor(
    waiting.descendantFees,
    waiting.modifiedFee,
    waiting.size,
    size,
    own,
  );
  var at = max(rate, floor);
  final top = limit ~/ size;
  if (at > top) {
    if (floor > top) {
      throw SwapException(
        SwapErrorKind.raiseCap,
        'the refund may pay $limit, and the node takes its replacement at '
        '$floor shors a vB for $size virtual bytes or more',
      );
    }
    at = top;
  }
  return buildSpend(
    p,
    funded,
    null,
    destination,
    at,
    bulk,
    party.signer,
    party.address,
    party.verifier,
    limits,
  );
}
