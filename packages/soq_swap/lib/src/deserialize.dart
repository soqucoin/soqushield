/// A transaction read back from the bytes the package writes
/// (tx/deserialize.go): a record of a signed transaction, or a waiting
/// spend a node prints, becomes a [SoqTransaction] again.
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'errors.dart';
import 'transaction.dart';

/// Reads a transaction in the form [SoqTransaction.serialize] writes, and
/// only in it (tx.Deserialize): empty input scripts, the witness marker and
/// flag exactly when an input carries a witness, the shortest form of every
/// count and length, and no byte after the lock time. What it returns
/// serializes to the same bytes.
///
/// A transaction with no inputs is refused: its input count reads as the
/// witness marker, as it does at the node. A count or a length larger than
/// the bytes left is refused where it is read. Every refusal is
/// [SwapErrorKind.txMalformed], a list holding a value outside 0 to 255
/// included.
///
/// A refusal names the field or the form it refuses, and no figure read
/// from the bytes or counted from them, which Go's texts hold: the bytes of
/// a claim hold its secret, and a size misread from them, or the bytes left
/// after it, would carry some of it into the text. Which refusal is given
/// still follows the bytes read.
///
/// The bytes do not carry what an input spends, so each input's value is 0
/// and its script and address are empty. A caller that verifies or signs
/// the transaction sets them from the outputs spent.
SoqTransaction deserializeTransaction(List<int> bytes) {
  final r = _Reader(_bytes(bytes));
  final t = SoqTransaction(version: r.u32());
  var witness = false;
  if (r.left >= 2 && r.peek(0) == witnessMarker) {
    if (r.peek(1) != witnessFlag) {
      throw const SwapException(
        SwapErrorKind.txMalformed,
        'a witness flag other than 0x01',
      );
    }
    r.skip(2);
    witness = true;
  }
  var n = r.count();
  if (n == 0 && r.error == null) r.fail('no inputs');
  for (var i = 0; i < n && r.error == null; i++) {
    final txid = r.take(32);
    final vout = r.u32();
    final script = r.count();
    if (script != 0 && r.error == null) {
      r.fail('an input has a script');
    }
    final sequence = r.u32();
    t.inputs.add(TxInput(txid: txid, vout: vout, sequence: sequence));
  }
  n = r.count();
  for (var i = 0; i < n && r.error == null; i++) {
    final value = ByteData.sublistView(r.take(8)).getInt64(0, Endian.little);
    final script = r.take(r.count());
    t.outputs.add(TxOutput(value: value, scriptPubKey: script));
  }
  if (witness) {
    var carried = false;
    for (final input in t.inputs) {
      final items = r.count();
      for (var j = 0; j < items && r.error == null; j++) {
        input.witness.add(Uint8List.fromList(r.take(r.count())));
      }
      carried = carried || items > 0;
    }
    if (!carried && r.error == null) {
      r.fail('the witness marker with no witness');
    }
  }
  t.lockTime = r.u32();
  final error = r.error;
  if (error != null) throw error;
  if (r.left != 0) {
    throw const SwapException(
      SwapErrorKind.txMalformed,
      'bytes after the lock time',
    );
  }
  return t;
}

/// [deserializeTransaction] of hexadecimal digits, in either case
/// (tx.DeserializeHex, tx/deserialize.go:83-89). Digits that are not hex are
/// [SwapErrorKind.txMalformed] with the decoder's refusal as the cause: its
/// message and, for a character that is not a hex digit, the offset of the
/// pair that holds the first one. Neither holds a digit of [hex], which for
/// a claim holds the secret.
SoqTransaction deserializeTransactionHex(String hex) {
  final Uint8List bytes;
  try {
    bytes = hexToBytes(hex);
  } on FormatException catch (e) {
    throw SwapException(
      SwapErrorKind.txMalformed,
      'not hexadecimal digits',
      cause: withoutSource(e),
    );
  }
  return deserializeTransaction(bytes);
}

/// [bytes] as its own bytes, refused when it holds a value outside 0 to
/// 255, which no serialization holds.
Uint8List _bytes(List<int> bytes) {
  if (bytes is Uint8List) return Uint8List.fromList(bytes);
  for (final b in bytes) {
    if (b < 0 || b > 0xff) {
      throw const SwapException(
        SwapErrorKind.txMalformed,
        'a value outside 0 to 255',
      );
    }
  }
  return Uint8List.fromList(bytes);
}

/// Takes bytes from the front and keeps the first refusal (tx/deserialize.go
/// :91-154). After a refusal every read gives zeros and consumes nothing.
final class _Reader {
  _Reader(this._b);

  final Uint8List _b;
  int _at = 0;
  SwapException? error;

  int get left => _b.length - _at;

  int peek(int i) => _b[_at + i];

  void skip(int n) => _at += n;

  void fail(String message) {
    error ??= SwapException(SwapErrorKind.txMalformed, message);
  }

  /// The next [n] bytes. [n] is a fixed field's size or a count that
  /// [count] held to the bytes left.
  Uint8List take(int n) {
    if (error != null) return Uint8List(n < 0 ? 0 : n);
    if (n < 0 || n > left) {
      fail('a field that passes the end of the bytes');
      return Uint8List(n < 0 ? 0 : n);
    }
    final out = Uint8List.sublistView(_b, _at, _at + n);
    _at += n;
    return out;
  }

  int u32() => ByteData.sublistView(take(4)).getUint32(0, Endian.little);

  /// A compact size in its shortest form, refused when it is larger than
  /// the bytes left: a count of items or bytes that can never be met. A
  /// nine-byte value of 2^63 or more reads as a negative int and is larger
  /// than the bytes left. 0 after a refusal (tx/deserialize.go:114-148).
  int count() {
    final first = take(1)[0];
    final int v;
    switch (first) {
      case 0xfd:
        v = ByteData.sublistView(take(2)).getUint16(0, Endian.little);
        if (v < 0xfd) fail('a compact size in three bytes below 0xfd');
      case 0xfe:
        v = ByteData.sublistView(take(4)).getUint32(0, Endian.little);
        if (v <= 0xffff) fail('a compact size in five bytes below 0x10000');
      case 0xff:
        v = ByteData.sublistView(take(8)).getUint64(0, Endian.little);
        if (v >= 0 && v <= 0xffffffff) {
          fail('a compact size in nine bytes below 2^32');
        }
      default:
        v = first;
    }
    if (error == null && (v < 0 || v > left)) {
      fail('a count larger than the bytes left');
    }
    return error != null ? 0 : v;
  }
}
