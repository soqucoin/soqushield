/// The digest a Soqucoin signature is made over: the BIP 143 form, written
/// by the node for every witness input (tx/builder.go:361-445). The script
/// code is the spent output's script for a payment input and the contract's
/// witnessScript for a spend of the contract; a digest over the wrong one is
/// a signature the node refuses. The digest is pinned to the node's by the
/// signed transaction of sighash_node_vector.json.
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'transaction.dart';

/// The digest of input [inputIndex] of [tx] over [scriptCode] with
/// [hashType] (tx.Transaction.ComputeSigHashWithScriptCode): the version,
/// the double SHA-256 of every outpoint, the double SHA-256 of every
/// sequence, this input's outpoint, the script code as its length and
/// bytes, this input's value and sequence, the double SHA-256 of every
/// output, the lock time, the hash type in four bytes; double SHA-256 of
/// that. The preimage is the SIGHASH_ALL form whatever [hashType] is.
Uint8List sigHashWithScriptCode(
  SoqTransaction tx,
  int inputIndex,
  List<int> scriptCode,
  int hashType,
) {
  RangeError.checkValidIndex(inputIndex, tx.inputs, 'inputIndex');
  final input = tx.inputs[inputIndex];
  final outpoints = BytesBuilder(copy: false);
  final sequences = BytesBuilder(copy: false);
  for (final i in tx.inputs) {
    outpoints
      ..add(i.txid)
      ..add(u32le(i.vout));
    sequences.add(u32le(i.sequence));
  }
  final outputs = BytesBuilder(copy: false);
  for (final output in tx.outputs) {
    outputs.add(output.serialized);
  }
  final preimage = BytesBuilder(copy: false)
    ..add(u32le(tx.version))
    ..add(sha256d(outpoints.takeBytes()))
    ..add(sha256d(sequences.takeBytes()))
    ..add(input.txid)
    ..add(u32le(input.vout))
    ..add(compactSize(scriptCode.length))
    ..add(scriptCode)
    ..add(i64le(input.value))
    ..add(u32le(input.sequence))
    ..add(sha256d(outputs.takeBytes()))
    ..add(u32le(tx.lockTime))
    ..add(u32le(hashType));
  return sha256d(preimage.takeBytes());
}

/// The digest of input [inputIndex] over its own spent script, the script
/// code of a payment spend (tx.Transaction.ComputeSigHash).
Uint8List sigHash(SoqTransaction tx, int inputIndex, int hashType) {
  RangeError.checkValidIndex(inputIndex, tx.inputs, 'inputIndex');
  return sigHashWithScriptCode(
    tx,
    inputIndex,
    tx.inputs[inputIndex].scriptPubKey,
    hashType,
  );
}
