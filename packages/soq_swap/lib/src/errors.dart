/// The refusals of the package: one kind per sentinel error of the Go
/// packages it ports. A refusal that wraps another, as Go's `%w` does,
/// carries it as [SwapException.cause], and [SwapException.isKind] walks the
/// chain the way `errors.Is` does.
library;

import 'transaction.dart';

/// The sentinel a refusal stands for, one per Go sentinel error.
enum SwapErrorKind {
  /// htlc.ErrLockHeight: a lock height outside 1 to 499,999,999.
  lockHeight,

  /// htlc.ErrNotTemplate: a script that is not, byte for byte, the template
  /// for the parameters read from it.
  notTemplate,

  /// htlc.ErrKeySize: a public key that is not the raw 1,312-byte key.
  keySize,

  /// keys.ErrInvalidPublicKey: a public key whose first byte is 0xff, the
  /// node's invalid-key marker. Nothing can spend under such a key.
  invalidPublicKey,

  /// address.ErrInvalidChecksum.
  invalidChecksum,

  /// address.ErrInvalidLength: a string, a data part or a program of the
  /// wrong length.
  invalidLength,

  /// address.ErrInvalidHRP: no separator, nothing before it, or a prefix that
  /// is not the one asked for or belongs to no network.
  invalidHrp,

  /// address.ErrInvalidChar: a byte outside 33 to 126, mixed case, or a
  /// character outside the bech32 alphabet.
  invalidChar,

  /// address.ErrInvalidVersion: a witness version above 16 given to the
  /// encoder.
  invalidVersion,

  /// address.ErrUnsupportedWitnessVersion: a witness version the function
  /// asked does not decode: anything but 1 for a payment address, anything
  /// but 6 for the contract's form.
  unsupportedWitnessVersion,

  /// address.ErrInvalidPadding: a data part that is not a whole number of
  /// bytes.
  invalidPadding,

  /// tx.ErrWitnessProgramSize: a witness program that is not 32 bytes.
  witnessProgramSize,

  /// htlc.ErrPreimage: a secret whose SHA-256 is not the contract's hash.
  preimage,

  /// htlc.ErrWrongKey: a public key whose SHA-256 is not the key hash of the
  /// branch being spent: the payee's for a claim, the payer's for a refund.
  wrongKey,

  /// htlc.ErrSpendForm: a transaction that is not a claim or a refund of the
  /// contract in the form this package writes.
  spendForm,

  /// htlc.ErrNoSecret: a witness with no 32-byte item hashing to the
  /// contract's hash, as the witness of a refund.
  noSecret,

  /// tx.ErrHashType: a hash type byte other than SIGHASH_ALL (0x01).
  txHashType,

  /// tx.ErrSignature: a signature that does not verify over the sighash
  /// recomputed from the transaction as it stands.
  txSignature,

  /// htlc.ErrDestination: a destination that is not a payment address of
  /// the signer's network.
  destination,

  /// The signer refused: it threw where Go's tx.Signer returns an error.
  /// What it threw is the [SwapException.cause].
  signer,

  /// tx.ErrInvalidAmount: a value or a fee rate that is not positive, or a
  /// value above the money range.
  txInvalidAmount,

  /// tx.ErrFeeTooHigh: a fee rate or a fee above the limit in force.
  txFeeTooHigh,

  /// tx.ErrInsufficientFunds: a funded value that leaves nothing after the
  /// fee.
  txInsufficientFunds,

  /// tx.ErrBelowDust: an output below the payment floor of its script.
  txBelowDust,

  /// tx.ErrInputOverflow (tx/builder.go:136): input values whose sum passes
  /// the money range.
  txInputOverflow,

  /// tx.ErrTooHeavy (tx/batch.go:32): a transaction above
  /// maxTxLaneWeight, the heaviest the builders return.
  txTooHeavy,

  /// tx.ErrMalformed (tx/deserialize.go:15): bytes that are not a
  /// transaction in the form the package writes.
  txMalformed,

