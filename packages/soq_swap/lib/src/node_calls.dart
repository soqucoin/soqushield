/// The node calls of the swap: the funding, the audit, the claim, the claim
/// with a public secret, the refund and the search for the secret
/// (htlc/node.go:380-928).
///
/// Each call refuses, in Go's order, before the signer is asked, and every
/// refusal that needs no reply of the node comes before the node is asked.
/// A transaction that was signed and verified and then refused, by the
/// record, by a check after the record or by the node, rides on the
/// refusal as [SwapException.transaction].
///
/// Each call that prices a transaction takes a [FeeSource] beside the
/// node, where Go reads the estimate from the node: the funding, the two
/// claims and the refund here, and the raise. The source is asked only
/// when the caller names no rate, after the checks that need no rate and
/// before the signer.
library;

import 'dart:math' show max;
import 'dart:typed_data';

import 'bech32m.dart';
import 'bytes.dart';
import 'deserialize.dart';
import 'errors.dart';
import 'fee_source.dart';
import 'fees.dart';
import 'find_secret.dart';
import 'funding.dart';
import 'lockpair.dart';
import 'network.dart';
import 'node.dart';
import 'node_steps.dart';
import 'party.dart';
import 'payment.dart';
import 'spend.dart';
import 'transaction.dart';
import 'utxo.dart';
import 'v6_template.dart';

export 'find_secret.dart' show findSecret;

/// What [fundContract] needs beyond the terms (htlc.Funding,
/// htlc/node.go:64-84). Of [first] and [initiator], a funding sets one
/// and only one.
final class Funding {
  const Funding({
    required this.inputs,
    required this.changeAddress,
    this.feeRate = 0,
    this.lockMargin = 0,
    this.first = false,
    this.initiator,
  });

  /// Payment outputs of keys the party's signer holds.
  final List<Utxo> inputs;

  /// Receives what the inputs hold above the amount and the fee.
  final String changeAddress;

  /// In shors a virtual byte. Zero takes the fee source's estimate, as
  /// [SwapSpend.feeRate] does, held to the [FeeLimits] in force.
  final int feeRate;

  /// The least number of blocks between the node's tip and the lock
  /// height. Below 1 it is read as 1.
  final int lockMargin;

  /// The party funds first: it holds the secret, and no other lock of the
  /// swap exists yet.
  final bool first;

  /// The lock the initiator funded first on the other chain, as the party
  /// read it, when the party funds second: its lock height, that chain's
  /// tip and the time it was read, and the inclusion the party will claim
  /// with.
  final SwapLock? initiator;

  /// This funding with the given fields replaced. [initiator] cannot be
  /// cleared here: build a new [Funding] for a party that funds first.
  Funding copyWith({
    List<Utxo>? inputs,
    String? changeAddress,
    int? feeRate,
    int? lockMargin,
    bool? first,
    SwapLock? initiator,
  }) => Funding(
    inputs: inputs ?? this.inputs,
    changeAddress: changeAddress ?? this.changeAddress,
    feeRate: feeRate ?? this.feeRate,
    lockMargin: lockMargin ?? this.lockMargin,
    first: first ?? this.first,
    initiator: initiator ?? this.initiator,
  );

  @override
  String toString() =>
      'Funding(${inputs.length} inputs, change to $changeAddress, '
      '$feeRate shors/vB, lock margin $lockMargin, first $first, '
      'initiator $initiator)';
}

