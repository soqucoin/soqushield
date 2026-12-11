// The host ML-DSA-44 (FIPS 204) library, for the tests only. It is the
// node's own C (native/dilithium at the repository root, the sources the
// app ships), built by native/dilithium/build_cli_dylib.sh, and the test job
// builds it before the package's tests run. The binding lives under test/
// so that lib/ stays pure Dart: the package itself holds no key and signs
// nothing.
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart' show publicKeySize, signatureSize;

/// The ML-DSA-44 secret key.
const int secretKeySize = 2560;

typedef _KeypairFromSeedC =
    Int32 Function(
      Pointer<Uint8> pk,
      Pointer<Uint8> sk,
      Pointer<Uint8> seed,
      Int32 seedLen,
    );
typedef _KeypairFromSeedDart =
    int Function(
      Pointer<Uint8> pk,
      Pointer<Uint8> sk,
      Pointer<Uint8> seed,
      int seedLen,
    );
typedef _SignC =
    Int32 Function(
      Pointer<Uint8> sig,
      Pointer<Size> siglen,
      Pointer<Uint8> msg,
      Size msglen,
      Pointer<Uint8> sk,
    );
typedef _SignDart =
    int Function(
      Pointer<Uint8> sig,
      Pointer<Size> siglen,
      Pointer<Uint8> msg,
      int msglen,
      Pointer<Uint8> sk,
    );
typedef _VerifyC =
    Int32 Function(
      Pointer<Uint8> sig,
      Size siglen,
      Pointer<Uint8> msg,
      Size msglen,
      Pointer<Uint8> pk,
    );
typedef _VerifyDart =
    int Function(
      Pointer<Uint8> sig,
      int siglen,
      Pointer<Uint8> msg,
      int msglen,
      Pointer<Uint8> pk,
    );
typedef _MallocC = Pointer<Void> Function(Size size);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeC = Void Function(Pointer<Void> pointer);
typedef _FreeDart = void Function(Pointer<Void> pointer);

/// The path of the host library: `SOQ_DILITHIUM_LIB`, or the build under
/// native/dilithium at the repository root, found from the package itself.
Future<String> hostLibraryPath() async {
  final fromEnv = Platform.environment['SOQ_DILITHIUM_LIB'];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  final roots = <String>[];
  try {
    final lib = await Isolate.resolvePackageUri(
      Uri.parse('package:soq_swap/soq_swap.dart'),
    );
    if (lib != null) {
      roots.add(File.fromUri(lib).parent.parent.parent.parent.path);
    }
  } on UnsupportedError {
    // Found from the working directory below.
  }
  roots.addAll([Directory.current.path, '${Directory.current.path}/../..']);
  for (final root in roots) {
    for (final name in ['libdilithium_soq.dylib', 'libdilithium_soq.so']) {
      final path = '$root/native/dilithium/$name';
      if (File(path).existsSync()) return path;
    }
  }
  throw StateError(
    'the host ML-DSA-44 library is not built: run '
    '`sh native/dilithium/build_cli_dylib.sh` at the repository root, '
    'or name the library in SOQ_DILITHIUM_LIB',
  );
}

/// ML-DSA-44 through the host library: keys from a seed, signing and
/// verifying, with the node's calling convention (an empty context).
final class HostMlDsa44 {
  HostMlDsa44._(
    this._keypairFromSeed,
    this._sign,
    this._verify,
    this._malloc,
    this._free,
  );

  final _KeypairFromSeedDart _keypairFromSeed;
  final _SignDart _sign;
  final _VerifyDart _verify;
  final _MallocDart _malloc;
  final _FreeDart _free;

  static Future<HostMlDsa44>? _loading;

  /// The library, opened once per isolate.
  static Future<HostMlDsa44> load() => _loading ??= _open();

  static Future<HostMlDsa44> _open() async {
    final lib = DynamicLibrary.open(await hostLibraryPath());
    final process = DynamicLibrary.process();
    return HostMlDsa44._(
      lib.lookupFunction<_KeypairFromSeedC, _KeypairFromSeedDart>(
        'soq_dilithium_keypair_from_seed',
      ),
      lib.lookupFunction<_SignC, _SignDart>('soq_dilithium_sign'),
      lib.lookupFunction<_VerifyC, _VerifyDart>('soq_dilithium_verify'),
      process.lookupFunction<_MallocC, _MallocDart>('malloc'),
      process.lookupFunction<_FreeC, _FreeDart>('free'),
    );
  }

  Pointer<Uint8> _bytes(int size, [List<int>? from]) {
    final p = _malloc(size);
    if (p == nullptr) throw StateError('malloc failed for $size bytes');
    final bytes = p.cast<Uint8>();
    if (from != null) bytes.asTypedList(size).setAll(0, from);
    return bytes;
  }

  /// The key pair of a 32-byte seed: the raw 1,312-byte public key and the
  /// 2,560-byte secret key.
  (Uint8List publicKey, Uint8List secretKey) keypairFromSeed(List<int> seed) {
    if (seed.length != 32) {
      throw ArgumentError.value(seed.length, 'seed', 'must be 32 bytes');
    }
    final pk = _bytes(publicKeySize);
    final sk = _bytes(secretKeySize);
    final s = _bytes(32, seed);
    try {
      final rc = _keypairFromSeed(pk, sk, s, 32);
      if (rc != 0) {
        throw StateError('soq_dilithium_keypair_from_seed returned $rc');
      }
      return (
        Uint8List.fromList(pk.asTypedList(publicKeySize)),
        Uint8List.fromList(sk.asTypedList(secretKeySize)),
      );
    } finally {
      _free(pk.cast());
      _free(sk.cast());
      _free(s.cast());
    }
  }

  /// The 2,420-byte signature of [message] under [secretKey].
  Uint8List sign(List<int> secretKey, List<int> message) {
    if (secretKey.length != secretKeySize) {
      throw ArgumentError.value(
        secretKey.length,
        'secretKey',
        'must be $secretKeySize bytes',
      );
    }
    final sig = _bytes(signatureSize);
    final len = _malloc(sizeOf<Size>()).cast<Size>();
    final msg = _bytes(message.length, message);
    final sk = _bytes(secretKeySize, secretKey);
    try {
      final rc = _sign(sig, len, msg, message.length, sk);
      if (rc != 0) throw StateError('soq_dilithium_sign returned $rc');
      if (len.value != signatureSize) {
        throw StateError('a signature of ${len.value} bytes');
      }
      return Uint8List.fromList(sig.asTypedList(signatureSize));
    } finally {
      _free(sig.cast());
      _free(len.cast());
      _free(msg.cast());
      _free(sk.cast());
    }
  }

  /// Whether [signature] is [publicKey]'s signature of [message]. The key is
  /// the raw 1,312 bytes and the signature the raw 2,420.
  bool verify(List<int> publicKey, List<int> message, List<int> signature) {
    if (publicKey.length != publicKeySize) {
      throw ArgumentError.value(
        publicKey.length,
        'publicKey',
        'must be $publicKeySize bytes',
      );
    }
    final sig = _bytes(signature.length, signature);
    final msg = _bytes(message.length, message);
    final pk = _bytes(publicKeySize, publicKey);
    try {
      return _verify(sig, signature.length, msg, message.length, pk) == 0;
    } finally {
      _free(sig.cast());
      _free(msg.cast());
      _free(pk.cast());
    }
  }
}
