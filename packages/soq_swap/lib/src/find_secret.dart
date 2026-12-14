/// The search for the secret: the blocks from a height to the node's tip,
/// read for the spend of the contract's output (htlc.FindSecret,
/// htlc/node.go:820-928).
library;

import 'dart:convert' show jsonDecode;
import 'dart:typed_data';

import 'bytes.dart';
import 'errors.dart';
import 'node.dart';
import 'node_steps.dart';
import 'secret.dart';
import 'v6_template.dart';

/// Reads the blocks from [fromHeight] to the node's tip for the
/// transaction that spends output [vout] of [txid], and returns the secret
/// its witness shows ([secretFromWitness]) with that transaction's id
/// (htlc.FindSecret, htlc/node.go:820-928). The node's mempool is not read.
///
/// The id is 64 hexadecimal digits in either case, as a node takes it
/// ([SwapErrorKind.outpoint] otherwise, before the node is asked), and a
/// spend names it in either case. The secret is accepted by its hash
/// alone, so a node cannot supply a wrong one, and a spend found on a node
/// that is still synchronising is returned.
///
/// The answers that are not a secret:
///
/// - a spend whose witness shows no secret, as a refund's does not:
///   [SwapErrorKind.noSecret], with the spend's id as
///   [SwapException.spender];
/// - a spend the node prints with no witness items:
///   [SwapErrorKind.noWitness], with the spend's id. A node started with
///   -witnessprune discards the witness data of old blocks and prints a
///   claim there as it prints a refund; ask a node that keeps it;
/// - no spend in the range: [SwapErrorKind.noSpend], or
///   [SwapErrorKind.nodeSyncing], which is transient, from a node in
///   initial block download or behind its headers;
/// - a chain reorganised under the read: [SwapErrorKind.tipMoved], which
///   is transient. [SwapErrorKind.noSpend] and [SwapErrorKind.noSecret]
///   are answers for one chain: each block read must name the block read
///   before it, and the last one read, or the one that holds the spend
///   without a secret, must still be at its height when the answer is
///   given;
/// - a block the package cannot read ([SwapErrorKind.nodeReply], see
///   below), and a witness item that is not hex ([SwapErrorKind.nodeReply]
///   with the spend's id).
///
/// What the node throws passes as it is. The node's chain is not compared
/// with a network, as in Go: [SwapErrorKind.noSpend] from a node of
/// another chain says nothing about the party's.
///
/// The block is the JSON text of getblock at verbosity 2, read as Go's
/// encoding/json reads it into the fields the search takes: the keys of an
/// object in the order it holds them, each into the field it names or
/// folds to as Go folds a key (ASCII case, the Kelvin sign for k, the long
/// s for s); a null leaves a string or a number as it was and empties a
/// list, and a block of null is an empty block; an array is read into the
/// list it replaces, element by element, as Go reads one into a slice it
/// reuses; a value of another type, and a vout that is not an integer from
/// 0 to 0xffffffff, are refused. Two differences from Go remain, for text
/// no node prints: a key written twice in one object is read once, with
/// its last value at the place of its first, as dart:convert keeps it; and
/// a vout written `-0` reads as 0, where Go refuses it.
Future<({Uint8List secret, String spender})> findSecret(
  SoqNode node,
  V6Params p,
  String txid,
  int vout,
  int fromHeight,
) async {
  checkOutpointId(txid);
  final info = await node.getBlockchainInfo();
  var below = ''; // the hash of the block read before this one
  for (var height = fromHeight; height <= info.blocks; height++) {
    final hash = await node.getBlockHash(height);
    final raw = await node.getBlock(hash, 2);
    final _Block block;
    try {
      block = _readBlock(raw);
    } on FormatException catch (e) {
      throw SwapException(
        SwapErrorKind.nodeReply,
        'block $height',
        cause: _withoutSource(e),
      );
    }
    var moved = below.isNotEmpty && block.previous != below;
    below = hash;
    for (final t in block.tx.items) {
      for (final input in t.vin.items) {
        if (!equalsIgnoringAsciiCase(input.txid, txid) || input.vout != vout) {
          continue;
        }
        if (input.witness.isEmpty) {
          throw SwapException(
            SwapErrorKind.noWitness,
            '${t.txid} in block $height',
            spender: t.txid,
          );
        }
        final items = <Uint8List>[];
        for (var i = 0; i < input.witness.length; i++) {
          try {
            items.add(hexToBytes(input.witness[i]));
          } on FormatException catch (e) {
            throw SwapException(
              SwapErrorKind.nodeReply,
              'witness item $i of ${t.txid}',
              cause: _withoutSource(e),
              spender: t.txid,
            );
          }
        }
        final SwapException shown;
        try {
          return (secret: secretFromWitness(items, p), spender: t.txid);
        } on SwapException catch (e) {
          shown = e;
        }
        if (!moved) {
          moved = await node.getBlockHash(height) != hash;
        }
        if (moved) {
          throw SwapException(
            SwapErrorKind.tipMoved,
            'block $height was replaced while the blocks were read',
          );
        }
        throw SwapException(
          shown.kind,
          shown.message,
          cause: shown.cause,
          spender: t.txid,
        );
      }
    }
    if (moved) {
      throw SwapException(
        SwapErrorKind.tipMoved,
        'block $height does not name the block read at ${height - 1}',
      );
    }
  }
  if (below.isNotEmpty && await node.getBlockHash(info.blocks) != below) {
    throw SwapException(
      SwapErrorKind.tipMoved,
      'block ${info.blocks} was replaced while the blocks were read',
    );
  }
  if (info.initialSync || info.headers > info.blocks) {
    throw SwapException(
      SwapErrorKind.nodeSyncing,
      'no spend of $txid:$vout up to height ${info.blocks}, and the node has '
      'not read its chain to the end (headers ${info.headers}, '
      'initialblockdownload ${info.initialSync})',
    );
  }
  throw SwapException(
    SwapErrorKind.noSpend,
    '$txid:$vout from height $fromHeight to ${info.blocks}',
  );
}

