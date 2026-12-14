/// The two spends of the contract, built and read (htlc/spend.go:69-393).
///
/// The witness of a spend, first item deepest on the stack. The node reads
/// the last item as the trailer every input carries and the one before it
/// as the witnessScript (src/script/interpreter.cpp, the witness version 6
/// branch).
///
///     claim:  signature, key, preimage, selector 0x01, witnessScript, trailer
///     refund: signature, key, selector (empty),        witnessScript, trailer
library;

import 'dart:typed_data';

import 'bech32m.dart';
import 'bytes.dart';
import 'errors.dart';
import 'fees.dart';
import 'sighash.dart';
import 'signer.dart';
import 'sizes.dart';
import 'transaction.dart';
import 'utxo.dart';
import 'v6_template.dart';
import 'verifier.dart';

/// The items of a claim's witness.
const int claimItems = 6;

/// The items of a refund's witness.
const int refundItems = 5;

/// A signature item is the 2,420-byte signature and the hash type byte.
const int signatureItemSize = signatureSize + 1;

/// The first byte of the trailer: 0x00, then the signer's raw key, 1,313
/// bytes. Consensus requires the leading byte of the last witness item of
/// every input; relay takes this length.
const int trailerPrefix = 0x00;

/// The largest lengths a node relays for the two witness items that can
/// change length while the transaction id and the signature stay the same:
/// the key item as 0x00 and the key, which the node hashes without the byte
/// (src/script/interpreter.cpp, OP_CHECKDILITHIUMKEYHASH), and the trailer
/// at the length of a signature item (src/policy/policy.cpp,
/// IsWitnessStandard). Anyone who relays a spend can put these lengths in
/// place, and a block producer prices the copy it holds.
const int relayedKeyItemSize = publicKeySize + 1;
const int relayedTrailerSize = signatureItemSize;

SwapException _form(String message) =>
    SwapException(SwapErrorKind.spendForm, message);

/// The signed transaction that takes the contract's output with the secret
/// (htlc.BuildClaim): one input, the funded output; one output, the funded
/// value less the fee, to [payToAddress]. Version 2, lock time 0, sequence
/// [claimSequence], SIGHASH_ALL.
///
/// The fee is [feeRateShorsPerVB], in shors a virtual byte (not a kilobyte),
/// for [pricedVSize]: the largest form of the claim a node relays, the key
/// item as 0x00 and the key and the trailer at 2,421 bytes, and
/// [feeMarginVBytes]. Whoever relays the
/// claim can put that form in place under the same transaction id, and a
/// block producer prices the copy it holds; the claim then still pays
/// [feeRateShorsPerVB].
///
/// A claim shows the secret to every node it reaches, so nothing is signed
/// and nothing is returned unless the claim is one the script accepts.
/// Refused before the signer is asked to sign: a lock height outside the
/// range ([SwapErrorKind.lockHeight]); a preimage that does not hash to the
/// contract's hash ([SwapErrorKind.preimage]); a signer whose key is not the
/// raw key ([SwapErrorKind.keySize]), begins 0xff, which the node refuses in
/// every spend ([SwapErrorKind.invalidPublicKey]), or does not hash to the
/// payee's key hash ([SwapErrorKind.wrongKey]); a destination that is not a
/// payment address of the signer's network ([SwapErrorKind.destination]); a
/// funded value or a fee rate outside the range ([SwapErrorKind.txInvalidAmount]);
/// a fee rate or a fee above [limits] ([SwapErrorKind.txFeeTooHigh]), both
/// held before the rate and the size are multiplied; a
/// value that leaves nothing after the fee ([SwapErrorKind.txInsufficientFunds])
/// or less than [minPaymentValue] of the destination's script
/// ([SwapErrorKind.txBelowDust]). What the signer throws is the cause of a
/// [SwapErrorKind.signer] refusal. The signed transaction is then checked
/// with [verifySpend] and its refusal is returned as it is.
///
/// [funded] names the output: its transaction id, index and value. The
/// function cannot see whether that output exists, is confirmed or is
/// already spent. A transaction id that is not 64 hexadecimal digits is an
/// [ArgumentError] or a [FormatException], as the Go decode error is no
/// sentinel. [signerAddress] selects the key in [signer] and sets the
/// network the destination must be on.
SoqTransaction buildClaim({
  required V6Params params,
  required Utxo funded,
  required List<int> preimage,
  required String payToAddress,
  required int feeRateShorsPerVB,
  required Signer signer,
  required String signerAddress,
  required Verifier verifier,
  FeeLimits limits = defaultFeeLimits,
}) => buildSpend(
  params,
  funded,
  preimage,
  payToAddress,
  feeRateShorsPerVB,
  false,
  signer,
  signerAddress,
  verifier,
  limits,
);

