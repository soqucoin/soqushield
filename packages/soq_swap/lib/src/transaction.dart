/// A Soqucoin transaction as package tx of the SDK models and writes it
/// (tx/builder.go:242-275, 448-560): a version, inputs, outputs and a lock
/// time; the witness form with the marker and flag when an input carries a
/// witness; the form without a witness, whose double SHA-256 is the
/// transaction id.
///
/// An output serializes as its 8-byte value and its script, with no other
/// byte: the node's CTxOut carries no visibility or asset field. The
/// serialization is pinned to the node's bytes by the mined spends of
/// regtest_spends.json and the signed transaction of
/// sighash_node_vector.json.
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'fees.dart';
import 'sizes.dart';

/// The version every transaction of the package carries (tx.TxVersion).
const int txVersion = 2;

/// The sequence of a payment input: no replacement signal and no relative
/// lock (tx.DefaultSequence).
const int defaultSequence = 0xffffffff;

/// SIGHASH_ALL, the one hash type the package signs and accepts
/// (tx.SigHashAll).
const int sigHashAll = 0x01;

/// The witness marker and flag (BIP 144).
const int witnessMarker = 0x00;
const int witnessFlag = 0x01;

/// One input (tx.TxInput). The transaction id is kept in internal byte
/// order, the reverse of the hex a node shows, and the index is held to
/// 32 bits, as Go's uint32 is. The value, the spent output's
/// script and the address are not serialized: the value and the script go
/// into the digest, and the address selects a key in a signer.
final class TxInput {
  TxInput({
    required List<int> txid,
    required int vout,
    this.sequence = defaultSequence,
    this.value = 0,
    List<int>? scriptPubKey,
    List<List<int>>? witness,
    this.address = '',
  }) : txid = _txid(txid),
       vout = _vout(vout),
       scriptPubKey = Uint8List.fromList(scriptPubKey ?? const []),
       witness = [
         for (final item in witness ?? const <List<int>>[])
           Uint8List.fromList(item),
       ];

  /// The index is a uint32 in Go and four bytes on the wire. A larger or
  /// a negative one would be written as its low 32 bits and name another
  /// output than the caller's.
  static int _vout(int vout) {
    if (vout < 0 || vout > 0xffffffff) {
      throw ArgumentError.value(vout, 'vout', 'is not a 32-bit index');
    }
    return vout;
  }

  static Uint8List _txid(List<int> txid) {
    if (txid.length != 32) {
      throw ArgumentError.value(txid.length, 'txid', 'is not 32 bytes');
    }
    return Uint8List.fromList(txid);
  }

  /// The spent output's transaction id, 32 bytes in internal order.
  final Uint8List txid;

  /// The spent output's index, checked once in the constructor and fixed
  /// from then on.
  final int vout;

  /// The sequence number.
  int sequence;

  /// The spent output's value in shors.
  int value;

  /// The spent output's script: the script code of a payment spend.
  Uint8List scriptPubKey;

  /// The witness items, the first deepest on the stack.
  List<Uint8List> witness;

  /// The address the spent output pays.
  String address;

  /// A copy that shares no bytes with this input.
  TxInput clone() => TxInput(
    txid: txid,
    vout: vout,
    sequence: sequence,
    value: value,
    scriptPubKey: scriptPubKey,
    witness: witness,
    address: address,
  );
}

/// One output (tx.TxOutput): a value in shors and a script.
final class TxOutput {
  TxOutput({required this.value, required List<int> scriptPubKey})
    : scriptPubKey = Uint8List.fromList(scriptPubKey);

  int value;
  Uint8List scriptPubKey;

  /// The output as the node writes it: the value in eight little-endian
  /// bytes, the script's length as a compact size, the script.
  Uint8List get serialized =>
      (BytesBuilder(copy: false)
            ..add(i64le(value))
            ..add(compactSize(scriptPubKey.length))
            ..add(scriptPubKey))
          .takeBytes();

  /// A copy that shares no bytes with this output.
  TxOutput clone() => TxOutput(value: value, scriptPubKey: scriptPubKey);
}

/// A transaction (tx.Transaction).
final class SoqTransaction {
  SoqTransaction({
    this.version = txVersion,
    this.lockTime = 0,
    List<TxInput>? inputs,
    List<TxOutput>? outputs,
  }) : inputs = inputs ?? [],
       outputs = outputs ?? [];

  int version;
  int lockTime;
  final List<TxInput> inputs;
  final List<TxOutput> outputs;