/// Whether [a] and [b] are the same string with ASCII letters compared
/// without case. Go's strings.EqualFold also folds the Kelvin sign and the
/// long s, which fold to no hexadecimal digit, so for a transaction id
/// checked as hex the two agree.
bool equalsIgnoringAsciiCase(String a, String b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (_upper(a.codeUnitAt(i)) != _upper(b.codeUnitAt(i))) return false;
  }
  return true;
}

int _upper(int c) => c >= 0x61 && c <= 0x7a ? c - 0x20 : c;

/// The refusal of a decoder without the text it read: a block's text holds
/// the witness of every spend in it.
FormatException _withoutSource(FormatException e) =>
    FormatException(e.message, null, e.offset);

/// The fields of a block that the search reads.
final class _Block {
  const _Block(this.previous, this.tx);

  static const zero = _Block('', _Slice.nil);

  final String previous;
  final _Slice<_Tx> tx;
}

final class _Tx {
  const _Tx(this.txid, this.vin);

  static const zero = _Tx('', _Slice.nil);

  final String txid;
  final _Slice<_Vin> vin;
}

final class _Vin {
  const _Vin(this.txid, this.vout, this.witness);

  static const zero = _Vin('', 0, _Slice.nil);

  final String txid;
  final int vout;
  final _Slice<String> witness;
}

/// A Go slice as the decoder leaves it: the elements of its backing array
/// that a decode has written, of which the first [length] are the slice.
/// An array decoded into a slice reuses the elements its backing holds.
final class _Slice<T> {
  const _Slice(this._backing, this.length);

  static const nil = _Slice<Never>([], 0);

  final List<T> _backing;
  final int length;

  T operator [](int i) => _backing[i];

  bool get isEmpty => length == 0;

  Iterable<T> get items => _backing.take(length);
}

/// [raw] read as Go's json.Unmarshal reads it into the struct of
/// htlc/node.go:863-874. Throws a [FormatException].
_Block _readBlock(String raw) {
  final v = jsonDecode(raw);
  if (v == null) return _Block.zero;
  var previous = '';
  _Slice<_Tx> tx = _Slice.nil;
  for (final MapEntry(:key, :value) in _object(v, 'the block').entries) {
    switch (_fieldOf(key, const ['previousblockhash', 'tx'])) {
      case 'previousblockhash':
        previous = _string(previous, value, 'previousblockhash');
      case 'tx':
        tx = _array(tx, value, 'tx', _Tx.zero, _tx);
    }
  }
  return _Block(previous, tx);
}