/// Builds, signs and broadcasts the transaction that funds the contract,
/// and returns its output, output 0 of the amount, and the transaction
/// (htlc.Fund, htlc/node.go:380-475). The party is the payer.
///
/// Below the height at which the node starts to run the contract's script,
/// an output of this form is spendable by anyone, and a funding a node took
/// above the height can confirm below it when the tip moves back. Nothing
/// is sent unless the node reports the activation height of each of the
/// three deployments the contract needs and its tip is at least the depth
/// of the terms above every one of them.
///
/// Refused before the node is asked: what [partyKeyHash] refuses; a party
/// whose key does not hash to the payer's key hash
/// ([SwapErrorKind.wrongKey]), since the payer of such a contract can never
/// refund; terms [checkTerms] refuses; a change address of another network
/// ([SwapErrorKind.network]); a funding that sets both [Funding.first] and
/// [Funding.initiator], or neither ([SwapErrorKind.role]). Refused on the
/// node's reply: what [readChain] and [checkActive] refuse; a lock height
/// fewer than [Funding.lockMargin] blocks above the tip
/// ([SwapErrorKind.lockTooNear]); and, for a party that funds second, a
/// lock that does not end early enough before the initiator's
/// ([SwapErrorKind.pair], the [LockPairException] inside it): the
/// initiator could then claim this contract late and still refund its own.
/// Then [buildFunding], [signAll] with the party's signer and [verifyAll]
/// with its verifier.
///
/// [record], when set, receives the signed transaction before it is sent.
/// Neither the signer nor the record is bounded in time, so for a party
/// that funds second the chain is read again after the record, and the
/// activation, the margin and the pair are checked again at its tip and a
/// second reading of [now]. When one no longer holds, its refusal comes
/// with the signed funding beside it, and nothing was sent; a failure of
/// that read is [SwapErrorKind.transient]. A refusal of the record or of
/// the broadcast carries the signed funding too. After
/// [SwapErrorKind.unknownOutcome] the caller sends those bytes again and
/// does not fund again: a second call builds a second funding, and nothing
/// here can see an earlier funding of the contract.
///
/// [now] is read at each check of the pair. A [DateTime] holds no monotonic
/// reading, so a wall clock set back between the initiator's read and a
/// check shortens the elapsed time the check counts.
Future<({Utxo output, SoqTransaction transaction})> fundContract(
  SoqNode node,
  SwapParty party,
  SwapTerms terms,
  Funding f,
  TransactionRecord? record, {
  required FeeSource fees,
  DateTime Function() now = DateTime.now,
  FeeLimits limits = defaultFeeLimits,
}) async {
  final own = partyKeyHash(party);
  if (!bytesEqual(own, terms.params.payerKeyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'the payer of the contract is not the party',
    );
  }
  final depth = checkTerms(terms).depth;
  try {
    sameNetwork(f.changeAddress, party.address);
  } on SwapException catch (e) {
    throw SwapException(e.kind, 'change address', cause: e);
  }
  if (f.first == (f.initiator != null)) {
    throw const SwapException(
      SwapErrorKind.role,
      "the funding states neither that the party funds first nor the "
      "initiator's lock, or states both",
    );
  }
  final info = await readChain(node, party.network);
  checkActive(info, depth);
  final margin = max(f.lockMargin, 1);
  final left = terms.params.lockHeight - info.blocks;
  if (left < margin) {
    throw SwapException(
      SwapErrorKind.lockTooNear,
      '$left blocks from the tip at ${info.blocks}, want $margin',
    );
  }
  final ours = SwapLock(
    chain: LockChain.soqucoin,
    lockHeight: terms.params.lockHeight,
    tip: info.blocks,
  );
  final initiator = f.initiator;
  if (initiator != null) {
    try {
      checkLockPair(initiator, ours, now());
    } on LockPairException catch (e) {
      throw SwapException(SwapErrorKind.pair, e.message, cause: e);
    }
  }
  final rate = await stepFeeRate(fees, f.feeRate, bulk: false, limits: limits);
  final t = buildFunding(
    terms.params,
    f.inputs,
    terms.amount,
    f.changeAddress,
    rate,
    limits: limits,
  );
  signAll(t, party.signer);
  verifyAll(t, party.verifier);
  await keepTransaction(t, record);
  final again = f.initiator;
  if (again != null) {
    // Not in Go, which checks the pair again at the tip read before the
    // signature: a reorganisation during the signature or the record can
    // lower the tip, and the SOQ lock then ends later than the first check
    // read. The chain is read again and the pair checked at its tip.
    try {
      final later = await readChain(node, party.network);
      checkActive(later, depth);
      final left = terms.params.lockHeight - later.blocks;
      if (left < margin) {
        throw SwapException(
          SwapErrorKind.lockTooNear,
          '$left blocks from the tip at ${later.blocks}, want $margin',
        );
      }
      checkLockPair(
        again,
        SwapLock(
          chain: LockChain.soqucoin,
          lockHeight: terms.params.lockHeight,
          tip: later.blocks,
        ),
        now(),
      );
    } on LockPairException catch (e) {
      throwBeside(
        e,
        t,
        kind: SwapErrorKind.pair,
        message: 'at the second check after the record; nothing was sent',
      );
    } on Object catch (e) {
      // A read that failed is no outcome to send again: nothing was sent,
      // and the funding's checks did not run at the new tip. It is
      // transient, and an adapter's unknownOutcome is kept as text alone so
      // that no isKind finds it.
      final failed =
          e is! SwapException || e.isKind(SwapErrorKind.unknownOutcome);
      throwBeside(
        e is SwapException && failed ? StateError('$e') : e,
        t,
        kind: failed ? SwapErrorKind.transient : null,
        message:
            'at the second read of the chain after the record; nothing '
            'was sent',
      );
    }
  }
  try {
    await node.broadcast(t.serializeHex(), t.txid());
  } on Object catch (e) {
    throwBeside(e, t, message: 'the broadcast failed');
  }
  return (
    output: Utxo(txid: t.txid(), vout: 0, value: terms.amount),
    transaction: t,
  );
}

