import 'dart:typed_data';

/// Checks an ML-DSA-44 signature. The package holds no cryptography of its
/// own: the app passes its verifier in, and the tests pass the host library.
abstract interface class Verifier {
  /// Whether [signature], the raw 2,420 bytes, is [publicKey]'s signature of
  /// [digest]. The key is the raw 1,312 bytes. A key whose first byte is
  /// 0xff, the node's invalid-key marker, is refused with a
  /// `SwapException` of kind `invalidPublicKey` rather than verified, as the
  /// SDK's keys.Verify refuses it.
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature);
}