_Tx _tx(_Tx into, Object? v, String name) {
  if (v == null) return into;
  var txid = into.txid;
  var vin = into.vin;
  for (final MapEntry(:key, :value) in _object(v, name).entries) {
    switch (_fieldOf(key, const ['txid', 'vin'])) {
      case 'txid':
        txid = _string(txid, value, 'txid');
      case 'vin':
        vin = _array(vin, value, 'vin', _Vin.zero, _vin);
    }
  }
  return _Tx(txid, vin);
}

_Vin _vin(_Vin into, Object? v, String name) {
  if (v == null) return into;
  var txid = into.txid;
  var vout = into.vout;
  var witness = into.witness;
  for (final MapEntry(:key, :value) in _object(v, name).entries) {
    switch (_fieldOf(key, const ['txid', 'vout', 'txinwitness'])) {
      case 'txid':
        txid = _string(txid, value, 'txid');
      case 'vout':
        vout = _uint32(vout, value, 'vout');
      case 'txinwitness':
        witness = _array(witness, value, 'txinwitness', '', _string);
    }
  }
  return _Vin(txid, vout, witness);
}

/// The field of [names], lower-case ASCII names that fold apart, that
/// [key] names: the name itself, or a key that folds to it as Go's
/// encoding/json folds a key, ASCII letters in either case and the Kelvin
/// sign (U+212A) and the long s (U+017F), whose fold sets hold k and s. No
/// other character folds to an ASCII letter. Null for a key of no field,
/// which Go skips.
String? _fieldOf(String key, List<String> names) {
  for (final name in names) {
    if (key == name) return name;
  }
  for (final name in names) {
    if (_foldsTo(key, name)) return name;
  }
  return null;
}

bool _foldsTo(String key, String name) {
  final runes = key.runes.toList();
  if (runes.length != name.length) return false;
  for (var i = 0; i < runes.length; i++) {
    final r = runes[i];
    final c = name.codeUnitAt(i);
    if (r == c || r == c - 0x20) continue;
    if (c == 0x6b && r == 0x212a) continue;
    if (c == 0x73 && r == 0x17f) continue;
    return false;
  }
  return true;
}

Map<String, Object?> _object(Object v, String name) {
  if (v is Map<String, Object?>) return v;
  throw _type(v, name);
}

/// A JSON string decoded into [into]: a null leaves it as it was.
String _string(String into, Object? v, String name) {
  if (v == null) return into;
  if (v is String) return v;
  throw _type(v, name);
}

/// A JSON integer from 0 to 0xffffffff, Go's uint32, decoded into [into]:
/// a null leaves it as it was. The decoder gives a double for a number
/// written with a fraction or an exponent, and for an integer beyond an
/// int: Go refuses each of them.
int _uint32(int into, Object? v, String name) {
  if (v == null) return into;
  if (v is int && v >= 0 && v <= 0xffffffff) return v;
  throw _type(v, name);
}

/// A JSON array decoded into the slice [into] as Go decodes one into a
/// slice: a null is the nil slice, an empty array an empty slice of its
/// own, and each element is decoded with [element] into the element the
/// backing array holds at its index, [zero] where it holds none. A shorter
/// array leaves the backing array's later elements in place for a later
/// decode.
_Slice<E> _array<E>(
  _Slice<E> into,
  Object? v,
  String name,
  E zero,
  E Function(E into, Object? v, String name) element,
) {
  if (v == null) return _Slice.nil;
  if (v is! List<Object?>) throw _type(v, name);
  if (v.isEmpty) return _Slice.nil;
  final backing = <E>[...into._backing];
  for (var i = 0; i < v.length; i++) {
    if (i == backing.length) backing.add(zero);
    backing[i] = element(backing[i], v[i], name);
  }
  return _Slice(backing, v.length);
}

FormatException _type(Object v, String name) =>
    FormatException('json: cannot read a ${_kind(v)} as $name');

String _kind(Object v) => switch (v) {
  String() => 'string',
  bool() => 'bool',
  num() => 'number',
  List() => 'array',
  Map() => 'object',
  _ => v.runtimeType.toString(),
};