/// The signed transaction that takes the contract's output back for the
/// payer (htlc.BuildRefund). It has the shape of a claim with no preimage,
/// lock time the contract's lock height and sequence [refundSequence]. The
/// refusals are those of [buildClaim], with the payer's key hash as the key
/// hash.
///
/// The function builds at any tip. A node refuses the refund as non-final
/// until its tip is at the lock height; the first block that can hold it
/// is the one after.
SoqTransaction buildRefund({
  required V6Params params,
  required Utxo funded,
  required String payToAddress,
  required int feeRateShorsPerVB,
  required Signer signer,
  required String signerAddress,
  required Verifier verifier,
  FeeLimits limits = defaultFeeLimits,
}) => buildSpend(
  params,
  funded,
  null,
  payToAddress,
  feeRateShorsPerVB,
  false,
  signer,
  signerAddress,
  verifier,
  limits,
);

/// buildSpend (htlc/spend.go:113-213): a claim when [preimage] is set and
/// a refund when it is null. With [bulk] the fee rate may reach
/// [bulkFeeRate] and the fee is held by that rate alone; without it the
/// limits of package tx hold both. The node calls build with [bulk] when the
/// caller's spend or raise asks for it; [buildClaim] and [buildRefund] never
/// do. The package's export hides it: the node calls reach it from src.
SoqTransaction buildSpend(
  V6Params p,
  Utxo funded,
  List<int>? preimage,
  String payToAddress,
  int feeRateShorsPerVB,
  bool bulk,
  Signer signer,
  String signerAddress,
  Verifier verifier,
  FeeLimits limits,
) {
  final script = p.script();
  if (preimage != null &&
      (preimage.length != 32 || !bytesEqual(sha256Of(preimage), p.hash))) {
    throw const SwapException(
      SwapErrorKind.preimage,
      "preimage does not hash to the contract's hash",
    );
  }
  final outputScript = p.outputScript();

  // The key first: a spend under a key the branch does not name fails at
  // the node, and a failed claim has still shown the secret.
  final keyHash = preimage != null ? p.payeeKeyHash : p.payerKeyHash;
  final Uint8List publicKey;
  try {
    // The transaction holds its own copy: the signer may keep its list.
    publicKey = Uint8List.fromList(signer.publicKeyFor(signerAddress));
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.signer,
      'public key for $signerAddress',
      cause: e,
    );
  }
  if (!bytesEqual(v6KeyHash(publicKey), keyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'public key does not hash to the key hash of this branch',
    );
  }

  final payScript = _destinationScript(payToAddress, signerAddress);
  if (funded.value <= 0 || funded.value > maxMoney) {
    throw SwapException(
      SwapErrorKind.txInvalidAmount,
      'funded value ${funded.value}',
    );
  }

  final t = SoqTransaction();
  t.addInput(
    txid: funded.txid,
    vout: funded.vout,
    value: funded.value,
    scriptPubKey: outputScript,
    address: signerAddress,
  );
  if (preimage != null) {
    t.inputs[0].sequence = claimSequence;
    t.lockTime = 0;
  } else {
    t.inputs[0].sequence = refundSequence;
    t.lockTime = p.lockHeight;
  }
  t.addOutput(0, payScript);

  // The fee is measured on the largest form a node relays: the final item
  // sizes, with the key item and the trailer at relayedKeyItemSize and
  // relayedTrailerSize.
  t.inputs[0].witness = _witness(
    Uint8List(signatureItemSize),
    publicKey,
    preimage,
    script,
  );
  if (feeRateShorsPerVB <= 0) {
    throw SwapException(
      SwapErrorKind.txInvalidAmount,
      'fee rate $feeRateShorsPerVB shors/vB',
    );
  }
  final vsize = pricedVSize(t);
  _checkSpendFee(vsize, feeRateShorsPerVB, bulk, limits);
  final fee = vsize * feeRateShorsPerVB;
  final value = funded.value - fee;
  if (value <= 0) {
    throw SwapException(
      SwapErrorKind.txInsufficientFunds,
      'funded value ${funded.value}, fee $fee',
    );
  }
  final floor = minPaymentValue(payScript);
  if (value < floor) {
    throw SwapException(
      SwapErrorKind.txBelowDust,
      '$value shors left after a fee of $fee, floor $floor',
    );
  }
  t.outputs[0].value = value;

  // The node signs a witness version 6 spend over the witnessScript, not
  // over the output script.
  final digest = sigHashWithScriptCode(t, 0, script, sigHashAll);
  final Uint8List signature;
  try {
    signature = signer.sign(signerAddress, digest);
  } on Object catch (e) {
    throw SwapException(SwapErrorKind.signer, 'sign', cause: e);
  }
  t.inputs[0].witness = _witness(
    Uint8List.fromList([...signature, sigHashAll]),
    publicKey,
    preimage,
    script,
  );

  verifySpend(t, p, funded.value, verifier);
  return t;
}

