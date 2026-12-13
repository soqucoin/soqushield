/// The signer the app implements (tx.Signer). It holds the keys; the
/// package never sees a private key. It is synchronous, as the Go interface
/// and the app's own signing path are: a credential taken before a build is
/// the caller's step, not the builder's.
library;

import 'dart:typed_data';

abstract interface class Signer {
  /// The raw 1,312-byte public key the signer holds for [address]. Throws
  /// when it holds none; the builders report what it threw as the cause of
  /// a `signer` refusal.
  Uint8List publicKeyFor(String address);

  /// The 2,420-byte ML-DSA-44 signature of [digest] under the key of
  /// [address]. Throws when it cannot sign; the builders report what it
  /// threw as the cause of a `signer` refusal.
  Uint8List sign(String address, Uint8List digest);
}
