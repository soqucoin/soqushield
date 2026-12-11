import 'dart:typed_data';

import 'bytes.dart';
import 'errors.dart';
import 'v6_template.dart';

/// The secret that the witness of a claim shows (htlc.SecretFromWitness):
/// the item of exactly 32 bytes whose SHA-256 is [p]'s hash, wherever it
/// stands among [items]. That comparison is the whole acceptance, so the
/// result is the secret whoever supplied the items. A witness with no such
/// item, as a refund's, is refused with [SwapErrorKind.noSecret].
Uint8List secretFromWitness(List<List<int>> items, V6Params p) {
  for (final item in items) {
    if (item.length == 32 && bytesEqual(sha256Of(item), p.hash)) {
      return Uint8List.fromList(item);
    }
  }
  throw const SwapException(
    SwapErrorKind.noSecret,
    'the witness shows no secret of this contract',
  );
}