/// checkSpendFee (htlc/spend.go:218-232): the ceiling of a claim, a refund
/// or a raise. With [bulk], a rate up to [bulkFeeRate], the fee then held
/// by that rate for the size measured; without it, the limits of package
/// tx. Go checks the fee after the product; here the fee ceiling is held as
/// a rate for [vsize] before it, so limits a caller raises cannot let the
/// product pass the range of an int.
void _checkSpendFee(
  int vsize,
  int feeRateShorsPerVB,
  bool bulk,
  FeeLimits limits,
) {
  if (bulk) {
    if (feeRateShorsPerVB > bulkFeeRate) {
      throw SwapException(
        SwapErrorKind.txFeeTooHigh,
        'fee rate $feeRateShorsPerVB shors/vB exceeds bulkFeeRate '
        '$bulkFeeRate',
      );
    }
    return;
  }
  if (feeRateShorsPerVB > limits.maxFeeRateShorsPerVB) {
    throw SwapException(
      SwapErrorKind.txFeeTooHigh,
      'fee rate $feeRateShorsPerVB shors/vB exceeds maxFeeRateShorsPerVB '
      '${limits.maxFeeRateShorsPerVB}',
    );
  }
  // For a positive rate and size, the rate is above maxFeeShors ~/ vsize
  // exactly when the product is above maxFeeShors.
  if (feeRateShorsPerVB > limits.maxFeeShors ~/ vsize) {
    throw SwapException(
      SwapErrorKind.txFeeTooHigh,
      'fee rate $feeRateShorsPerVB shors/vB for $vsize vbytes exceeds '
      'maxFeeShors ${limits.maxFeeShors}',
    );
  }
}

/// The items of a claim ([preimage] set) or a refund (null), each its own
/// bytes (htlc/spend.go:235-243).
List<Uint8List> _witness(
  Uint8List signatureItem,
  Uint8List publicKey,
  List<int>? preimage,
  Uint8List script,
) => [
  signatureItem,
  Uint8List.fromList(publicKey),
  if (preimage != null) Uint8List.fromList(preimage),
  Uint8List.fromList(preimage != null ? const [0x01] : const []),
  Uint8List.fromList(script),
  Uint8List.fromList([trailerPrefix, ...publicKey]),
];

/// The output script of a payment address (htlc/spend.go:249-266). The
/// address goes through the package's payment decoder, which takes witness
/// version 1 and the prefixes of the SDK's networks only, and it must carry
/// the prefix of the signer's address. Every refusal is
/// [SwapErrorKind.destination], the decoder's own inside it.
Uint8List _destinationScript(String payToAddress, String signerAddress) {
  final String payHrp;
  try {
    payHrp = hrpOf(payToAddress);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.destination, 'the destination', cause: e);
  }
  final String signerHrp;
  try {
    signerHrp = hrpOf(signerAddress);
  } on SwapException catch (e) {
    throw SwapException(
      SwapErrorKind.destination,
      'the signer address',
      cause: e,
    );
  }
  if (payHrp != signerHrp) {
    throw SwapException(
      SwapErrorKind.destination,
      'destination prefix "$payHrp", signer prefix "$signerHrp"',
    );
  }
  try {
    return scriptFor(payToAddress);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.destination, 'the destination', cause: e);
  }
}