/// Checks the output at an outpoint against the terms, as the party that
/// is about to act on it does: the payee before it claims or funds its own
/// side, the payer after it funded (htlc.Audit, htlc/node.go:477-517). It
/// returns the output with the value the node holds and the height of its
/// block.
///
/// From a tip at the lock height on, the funder's refund is final in the
/// next block, so a [blocksToLock] below 1 is refused with
/// [SwapErrorKind.lockTooNear] before anything else. A party that locks
/// its own coin or claims on the answer passes the blocks it needs to
/// finish before that height. Then: what [partyKeyHash] refuses; a party
/// whose key hashes to neither key hash of the contract
/// ([SwapErrorKind.wrongKey]); terms [checkTerms] refuses. On the node's
/// replies: what [readChain] and [checkActive] refuse for the depth of the
/// terms; an id that is not 64 hexadecimal digits
/// ([SwapErrorKind.outpoint]); no unspent output, a spend in the mempool
/// counted ([SwapErrorKind.notFunded]); another script than the 34 bytes
/// derived from the parameters, or a value below the amount
/// ([SwapErrorKind.fundedOutput]); two replies given at different tips
/// ([SwapErrorKind.tipMoved], which is transient: ask again); fewer
/// confirmations than the depth, and for a coinbase output than the
/// network's maturity ([SwapErrorKind.shallow]); fewer than [blocksToLock]
/// blocks left before the lock height ([SwapErrorKind.lockTooNear]).
///
/// An address string a counterparty sent takes no part: the script is
/// derived from the parameters and compared with the bytes the node holds.
Future<Funded> auditFunding(
  SoqNode node,
  SwapParty party,
  SwapTerms terms,
  String txid,
  int vout,
  int blocksToLock,
) async {
  if (blocksToLock < 1) {
    throw SwapException(
      SwapErrorKind.lockTooNear,
      '$blocksToLock blocks before the lock height asked, want 1 or more',
    );
  }
  final own = partyKeyHash(party);
  if (!bytesEqual(own, terms.params.payeeKeyHash) &&
      !bytesEqual(own, terms.params.payerKeyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'the contract names no key of the party',
    );
  }
  final checked = checkTerms(terms);
  return _audit(
    node,
    party.network,
    terms,
    checked.depth,
    checked.script,
    txid,
    vout,
    blocksToLock,
    mempool: true,
  );
}

