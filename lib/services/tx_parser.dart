import 'dart:typed_data';
import 'package:convert/convert.dart';
import 'package:hashlib/hashlib.dart';

/// One parsed input: which previous output it spends.
class ParsedTxIn {
  final String prevTxid; // display order (big-endian hex)
  final int prevVout;
  const ParsedTxIn(this.prevTxid, this.prevVout);
}

/// One parsed output: value and locking script.
class ParsedTxOut {
  final int valueSat;
  final Uint8List scriptPubKey;
  const ParsedTxOut(this.valueSat, this.scriptPubKey);
}

class ParsedTx {
  final List<ParsedTxIn> inputs;
  final List<ParsedTxOut> outputs;

  /// The txid (display order): sha256d of the serialization without the
  /// witness, the node's `CTransaction::ComputeHash`.
  final String txid;
  const ParsedTx(this.inputs, this.outputs, this.txid);
}

/// Minimal Soqucoin transaction parser — the reverse of TxBuilder's
/// serialization (v2, optional segwit marker/flag, byte-less Phase-4 CTxOut).
/// Reads input prevouts, outputs and the txid. Witness items are skipped, not
/// decoded; the whole serialization must be read, to the last byte of the
/// lock time, or the parse throws.
class TxParser {
  static ParsedTx parse(String rawHex) {
    final b = Uint8List.fromList(hex.decode(rawHex));
    var o = 0;

    int u32() {
      final v = b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
      o += 4;
      return v;
    }

    int u64() {
      var v = 0;
      for (var i = 7; i >= 0; i--) {
        v = (v << 8) | b[o + i];
      }
      o += 8;
      return v;
    }

    int varint() {
      final first = b[o++];
      if (first < 0xfd) return first;
      if (first == 0xfd) {
        final v = b[o] | (b[o + 1] << 8);
        o += 2;
        return v;
      }
      if (first == 0xfe) return u32();
      final v = u64();
      // Above 2^63 the int wraps negative and would move the cursor back.
      if (v < 0) throw const FormatException('length out of range');
      return v;
    }

    u32(); // version

    // Segwit marker (0x00) + flag (non-zero): a legacy tx can't have zero
    // inputs, so byte[4] == 0 unambiguously means "marker". The node knows
    // one flag, 0x01 (witness); any other is refused, as the node refuses it.
    var segwit = false;
    if (b[o] == 0x00 && b[o + 1] != 0x00) {
      if (b[o + 1] != 0x01) {
        throw const FormatException('unknown transaction flag');
      }
      segwit = true;
      o += 2;
    }
    final bodyStart = o;

    final nIn = varint();
    final inputs = <ParsedTxIn>[];
    for (var i = 0; i < nIn; i++) {
      final txidBytes = b.sublist(o, o + 32).reversed.toList();
      o += 32;
      final vout = u32();
      final scriptLen = varint();
      o += scriptLen; // scriptSig — not needed
      u32(); // sequence
      inputs.add(ParsedTxIn(hex.encode(txidBytes), vout));
    }

    final nOut = varint();
    final outputs = <ParsedTxOut>[];
    for (var i = 0; i < nOut; i++) {
      final value = u64();
      final scriptLen = varint();
      outputs.add(ParsedTxOut(value, b.sublist(o, o + scriptLen)));
      o += scriptLen;
    }
    final bodyEnd = o;

    if (segwit) {
      for (var i = 0; i < nIn; i++) {
        final items = varint();
        for (var j = 0; j < items; j++) {
          final itemLen = varint(); // read first: it moves the cursor
          o += itemLen;
        }
      }
    }
    u32(); // lock time
    if (o != b.length) {
      throw const FormatException('transaction length does not match');
    }

    final stripped = BytesBuilder(copy: false)
      ..add(Uint8List.sublistView(b, 0, 4))
      ..add(Uint8List.sublistView(b, bodyStart, bodyEnd))
      ..add(Uint8List.sublistView(b, o - 4, o));
    final hash = sha256.convert(sha256.convert(stripped.toBytes()).bytes);
    return ParsedTx(
        inputs, outputs, hex.encode(hash.bytes.reversed.toList()));
  }
}
