import 'dart:typed_data';

import 'package:hashlib/hashlib.dart' show sha256;

int _nibble(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  return -1;
}

/// The bytes a hex string writes, in either case. An odd length or a
/// character that is no hex digit throws a [FormatException], with the
/// offset of the pair that holds the first such character. The refusal
/// keeps no source and prints no digit of [hex], as Go's encoding/hex
/// errors print none: a hex string here may be a secret or the bytes of a
/// claim.
Uint8List hexToBytes(String hex) {
  if (hex.length.isOdd) {
    throw const FormatException('a hex string has an even number of digits');
  }
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final hi = _nibble(hex.codeUnitAt(2 * i));
    final lo = _nibble(hex.codeUnitAt(2 * i + 1));
    if (hi < 0 || lo < 0) {
      throw FormatException('not a hex digit', null, 2 * i);
    }
    out[i] = (hi << 4) | lo;
  }
  return out;
}

/// [e] without the text it read: its message and its offset. A decoder's
/// refusal enters the chain of a SwapException through this, since the
/// text it read may hold a witness, and a claim's witness holds the
/// secret.
FormatException withoutSource(FormatException e) =>
    FormatException(e.message, null, e.offset);

const String _hexDigits = '0123456789abcdef';

/// The lower-case hex of [bytes].
String bytesToHex(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb
      ..writeCharCode(_hexDigits.codeUnitAt((b >> 4) & 0xf))
      ..writeCharCode(_hexDigits.codeUnitAt(b & 0xf));
  }
  return sb.toString();
}

/// Whether [a] and [b] hold the same bytes.
bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The SHA-256 of [data].
Uint8List sha256Of(List<int> data) => sha256.convert(data).bytes;

/// The SHA-256 of the SHA-256 of [data], the hash of a transaction id and
/// of a sighash preimage.
Uint8List sha256d(List<int> data) => sha256Of(sha256Of(data));

/// The low 32 bits of [value] as four little-endian bytes.
Uint8List u32le(int value) =>
    Uint8List(4)
      ..buffer.asByteData().setUint32(0, value & 0xffffffff, Endian.little);

/// [value] as eight little-endian bytes, two's complement.
Uint8List i64le(int value) =>
    Uint8List(8)..buffer.asByteData().setInt64(0, value, Endian.little);

/// The compact size of [value] (tx/builder.go:614-630): one byte below 0xfd,
/// else 0xfd, 0xfe or 0xff and the value in two, four or eight little-endian
/// bytes, the shortest form that holds it.
Uint8List compactSize(int value) {
  if (value < 0) throw ArgumentError.value(value, 'value', 'is negative');
  if (value < 0xfd) return Uint8List.fromList([value]);
  if (value <= 0xffff) {
    return Uint8List.fromList([0xfd, value & 0xff, value >> 8]);
  }
  if (value <= 0xffffffff) {
    return Uint8List(5)
      ..[0] = 0xfe
      ..buffer.asByteData().setUint32(1, value, Endian.little);
  }
  return Uint8List(9)
    ..[0] = 0xff
    ..buffer.asByteData().setUint64(1, value, Endian.little);
}