/// A copy of a claim or a refund with its key item as 0x00 and the key and
/// its trailer as 0x00 and 2,420 zero bytes: the largest form a node relays,
/// with the same transaction id and the same signature. The builders' fee
/// pays for its size. The spend must be in the form this package writes:
/// one input with the six items of a claim or the five of a refund, the
/// key item the raw 1,312-byte key. Anything else is no spend of the
/// contract and is refused with an [ArgumentError], never sized: in a
/// witness of two items with the key as its second, the key item is the
/// last item too.
SoqTransaction largestRelayedForm(SoqTransaction spend) {
  final large = spend.clone();
  final items = large.inputs.length == 1
      ? large.inputs[0].witness
      : const <Uint8List>[];
  final written =
      (items.length == claimItems || items.length == refundItems) &&
      items[1].length == publicKeySize;
  if (!written) {
    throw ArgumentError.value(
      spend,
      'spend',
      'is no spend of the contract in the form this package writes',
    );
  }
  items[1] = Uint8List.fromList([0x00, ...items[1]]);
  items[items.length - 1] = Uint8List(relayedTrailerSize);
  return large;
}

/// The virtual size the fee of a claim or a refund pays for: that of
/// [largestRelayedForm] and [feeMarginVBytes] (htlc/spend.go:170-178,
/// htlc/raise.go:437-446). Nothing else in the package computes the size a
/// fee pays for.
int pricedVSize(SoqTransaction spend) =>
    largestRelayedForm(spend).vsize() + feeMarginVBytes;

