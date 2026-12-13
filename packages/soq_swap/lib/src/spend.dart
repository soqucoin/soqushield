/// The two spends of the contract, read (htlc/spend.go:303-393). The
/// builders of the claim and the refund come with task 5.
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

import 'bytes.dart';
import 'errors.dart';
import 'sighash.dart';
import 'sizes.dart';
import 'transaction.dart';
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

SwapException _form(String message) =>
    SwapException(SwapErrorKind.spendForm, message);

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
/// [SwapErrorKind.invalidPublicKey] inside [SwapErrorKind.spendForm], and a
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
  } on SwapException catch (e) {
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