/// The checks of [auditFunding] that ask the node (audit,
/// htlc/node.go:519-556), the output read with the mempool when [mempool]
/// is set and from the blocks alone when it is not.
Future<Funded> _audit(
  SoqNode node,
  SoqNetwork network,
  SwapTerms terms,
  int depth,
  Uint8List script,
  String txid,
  int vout,
  int blocksToLock, {
  required bool mempool,
}) async {
  final info = await readChain(node, network);
  checkActive(info, depth);
  final out = await readOutput(node, script, txid, vout, mempool);
  if (out.bestBlock != info.bestBlockHash) {
    throw const SwapException(
      SwapErrorKind.tipMoved,
      'the tip moved between two replies',
    );
  }
  if (out.value < terms.amount) {
    throw SwapException(
      SwapErrorKind.fundedOutput,
      'value ${out.value}, agreed ${terms.amount}',
    );
  }
  var need = depth;
  if (out.coinbase) {
    var maturity = network.coinbaseMaturity;
    if (maturity <= 0) maturity = SoqNetwork.mainnet.coinbaseMaturity;
    need = max(need, maturity);
  }
  if (out.confirmations < need) {
    throw SwapException(
      SwapErrorKind.shallow,
      '${out.confirmations} confirmations, want $need',
    );
  }
  final left = terms.params.lockHeight - info.blocks;
  if (left < blocksToLock) {
    throw SwapException(
      SwapErrorKind.lockTooNear,
      '$left blocks from the tip at ${info.blocks}, want $blocksToLock',
    );
  }
  return Funded(
    output: Utxo(
      txid: txid,
      vout: vout,
      value: out.value,
      height: info.blocks - out.confirmations + 1,
    ),
    confirmations: out.confirmations,
    tip: info.blocks,
  );
}

/// Audits the contract's output, then builds, signs and broadcasts the
/// claim that takes it with the secret (htlc.Claim, htlc/node.go:564-634).
/// The party is the payee.
///
/// A claim shows the secret to every node it reaches, so each check comes
/// before the signer is asked: the checks of the claim that ask no node
/// (the party, the preimage, the destination, the terms); an [inclusion]
/// below 1, or one whose sum with the depth passes an int64
/// ([SwapErrorKind.lockTooNear]), before the node is asked; every check of
/// [auditFunding], with the depth and [inclusion] as the blocks the tip
/// must leave before the lock height. [inclusion] is the number of blocks
/// allowed for the claim to get into a block; the claim then lies at least
/// the depth below the lock height, from which the payer's refund is
/// valid. Past that point the claim is refused, and a secret no chain shows
/// yet stays private. The destination must be a payment address whose key
/// the party's signer holds ([SwapErrorKind.destination]): only that key
/// can sign a child that raises the claim's fee.
///
/// The claim is built as [buildClaim] builds it, on the value the node
/// holds, with lock time 0. [record], when set, receives it before it is
/// sent; its bytes hold the secret. Neither the signer nor the record is
/// bounded in time, so every check of the audit runs a second time after
/// the record and just before the broadcast; when it refuses, the refusal
/// is [SwapErrorKind.lockTooNear] with the audit's refusal inside it and
/// the signed claim beside it. Nothing was sent, so an adapter's
/// [SwapErrorKind.unknownOutcome] from a read of that audit is kept as
/// text alone and the refusal is never of that kind. A claim that shows the
/// secret for the first time is not sent later, by this call or by the
/// caller; a payee whose secret is already public calls
/// [claimPublicSecret]. A refusal of the record or of the broadcast
/// carries the signed claim too.
///
/// The second audit must also read the value the claim was built on: the
/// claim's signature commits to it, an outpoint holds one value, and a
/// node refuses a claim of another. A second read of another value is
/// refused as the second audit refuses, [SwapErrorKind.lockTooNear] with
/// [SwapErrorKind.fundedOutput] inside and the signed claim beside it;
/// this comparison is not in htlc.Claim (htlc/node.go:626-631). The script
/// is held to the one derived from the parameters at both reads. The
/// height of the output's block is not compared: it may differ after a
/// reorganisation, and the claim does not commit to it.
Future<SoqTransaction> claimContract(
  SoqNode node,
  SwapParty party,
  SwapTerms terms,
  String txid,
  int vout,
  Uint8List preimage,
  SwapSpend s,
  int inclusion,
  TransactionRecord? record, {
  required FeeSource fees,
  FeeLimits limits = defaultFeeLimits,
}) async {
  final (:depth, :script) = _claimChecks(party, terms, preimage, s);
  if (inclusion < 1 || inclusion > maxInt64 - depth) {
    throw SwapException(
      SwapErrorKind.lockTooNear,
      'inclusion of $inclusion blocks, want 1 or more and a sum with the '
      'depth that an int64 holds',
    );
  }
  final funded = await _audit(
    node,
    party.network,
    terms,
    depth,
    script,
    txid,
    vout,
    depth + inclusion,
    mempool: true,
  );
  final rate = await stepFeeRate(fees, s.feeRate, bulk: s.bulk, limits: limits);
  final t = buildSpend(
    terms.params,
    funded.output,
    preimage,
    s.payToAddress,
    rate,
    s.bulk,
    party.signer,
    party.address,
    party.verifier,
    limits,
  );
  await keepTransaction(t, record);
  try {
    final again = await _audit(
      node,
      party.network,
      terms,
      depth,
      script,
      txid,
      vout,
      depth + inclusion,
      mempool: true,
    );
    // Both audits hold the script to the one derived from the parameters.
    // The claim's signature commits to the value of the first.
    if (again.output.value != funded.output.value) {
      throw SwapException(
        SwapErrorKind.fundedOutput,
        'value ${again.output.value} at $txid:$vout at the second audit, '
        'the claim spends ${funded.output.value}',
      );
    }
  } on Object catch (e) {
    // Not in Go, whose client gives rpc.ErrUnknownOutcome from a broadcast
    // alone: an adapter may throw unknownOutcome from a read. Nothing was
    // sent and the audit did not run at the new tip, so that is no outcome
    // to send again. It is kept as text alone so that no isKind finds it
    // beside the signed claim, as after the funding's second read.
    final unknown =
        e is SwapException && e.isKind(SwapErrorKind.unknownOutcome);
    throwBeside(
      unknown ? StateError('$e') : e,
      t,
      kind: SwapErrorKind.lockTooNear,
      message: e is SwapException && e.isKind(SwapErrorKind.lockTooNear)
          ? 'at the second audit after the record; nothing was sent'
          : 'the second audit after the record refused, and nothing was sent',
    );
  }
  try {
    await node.broadcast(t.serializeHex(), t.txid());
  } on Object catch (e) {
    throwBeside(e, t, message: 'the broadcast failed');
  }
  return t;
}

