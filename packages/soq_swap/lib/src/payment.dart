/// A payment of SOQ from payment outputs, its signature and its check
/// (tx/builder.go:179-224, 955-1158; tx/verify.go). The funding of the
/// contract is such a payment: its inputs are witness version 1 outputs of
/// keys the party's signer holds, and each input carries the two-item
/// witness of the node's single-key path:
///
///     signature and hash type (2,421 bytes), 0x00 and the key (1,313 bytes)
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
import 'verifier.dart';

/// The unsigned transaction that pays [amount] shors to [recipientScript]
/// from [inputs], with the remainder above the fee to [changeScript]
/// (tx.BuildSendTransaction). The recipient is output 0.
///
/// Each input's script is derived from its address ([scriptFor]), which
/// takes the network from the address: that script is what the digest
/// commits to. The fee is [SoqTransaction.estimateFee] at [feeRate] of the
/// two-output form, the recipient's output and the change. A remainder at
/// or above [minPaymentValue] of [changeScript] is the change output; a
/// smaller one is left to the fee, and the transaction then has the
/// recipient's output alone.
///
/// Refused, in this order: inputs whose prefixes differ
/// ([SwapErrorKind.txMixedNetworks]; an address with no prefix is refused
/// by [hrpOf]); an amount that is not positive or above [maxMoney]
/// ([SwapErrorKind.txInvalidAmount]); an amount below [minPaymentValue] of
/// [recipientScript] ([SwapErrorKind.txBelowDust]); an input value outside
/// the range ([SwapErrorKind.txInvalidAmount]) or values whose sum passes it
/// ([SwapErrorKind.txInputOverflow]); an input address that is not a
/// payment address of one of the networks, refused by [scriptFor]; a
/// two-output form above [maxTxLaneWeight] ([SwapErrorKind.txTooHeavy]); a
/// rate that is not positive ([SwapErrorKind.txInvalidAmount]); a rate or a
/// fee above [limits] ([SwapErrorKind.txFeeTooHigh]); inputs worth less
/// than the amount and the fee ([SwapErrorKind.txInsufficientFunds]).
///
/// Go multiplies the rate and the size before it checks the rate and the
/// fee. Here both are held before the product, the fee ceiling as a rate
/// for the size measured, so limits a caller raises cannot let the product
/// pass the range of an int; the answer is Go's for every product that
/// fits. Go's change, the inputs less the amount and the fee
/// (tx/builder.go:1021), is taken here as the fee against the inputs less
/// the amount, so a fee near the end of the range under such limits is
/// refused and never leaves a change past it.
SoqTransaction buildSendTransaction(
  List<Utxo> inputs,
  List<int> recipientScript,
  int amount,
  List<int> changeScript,
  int feeRate, {
  FeeLimits limits = defaultFeeLimits,
}) {
  _requireSameNetwork(inputs);
  _checkAmount(amount, 'amount');
  final floor = minPaymentValue(recipientScript);
  if (amount < floor) {
    throw SwapException(
      SwapErrorKind.txBelowDust,
      '$amount shors to the recipient, floor $floor',
    );
  }
  final total = _sumInputs(inputs);
  final t = SoqTransaction();
  for (final u in inputs) {
    // The digest commits to this script, so the network is the address's
    // own and never a constant.
    final script = scriptFor(u.address);
    t.addInput(
      txid: u.txid,
      vout: u.vout,
      value: u.value,
      scriptPubKey: script,
      address: u.address,
    );
  }

  // The fee is measured on the two-output form; when the change is left
  // to the fee, the fee only grows.
  t.addOutput(amount, recipientScript);
  t.addOutput(0, changeScript);
  _checkWeight(t);
  if (feeRate <= 0) {
    throw SwapException(
      SwapErrorKind.txInvalidAmount,
      'fee rate $feeRate shors/vB',
    );
  }
  if (feeRate > limits.maxFeeRateShorsPerVB) {
    throw SwapException(
      SwapErrorKind.txFeeTooHigh,
      'fee rate $feeRate shors/vB exceeds maxFeeRateShorsPerVB '
      '${limits.maxFeeRateShorsPerVB}',
    );
  }
  // For a positive rate and size, the rate is above maxFeeShors ~/ size
  // exactly when the fee is above maxFeeShors.
  final priced = t.vsize() + feeMarginVBytes;
  if (feeRate > limits.maxFeeShors ~/ priced) {
    throw SwapException(
      SwapErrorKind.txFeeTooHigh,
      'fee rate $feeRate shors/vB for $priced vbytes exceeds maxFeeShors '
      '${limits.maxFeeShors}',
    );
  }
  final fee = t.estimateFee(feeRate);
  t.outputs.removeLast();

  final left = total - amount;
  if (fee > left) {
    throw SwapException(
      SwapErrorKind.txInsufficientFunds,
      'inputs $total, amount $amount, fee $fee',
    );
  }
  final change = left - fee;
  // A peer asks softDustLimit more fee for an output below it, so a
  // smaller remainder is left to the fee.
  if (change >= minPaymentValue(changeScript)) {
    t.addOutput(change, changeScript);
  }
  return t;
}

