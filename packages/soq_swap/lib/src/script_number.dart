import 'dart:typed_data';

/// A non-negative number as the node's script number (src/script/script.h,
/// CScriptNum): little-endian, no leading zero bytes, and one more zero byte
/// when the top bit of the last byte is set, because that bit is the sign.
/// 128 is `80 00`; zero is no byte at all.
///
/// The template writes a lock height this way as a data push, at every
/// value, 1 to 16 included. Without the added byte the node reads another
/// number: when only the top bit is set (128, 32,768, 8,388,608) it reads
/// zero, and otherwise a negative number, and the refund fails.
Uint8List scriptNumber(int value) {
  if (value < 0) {
    throw ArgumentError.value(value, 'value', 'must not be negative');
  }
  final n = <int>[];
  for (var v = value; v > 0; v >>= 8) {
    n.add(v & 0xff);
  }
  if (n.isNotEmpty && n.last & 0x80 != 0) {
    n.add(0x00);
  }
  return Uint8List.fromList(n);
}