  /// Adds the input that spends output [vout] of the transaction a node
  /// shows as [txid], with the sequence [defaultSequence]
  /// (tx.Transaction.AddInput): the id is reversed into internal order.
  /// [value] and [scriptPubKey] are the spent output's, for the digest.
  TxInput addInput({
    required String txid,
    required int vout,
    required int value,
    required List<int> scriptPubKey,
    String address = '',
  }) {
    final shown = hexToBytes(txid);
    if (shown.length != 32) {
      throw ArgumentError.value(txid, 'txid', 'is ${shown.length} bytes');
    }
    final input = TxInput(
      txid: shown.reversed.toList(),
      vout: vout,
      value: value,
      scriptPubKey: scriptPubKey,
      address: address,
    );
    inputs.add(input);
    return input;
  }

  /// Adds an output of [value] shors to [scriptPubKey]
  /// (tx.Transaction.AddOutput).
  TxOutput addOutput(int value, List<int> scriptPubKey) {
    final output = TxOutput(value: value, scriptPubKey: scriptPubKey);
    outputs.add(output);
    return output;
  }

  /// Whether an input carries a witness, which puts the marker and flag and
  /// the witness of every input into [serialize].
  bool get hasWitness => inputs.any((input) => input.witness.isNotEmpty);

  void _writeBody(BytesBuilder b) {
    b.add(compactSize(inputs.length));
    for (final input in inputs) {
      b
        ..add(input.txid)
        ..add(u32le(input.vout))
        ..addByte(0) // the input script is always empty
        ..add(u32le(input.sequence));
    }
    b.add(compactSize(outputs.length));
    for (final output in outputs) {
      b.add(output.serialized);
    }
  }

  /// The transaction with its witness (tx.Transaction.Serialize): the
  /// version; the marker and flag when an input carries a witness; the
  /// inputs, each its outpoint, an empty script and its sequence; the
  /// outputs; then, when an input carries a witness, each input's items as a
  /// count and each item as its length and bytes; the lock time.
  Uint8List serialize() {
    final witness = hasWitness;
    final b = BytesBuilder(copy: false)..add(u32le(version));
    if (witness) {
      b
        ..addByte(witnessMarker)
        ..addByte(witnessFlag);
    }
    _writeBody(b);
    if (witness) {
      for (final input in inputs) {
        b.add(compactSize(input.witness.length));
        for (final item in input.witness) {
          b
            ..add(compactSize(item.length))
            ..add(item);
        }
      }
    }
    b.add(u32le(lockTime));
    return b.takeBytes();
  }

  /// [serialize] as lower-case hex.
  String serializeHex() => bytesToHex(serialize());

  /// The form without a witness, over which the transaction id is computed.
  Uint8List serializeNoWitness() {
    final b = BytesBuilder(copy: false)..add(u32le(version));
    _writeBody(b);
    b.add(u32le(lockTime));
    return b.takeBytes();
  }

  /// The transaction id as a node shows it: the double SHA-256 of
  /// [serializeNoWitness], reversed into display order, in hex.
  String txid() => bytesToHex(sha256d(serializeNoWitness()).reversed.toList());

  /// The weight in weight units, measured on the serialized form: three
  /// times the form without a witness plus the full form (BIP 141;
  /// tx.Transaction.EstimateWeight). An input that carries a witness is
  /// measured as it stands. An input with none is counted with the two-item
  /// witness of a payment spend, a 2,421-byte signature item and a
  /// 1,313-byte key item, so a payment's estimate before signing equals its
  /// measurement after. A spend of the contract sets a witness of the final
  /// item sizes before it measures.
  int estimateWeight() {
    final base = serializeNoWitness().length;
    var witness = 2; // the marker and the flag
    for (final input in inputs) {
      if (input.witness.isNotEmpty) {
        witness += compactSize(input.witness.length).length;
        for (final item in input.witness) {
          witness += _itemBytes(item.length);
        }
        continue;
      }
      witness +=
          1 + _itemBytes(signatureSize + 1) + _itemBytes(publicKeySize + 1);
    }
    return base * 4 + witness;
  }

  static int _itemBytes(int length) => compactSize(length).length + length;

  /// The virtual size: the weight divided by four, rounded up, as the node
  /// sizes a transaction for its fee (tx.Transaction.VSize).
  int vsize() => (estimateWeight() + 3) ~/ 4;

  /// The fee at [feeRate] shors a virtual byte: the virtual size and
  /// [feeMarginVBytes], times the rate (tx.Transaction.EstimateFee).
  int estimateFee(int feeRate) => (vsize() + feeMarginVBytes) * feeRate;

  /// A copy that shares no bytes or lists with this transaction.
  SoqTransaction clone() => SoqTransaction(
    version: version,
    lockTime: lockTime,
    inputs: [for (final input in inputs) input.clone()],
    outputs: [for (final output in outputs) output.clone()],
  );
}