/// checkAmount (tx/builder.go:180): the node's range of a single value.
void _checkAmount(int value, String name) {
  if (value <= 0 || value > maxMoney) {
    throw SwapException(SwapErrorKind.txInvalidAmount, '$name $value');
  }
}

/// sumInputs (tx/builder.go:188-200): the inputs' values, each in range,
/// added with no wrap.
int _sumInputs(List<Utxo> inputs) {
  var total = 0;
  for (final u in inputs) {
    _checkAmount(u.value, 'input ${u.txid}:${u.vout} value');
    if (total > maxMoney - u.value) {
      throw const SwapException(
        SwapErrorKind.txInputOverflow,
        'input values overflow',
      );
    }
    total += u.value;
  }
  return total;
}

/// checkWeight (tx/builder.go:218-224): the transaction as block assembly
/// counts it in the standard lane, four times the virtual size.
void _checkWeight(SoqTransaction t) {
  final weight = 4 * t.vsize();
  if (weight > maxTxLaneWeight) {
    throw SwapException(
      SwapErrorKind.txTooHeavy,
      '$weight in the lane with ${t.inputs.length} inputs and '
      '${t.outputs.length} outputs, bound $maxTxLaneWeight',
    );
  }
}

/// requireSameNetwork (tx/builder.go:1055-1074): the inputs' prefixes are
/// one. What [hrpOf] refuses passes as it is.
void _requireSameNetwork(List<Utxo> inputs) {
  var first = '';
  var firstAddress = '';
  for (final u in inputs) {
    final hrp = hrpOf(u.address);
    if (first.isEmpty) {
      first = hrp;
      firstAddress = u.address;
      continue;
    }
    if (hrp != first) {
      throw SwapException(
        SwapErrorKind.txMixedNetworks,
        'inputs mix networks: $firstAddress is "$first" but ${u.address} '
        'is "$hrp"',
      );
    }
  }
}

/// Signs input [index] of [t] and puts the node's witness in place
/// (tx.Transaction.SignInput): the signature and the hash type byte, then
/// 0x00 and the key.
///
/// The digest is [sigHash] over the input's own script and value, which the
/// input must carry. Refused before the signer is asked: an index out of
/// range ([RangeError]); a hash type other than [sigHashAll]
/// ([SwapErrorKind.txHashType]), the one preimage the package writes; an
/// input with no address ([SwapErrorKind.signer]). What the signer throws,
/// and a signature or key of the wrong length, is [SwapErrorKind.signer].
/// The input is left as it was on every refusal.
void signInput(
  SoqTransaction t,
  int index,
  Signer signer, {
  int hashType = sigHashAll,
}) {
  RangeError.checkValidIndex(index, t.inputs, 'index');
  if (hashType != sigHashAll) {
    throw SwapException(
      SwapErrorKind.txHashType,
      'input $index: hash type 0x${hashType.toRadixString(16)}',
    );
  }
  final address = t.inputs[index].address;
  if (address.isEmpty) {
    throw SwapException(
      SwapErrorKind.signer,
      'input $index has no address to sign for',
    );
  }
  final digest = sigHash(t, index, hashType);
  final Uint8List signature;
  try {
    signature = signer.sign(address, digest);
  } on Object catch (e) {
    throw SwapException(SwapErrorKind.signer, 'sign input $index', cause: e);
  }
  final Uint8List publicKey;
  try {
    publicKey = signer.publicKeyFor(address);
  } on Object catch (e) {
    throw SwapException(
      SwapErrorKind.signer,
      'public key for input $index ($address)',
      cause: e,
    );
  }
  if (signature.length != signatureSize) {
    throw SwapException(
      SwapErrorKind.signer,
      'input $index: signature is ${signature.length} bytes, '
      'want $signatureSize',
    );
  }
  if (publicKey.length != publicKeySize) {
    throw SwapException(
      SwapErrorKind.signer,
      'input $index: public key is ${publicKey.length} bytes, '
      'want $publicKeySize',
    );
  }
  t.inputs[index].witness = [
    Uint8List.fromList([...signature, hashType]),
    Uint8List.fromList([0x00, ...publicKey]),
  ];
}