/// [claimContract] for a payee whose secret is already public: the other
/// chain shows it, or a mempool holds a claim that shows it
/// (htlc.ClaimPublicSecret, htlc/node.go:636-704). Such a payee loses the
/// output to the payer's refund unless its claim is mined first, and
/// showing the secret again costs it nothing, so the claim is sent inside
/// the margin, at the lock height and past it, while the output is
/// unspent in a block.
///
/// Every check of [claimContract] but the margin comes before the signer
/// is asked, the output read from the blocks alone: a spend the mempool
/// holds does not stop it. The output is then read with the mempool; when
/// the mempool does not spend it, that read must give the value and the
/// script the blocks gave, on which the claim is built
/// ([SwapErrorKind.fundedOutput] before the signer is asked). The waiting
/// spend is read from the node ([SoqNode.mempoolSpender]). A node replaces
/// a waiting spend that signals replacement, and from node 2.7.0 one with
/// a lock time, whatever its sequence, as a refund has; the claim then
/// pays at least [replacementFloor] over it. Refused with
/// [SwapErrorKind.noReplacement] before anything is sent: a waiting spend
/// that neither signals replacement nor sets a lock time, as a claim this
/// package built does not, and a claim that cannot pay the floor within
/// its ceiling and keep [minPaymentValue] in its output. A spend the node
/// names that is not one of the output is [SwapErrorKind.transient]. A
/// node before 2.7.0 keeps a refund that does not signal, and a node with
/// replacement off keeps every waiting spend: the answer is then the
/// node's refusal with the claim beside it.
///
/// There is no second audit: the secret is public, so a send after the tip
/// moves shows nothing new, and a node refuses a claim of a spent output.
/// The fee is the rate of [s], the estimate of [fees] at none, and at
/// least the replacement floor over a waiting spend. The caller states the
/// fact this function cannot check: a payee whose secret no chain shows yet,
/// and that calls it inside the margin, shows the secret at a tip from
/// which the payer's refund can win.
Future<SoqTransaction> claimPublicSecret(
  SoqNode node,
  SwapParty party,
  SwapTerms terms,
  String txid,
  int vout,
  Uint8List preimage,
  SwapSpend s,
  TransactionRecord? record, {
  required FeeSource fees,
  FeeLimits limits = defaultFeeLimits,
}) async {
  final (:depth, :script) = _claimChecks(party, terms, preimage, s);
  // No margin: minInt64 blocks before the lock height is no bound. The
  // output is read from the blocks alone: a refund that waits in the
  // mempool does not hold the output against a claim that pays more.
  final funded = await _audit(
    node,
    party.network,
    terms,
    depth,
    script,
    txid,
    vout,
    minInt64,
    mempool: false,
  );
  final rate = await stepFeeRate(fees, s.feeRate, bulk: s.bulk, limits: limits);
  final waiting = await _waitingSpend(node, txid, vout, funded.output, script);
  SoqTransaction build(int rate) => buildSpend(
    terms.params,
    funded.output,
    preimage,
    s.payToAddress,
    rate,
    s.bulk,
    party.signer,
    party.address,
    party.verifier,
    limits,
  );
  var t = build(rate);
  if (waiting != null) {
    final e = waiting.entry;
    final floor = replacementFloor(
      e.descendantFees,
      e.modifiedFee,
      e.size,
      pricedVSize(t),
      t.vsize(),
    );
    if (floor > rate) {
      try {
        t = build(floor);
      } on Object catch (cause) {
        throw SwapException(
          SwapErrorKind.noReplacement,
          'the waiting spend ${waiting.txid} pays ${e.descendantFees} with '
          'what the mempool holds below it, and the claim would pay $floor '
          'shors a vB',
          cause: cause,
        );
      }
    }
  }
  await sendTransaction(node, t, record);
  return t;
}