/// Checks that [tx] is a claim or a refund of the contract [p], spending an
/// output of [value] shors, in the form this package writes
/// (htlc.VerifySpend). It repeats what the node's script check reads and
/// holds each field the script leaves open to one value:
///
/// - one input, whose output script is [V6Params.outputScript] and whose
///   value is [value]; transaction version 2;
/// - six witness items for a claim, five for a refund, in the order of the
///   package: a 2,421-byte signature item ending in SIGHASH_ALL, the raw
///   1,312-byte key, for a claim the 32-byte preimage that hashes to the
///   contract's hash, the selector (the byte 0x01 for a claim, the empty
///   item for a refund), the witnessScript equal to [V6Params.script], and
///   the trailer, 0x00 and the same key;
/// - a claim has lock time 0 and sequence [claimSequence], a refund lock
///   time [V6Params.lockHeight] and sequence [refundSequence];
/// - the key hashes to the payee's key hash for a claim and to the payer's
///   for a refund, and the signature verifies under it over the digest with
///   the witnessScript as script code.
///
/// It is stricter than the node, which also accepts the key with a leading
/// zero, any true or false selector in a block, a refund with a later lock
/// time or another non-final sequence, a claim with another sequence or
/// another lock time it holds final, any trailer that starts with 0x00,
/// other hash types (the anyprevout ones excepted), transaction version 1
/// and a transaction with further inputs. What passes here passes the
/// script; what the node accepts in another form is refused here with
/// [SwapErrorKind.spendForm], and a hash type that is not SIGHASH_ALL with
/// [SwapErrorKind.txHashType] inside it. A preimage that does not hash to
/// the contract's hash is [SwapErrorKind.preimage], a key that is not the
/// branch's [SwapErrorKind.wrongKey], a key the node refuses
/// [SwapErrorKind.invalidPublicKey] inside [SwapErrorKind.spendForm], whatever
/// [verifier] throws the cause of a [SwapErrorKind.spendForm] refusal, and a
/// signature that does not verify [SwapErrorKind.txSignature].
///
/// The key item and the trailer are outside the signature. Anyone who holds
/// a spend this package built can rewrite them into a form the node
/// accepts, and the transaction id stays the same while the size changes.
///
/// The outputs, the fee and the state of the chain are not checked: whether
/// the output exists and is unspent, whether witness version 6 is enforced,
/// and whether the tip has reached the lock height. No refusal names a
/// witness item: a claim's witness holds the secret.
void verifySpend(SoqTransaction tx, V6Params p, int value, Verifier verifier) {
  final script = p.script();
  final outputScript = p.outputScript();
  if (tx.inputs.length != 1) throw _form('want one input');
  if (tx.version != txVersion) {
    throw _form('transaction version ${tx.version}, want $txVersion');
  }
  final input = tx.inputs[0];
  if (!bytesEqual(input.scriptPubKey, outputScript)) {
    throw _form("the input does not spend the contract's output script");
  }
  if (input.value != value) {
    throw _form('the input carries value ${input.value}, want $value');
  }

  final w = input.witness;
  final bool claim;
  final Uint8List keyHash;
  final List<int> selector;
  switch (w.length) {
    case claimItems:
      claim = true;
      keyHash = p.payeeKeyHash;
      selector = const [0x01];
    case refundItems:
      claim = false;
      keyHash = p.payerKeyHash;
      selector = const [];
    default:
      throw _form('${w.length} witness items');
  }
  final signatureItem = w[0];
  final publicKey = w[1];
  final gotSelector = w[w.length - 3];
  final gotScript = w[w.length - 2];
  final trailer = w[w.length - 1];

  if (signatureItem.length != signatureItemSize) {
    throw _form(
      'signature item is ${signatureItem.length} bytes, '
      'want $signatureItemSize',
    );
  }
  if (publicKey.length != publicKeySize) {
    throw _form('key item is ${publicKey.length} bytes, want $publicKeySize');
  }
  if (claim) {
    final preimage = w[2];
    if (preimage.length != 32) {
      throw _form('preimage item is ${preimage.length} bytes, want 32');
    }
    if (!bytesEqual(sha256Of(preimage), p.hash)) {
      throw const SwapException(
        SwapErrorKind.preimage,
        "preimage does not hash to the contract's hash",
      );
    }
    if (tx.lockTime != 0 || input.sequence != claimSequence) {
      throw _form(
        'claim with lock time ${tx.lockTime} and sequence '
        '0x${input.sequence.toRadixString(16)}, want 0 and '
        '0x${claimSequence.toRadixString(16)}',
      );
    }
  } else if (tx.lockTime != p.lockHeight || input.sequence != refundSequence) {
    throw _form(
      'refund with lock time ${tx.lockTime} and sequence '
      '0x${input.sequence.toRadixString(16)}, want ${p.lockHeight} and '
      '0x${refundSequence.toRadixString(16)}',
    );
  }
  if (!bytesEqual(gotSelector, selector)) {
    throw _form('selector of ${gotSelector.length} bytes');
  }
  if (!bytesEqual(gotScript, script)) {
    throw _form("the witnessScript item is not the contract's script");
  }
  if (trailer.length != 1 + publicKey.length ||
      trailer[0] != trailerPrefix ||
      !bytesEqual(Uint8List.sublistView(trailer, 1), publicKey)) {
    throw _form('the trailer is not 0x00 and the key item');
  }
  final hashType = signatureItem[signatureSize];
  if (hashType != sigHashAll) {
    throw SwapException(
      SwapErrorKind.spendForm,
      'hash type 0x${hashType.toRadixString(16).padLeft(2, '0')}',
      cause: const SwapException(
        SwapErrorKind.txHashType,
        'the hash type is not SIGHASH_ALL (0x01)',
      ),
    );
  }
  if (!bytesEqual(sha256Of(publicKey), keyHash)) {
    throw const SwapException(
      SwapErrorKind.wrongKey,
      'public key does not hash to the key hash of this branch',
    );
  }
  final digest = sigHashWithScriptCode(tx, 0, script, hashType);
  // keys.Verify refuses the node's invalid-key marker before it verifies,
  // whatever verifier is passed in here.
  if (publicKey[0] == 0xff) {
    throw const SwapException(
      SwapErrorKind.spendForm,
      'the key is one the node refuses',
      cause: SwapException(
        SwapErrorKind.invalidPublicKey,
        "public key first byte 0xff is the node's invalid-key marker",
      ),
    );
  }
  final bool ok;
  try {
    ok = verifier.verify(
      publicKey,
      digest,
      Uint8List.sublistView(signatureItem, 0, signatureSize),
    );
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.spendForm,
      'the verifier refused the key',
      cause: e,
    );
  }
  if (!ok) {
    throw const SwapException(
      SwapErrorKind.txSignature,
      'signature does not verify over the recomputed sighash',
    );
  }
}