  /// tx.ErrUnsigned (tx/verify.go:21): an input with no witness.
  txUnsigned,

  /// tx.ErrWitnessForm (tx/verify.go:26): a witness that is not the two
  /// items of a payment spend, the 2,421-byte signature item and 0x00 and
  /// the key, over a witness version 1 program of 32 bytes. A key the node
  /// refuses is this kind with [invalidPublicKey] inside it.
  txWitnessForm,

  /// tx.ErrWrongKey (tx/verify.go:36): a payment witness whose key does not
  /// hash to the program of the output it spends. A key that is not the
  /// branch's in a spend of the contract is [wrongKey].
  txWrongKey,

  /// The error tx.requireSameNetwork returns with no sentinel
  /// (tx/builder.go:1055-1074): inputs whose addresses carry different
  /// prefixes. Its message says that the inputs mix networks.
  txMixedNetworks,

  /// htlc.ErrNoActivationHeights (htlc/node.go:157): a node that does not
  /// report the activation height of each deployment the contract needs.
  noActivationHeights,

  /// htlc.ErrNotActive (htlc/node.go:161): a tip that is not yet the
  /// swap's depth above the activation height of each deployment the
  /// contract needs.
  notActive,

  /// htlc.ErrDepth (htlc/node.go:165): a depth below the floor for the
  /// amount, or value lines the floor does not take.
  depth,

  /// htlc.ErrNetwork (htlc/node.go:168): an address that is not of the
  /// party's network, or a party that names no network.
  network,

  /// htlc.ErrNotFunded (htlc/node.go:172): an outpoint that holds no
  /// unspent output, a spend in the node's mempool counted where the
  /// mempool is read.
  notFunded,

  /// htlc.ErrFundedOutput (htlc/node.go:176): an output that is not the
  /// agreed contract: another script, or a value below the amount. Also,
  /// not in Go: a second read of the output in a claim that gives another
  /// value than the read the claim was built on, and, in a claim with a
  /// public secret, a read with the mempool that gives another script or
  /// value than the read from the blocks.
  fundedOutput,

  /// htlc.ErrShallow (htlc/node.go:179): a funding with fewer confirmations
  /// than the depth, or than the network's maturity for a coinbase output.
  shallow,

  /// htlc.ErrLockTooNear (htlc/node.go:188): a lock height with too few
  /// blocks left above the tip for the step asked.
  lockTooNear,

  /// htlc.ErrBeforeLockHeight (htlc/node.go:192): a refund asked while the
  /// tip is below the lock height.
  beforeLockHeight,

  /// htlc.ErrOutpoint (htlc/node.go:195): a transaction id that is not 64
  /// hexadecimal digits.
  outpoint,

  /// htlc.ErrTipMoved (htlc/node.go:199): two replies of the node given at
  /// different tips. It is [transient]: ask again.
  tipMoved,

  /// htlc.ErrRecord (htlc/node.go:202): a transaction the record refused.
  /// What the record threw is the cause. Nothing was sent.
  record,

  /// htlc.ErrNoSpend (htlc/node.go:205): a range of blocks in which nothing
  /// spends the output.
  noSpend,

  /// htlc.ErrRole (htlc/node.go:209): a funding that states both that the
  /// party funds first and the initiator's lock, or neither.
  role,

  /// htlc.ErrNoWitness (htlc/node.go:214): a spend of the output that the
  /// node prints with no witness items.
  noWitness,

  /// htlc.ErrNotWaiting (htlc/raise.go:27): a spend the node's mempool does
  /// not hold.
  notWaiting,

  /// htlc.ErrRaised (htlc/raise.go:31): a waiting spend that already pays
  /// the rate asked.
  raised,

  /// htlc.ErrSpent (htlc/raise.go:35): a contract output that a block
  /// already spends.
  spent,