/// The spend of [txid]:[vout] that the node's mempool holds, or null when
/// the mempool spends the output in no transaction (waitingSpend,
/// htlc/node.go:706-747). A node replaces a waiting spend that signals
/// replacement, a sequence below [claimSequence] on any input, and from
/// 2.7.0 one that sets a lock time, whatever its sequences, when the
/// contested output is a witness version 6 program and the version 6
/// rules run in the next block; [claimPublicSecret] has audited both
/// before it calls. A waiting spend that does neither is refused with
/// [SwapErrorKind.noReplacement]: a node replaces it with no other spend.
/// A spend the node does not give, or gives as one that does not spend the
/// output or has no size, is [SwapErrorKind.transient].
///
/// The claim is built on [built], the output as the blocks hold it, of
/// [script]. An outpoint holds one value and one script, so an output read
/// here with another value or another script is refused with
/// [SwapErrorKind.fundedOutput] before the signer is asked; Go's
/// waitingSpend makes no such comparison (htlc/node.go:719-722).
Future<MempoolSpend?> _waitingSpend(
  SoqNode node,
  String txid,
  int vout,
  Utxo built,
  Uint8List script,
) async {
  final out = await node.getTxOut(txid, vout, true);
  if (out != null) {
    if (out.scriptPubKeyHex != bytesToHex(script)) {
      throw SwapException(
        SwapErrorKind.fundedOutput,
        'the script at $txid:$vout read with the mempool is not the one '
        'derived from the parameters',
      );
    }
    if (out.value != built.value) {
      throw SwapException(
        SwapErrorKind.fundedOutput,
        'value ${out.value} at $txid:$vout read with the mempool, the claim '
        'spends ${built.value}',
      );
    }
    return null;
  }
  final w = await node.mempoolSpender(txid, vout, leastSpendVSize);
  if (w == null) {
    throw SwapException(
      SwapErrorKind.transient,
      'the mempool spends $txid:$vout and no transaction read from it does',
    );
  }
  final SoqTransaction t;
  try {
    t = deserializeTransactionHex(w.hex);
  } on SwapException catch (e) {
    throw SwapException(e.kind, 'the waiting spend ${w.txid}', cause: e);
  }
  var spends = false;
  var signals = false;
  for (final input in t.inputs) {
    spends =
        spends ||
        (equalsIgnoringAsciiCase(displayId(input.txid), txid) &&
            input.vout == vout);
    signals = signals || input.sequence < claimSequence;
  }
  if (!spends || w.entry.size <= 0) {
    throw SwapException(
      SwapErrorKind.transient,
      'the node gave ${w.txid} as the spend of $txid:$vout, and it is not '
      'one of ${w.entry.size} virtual bytes that spends it',
    );
  }
  if (!signals && t.lockTime == 0) {
    throw SwapException(
      SwapErrorKind.noReplacement,
      'the waiting spend ${w.txid} neither signals replacement nor sets a '
      "lock time; a claim of the party's own is raised with raiseSpend",
    );
  }
  return w;
}