/// Signs every input with SIGHASH_ALL (tx.Transaction.SignAll), and stops
/// at the first refusal of [signInput].
void signAll(SoqTransaction t, Signer signer) {
  for (var i = 0; i < t.inputs.length; i++) {
    signInput(t, i, signer);
  }
}

/// Checks payment input [index] of [t] as the node's single-key path does
/// (tx.Transaction.VerifyInput): two witness items of the consensus sizes,
/// the key item 0x00 and the key, an output script of OP_1 and 32 bytes
/// whose program is the key's SHA-256, the hash type byte SIGHASH_ALL, and
/// a signature that verifies over the digest recomputed with that byte. It
/// is stricter than the node, which also takes the key without the 0x00.
///
/// Refused: an index out of range ([RangeError]); no witness
/// ([SwapErrorKind.txUnsigned]); another witness shape or output script
/// ([SwapErrorKind.txWitnessForm]); another hash type
/// ([SwapErrorKind.txHashType]); a key that is not the output's
/// ([SwapErrorKind.txWrongKey]); a key whose first byte is 0xff, the node's
/// invalid-key marker ([SwapErrorKind.txWitnessForm] with
/// [SwapErrorKind.invalidPublicKey] inside it), checked here before
/// [verifier] is asked, whatever verifier is passed; what [verifier] throws
/// (the cause of a [SwapErrorKind.txWitnessForm] refusal); and a signature
/// that does not verify ([SwapErrorKind.txSignature]). A spend of the
/// contract is no payment input and is refused with
/// [SwapErrorKind.txWitnessForm].
void verifyInput(SoqTransaction t, int index, Verifier verifier) {
  RangeError.checkValidIndex(index, t.inputs, 'index');
  final input = t.inputs[index];
  final w = input.witness;
  if (w.isEmpty) {
    throw SwapException(SwapErrorKind.txUnsigned, 'input $index');
  }
  if (w.length != 2) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: ${w.length} witness items',
    );
  }
  final signatureItem = w[0];
  final keyItem = w[1];
  if (signatureItem.length != signatureSize + 1) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: signature item is ${signatureItem.length} bytes, '
      'want ${signatureSize + 1}',
    );
  }
  if (keyItem.length != publicKeySize + 1) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: public key item is ${keyItem.length} bytes, '
      'want ${publicKeySize + 1}',
    );
  }
  if (keyItem[0] != 0x00) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: public key item begins with '
      '0x${keyItem[0].toRadixString(16).padLeft(2, '0')}, want 0x00',
    );
  }
  // OP_1 and 32 bytes: the one output form the package signs for, and the
  // form the node routes to its single-key check.
  final script = input.scriptPubKey;
  if (script.length != 34 || script[0] != 0x51 || script[1] != 0x20) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: scriptPubKey is not a witness version 1 32-byte '
      'program',
    );
  }
  final hashType = signatureItem[signatureSize];
  if (hashType != sigHashAll) {
    throw SwapException(
      SwapErrorKind.txHashType,
      'input $index: hash type 0x${hashType.toRadixString(16).padLeft(2, '0')}',
    );
  }
  final publicKey = Uint8List.sublistView(keyItem, 1);
  if (!bytesEqual(sha256Of(publicKey), Uint8List.sublistView(script, 2))) {
    throw SwapException(
      SwapErrorKind.txWrongKey,
      "input $index: the key does not hash to the output's program",
    );
  }
  final digest = sigHash(t, index, hashType);
  // keys.Verify refuses the node's invalid-key marker before it verifies,
  // whatever verifier is passed in here.
  if (publicKey[0] == 0xff) {
    throw SwapException(
      SwapErrorKind.txWitnessForm,
      'input $index: the key is one the node refuses',
      cause: const SwapException(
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
      SwapErrorKind.txWitnessForm,
      'input $index: the verifier refused the key',
      cause: e,
    );
  }
  if (!ok) {
    throw SwapException(
      SwapErrorKind.txSignature,
      'input $index: signature does not verify over the recomputed sighash',
    );
  }
}

/// Runs [verifyInput] on every input and throws the first refusal
/// (tx.Transaction.VerifyAll).
void verifyAll(SoqTransaction t, Verifier verifier) {
  for (var i = 0; i < t.inputs.length; i++) {
    verifyInput(t, i, verifier);
  }
}
