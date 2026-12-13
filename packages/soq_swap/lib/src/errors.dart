/// The refusals of the package: one kind per sentinel error of the Go
/// packages it ports. A refusal that wraps another, as Go's `%w` does,
/// carries it as [SwapException.cause], and [SwapException.isKind] walks the
/// chain the way `errors.Is` does.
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
}

/// A refusal of the package. [kind] is the sentinel it stands for, [message]
/// says what was refused, and [cause] is the refusal it wraps, when there is
/// one. No message carries a witness item or a key.
final class SwapException implements Exception {
  const SwapException(this.kind, this.message, {this.cause});

  final SwapErrorKind kind;
  final String message;
  final Object? cause;

  /// Whether this refusal, or one it wraps, is of [kind]: `errors.Is`.
  bool isKind(SwapErrorKind kind) {
    Object? error = this;
    while (error is SwapException) {
      if (error.kind == kind) return true;
      error = error.cause;
    }
    return false;
  }

  @override
  String toString() {
    final text = 'SwapException(${kind.name}): $message';
    return cause == null ? text : '$text: $cause';
  }
}