/// The checks of [claimContract] and [claimPublicSecret] that ask no node
/// (claimChecks, htlc/node.go:749-773), and the depth and the output script
/// of the terms: what [partyKeyHash] refuses; a party whose key is not the
/// payee's ([SwapErrorKind.wrongKey]); a preimage that is not 32 bytes
/// hashing to the contract's hash ([SwapErrorKind.preimage]); a
/// destination that is not a payment address, or whose key the party's
/// signer does not hold ([SwapErrorKind.destination]); terms [checkTerms]
/// refuses.
({int depth, Uint8List script}) _claimChecks(
  SwapParty party,
  SwapTerms terms,
  Uint8List preimage,
  SwapSpend s,
) {
  final own = partyKeyHash(party);
  if (!bytesEqual(own, terms.params.payeeKeyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'the payee of the contract is not the party',
    );
  }
  if (preimage.length != 32 ||
      !bytesEqual(sha256Of(preimage), terms.params.hash)) {
    throw const SwapException(
      SwapErrorKind.preimage,
      "preimage does not hash to the contract's hash",
    );
  }
  // Only the destination's key can sign the child that raises the claim.
  final Uint8List destination;
  try {
    destination = scriptFor(s.payToAddress);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.destination, 'the destination', cause: e);
  }
  if (destination.length != 34 ||
      destination[0] != 0x51 ||
      destination[1] != 0x20) {
    throw const SwapException(
      SwapErrorKind.destination,
      'the destination is not a payment address',
    );
  }
  try {
    signsFor(party.signer, s.payToAddress, destination.sublist(2));
  } on SwapException catch (e) {
    throw SwapException(
      SwapErrorKind.destination,
      "no child could raise the claim's fee",
      cause: e,
    );
  }
  return checkTerms(terms);
}

/// Builds, signs and broadcasts the refund that takes the contract's
/// output back (htlc.Refund, htlc/node.go:775-818). The party is the
/// payer.
///
/// Refused: what [partyKeyHash] refuses; a party whose key is not the
/// payer's ([SwapErrorKind.wrongKey]); parameters [V6Params.validate]
/// refuses; what [readChain] refuses; a tip below the lock height
/// ([SwapErrorKind.beforeLockHeight]), since a node takes a refund into its
/// mempool from the lock height on and the first block that can hold it is
/// the one after; what [readOutput] refuses, a spend in the mempool
/// counted. The refund is built as [buildRefund] builds it, on the value
/// the node holds. It shows no secret, so no depth and no activation rule
/// is asked of it. [record], when set, receives it before it is sent, and
/// a refusal of the record or of the broadcast carries it.
Future<SoqTransaction> refundContract(
  SoqNode node,
  SwapParty party,
  V6Params p,
  String txid,
  int vout,
  SwapSpend s,
  TransactionRecord? record, {
  required FeeSource fees,
  FeeLimits limits = defaultFeeLimits,
}) async {
  final own = partyKeyHash(party);
  if (!bytesEqual(own, p.payerKeyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'the payer of the contract is not the party',
    );
  }
  final script = p.outputScript();
  final info = await readChain(node, party.network);
  if (info.blocks < p.lockHeight) {
    throw SwapException(
      SwapErrorKind.beforeLockHeight,
      'tip ${info.blocks}, lock height ${p.lockHeight}',
    );
  }
  final out = await readOutput(node, script, txid, vout, true);
  final rate = await stepFeeRate(fees, s.feeRate, bulk: s.bulk, limits: limits);
  final t = buildSpend(
    p,
    Utxo(txid: txid, vout: vout, value: out.value),
    null,
    s.payToAddress,
    rate,
    s.bulk,
    party.signer,
    party.address,
    party.verifier,
    limits,
  );
  await sendTransaction(node, t, record);
  return t;
}
