import 'dart:typed_data';

import 'package:hashlib/hashlib.dart' show sha256;

int _nibble(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  return -1;
}

/// The bytes a hex string writes, in either case. An odd length or a
/// character that is no hex digit throws a [FormatException].
Uint8List hexToBytes(String hex) {
  if (hex.length.isOdd) {
    throw FormatException('a hex string has an even number of digits', hex);
  }
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final hi = _nibble(hex.codeUnitAt(2 * i));
    final lo = _nibble(hex.codeUnitAt(2 * i + 1));
    if (hi < 0 || lo < 0) {
      throw FormatException('not a hex digit', hex, 2 * i);
    }
    out[i] = (hi << 4) | lo;
  }
  return out;
}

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