  /// htlc.ErrDescendants (htlc/raise.go:42): a claim with more than one
  /// transaction below it in the mempool.
  descendants,

  /// htlc.ErrNoReplacement (htlc/raise.go:49): a waiting spend the claim
  /// cannot replace. Nothing was sent.
  noReplacement,

  /// htlc.ErrRaiseCap (htlc/raise.go:54): a raise at no rate whose cap is
  /// below what the node takes as the raise. Nothing was signed.
  raiseCap,

  /// lockpair.ErrPair (lockpair/lockpair.go:61): a participant's lock that
  /// does not end early enough before the initiator's. The lock pair's own
  /// refusal is the cause.
  pair,

  /// rpc.ErrTransient (rpc/client.go:184): a failure of the node that may
  /// pass. Ask again.
  transient,

  /// rpc.ErrPermanent (rpc/client.go:185): a request the node refused.
  permanent,

  /// rpc.ErrUnknownOutcome (rpc/client.go:186): a request that may have
  /// taken effect. A transaction beside it is sent again as it is.
  unknownOutcome,

  /// rpc.ErrNodeSyncing (rpc/client.go:188): a node in initial block
  /// download or behind its headers. It is [transient].
  nodeSyncing,

  /// rpc.ErrWrongChain (rpc/client.go:189): a node on another chain than
  /// the party's. It is [permanent].
  wrongChain,

  /// A reply of the node the package cannot read: the JSON of a block that
  /// does not parse into the fields read, or a witness item that is not
  /// hex (the unnamed decode errors of htlc.FindSecret, htlc/node.go:874-876
  /// and :888-891). What the decoder threw is the cause. Not in Go: also a
  /// figure no node holds: a tip below zero, which [readChain] refuses, and
  /// an output value or a mempool entry's size or fee outside the range a
  /// node keeps them in, which the raise refuses before any fee is computed
  /// from it.
  nodeReply,
}

/// A refusal of the package. [kind] is the sentinel it stands for, [message]
/// says what was refused, and [cause] is the refusal it wraps, when there is
/// one. No message carries a witness item or a key.
final class SwapException implements Exception {
  const SwapException(
    this.kind,
    this.message, {
    this.cause,
    this.transaction,
    this.spender = '',
  });

  final SwapErrorKind kind;
  final String message;
  final Object? cause;

  /// The signed transaction beside the refusal, where Go returns it with
  /// the error: a transaction that was signed and verified, and then
  /// refused by the record, by a check after the record or by the
  /// broadcast. Null for a refusal before anything was signed. It is never
  /// printed: a claim's bytes hold the secret.
  final SoqTransaction? transaction;

  /// The id of the spend beside a refusal of the secret search, where Go
  /// returns it with the error: a spend with no witness, one whose witness
  /// shows no secret, and one whose witness item is not hex. '' otherwise.
  final String spender;

  /// Whether this refusal, or one it wraps, is of [kind]: `errors.Is`. A
  /// kind Go defines as wrapping another is that kind too: [tipMoved] and
  /// [nodeSyncing] are [transient], and [wrongChain] is [permanent].
  bool isKind(SwapErrorKind kind) {
    Object? error = this;
    while (error is SwapException) {
      if (error.kind == kind || _implies(error.kind, kind)) return true;
      error = error.cause;
    }
    return false;
  }

  /// Whether Go's sentinel of [kind] wraps the sentinel of [other]
  /// (htlc/node.go:199, rpc/client.go:188-189).
  static bool _implies(SwapErrorKind kind, SwapErrorKind other) =>
      switch (kind) {
        SwapErrorKind.tipMoved ||
        SwapErrorKind.nodeSyncing => other == SwapErrorKind.transient,
        SwapErrorKind.wrongChain => other == SwapErrorKind.permanent,
        _ => false,
      };

  @override
  String toString() {
    final text = 'SwapException(${kind.name}): $message';
    return cause == null ? text : '$text: $cause';
  }
}
