// A key derivation clears the native copy of the secret key before it frees
// the buffer, as the signing call does and as the Dart copies are cleared.
//
// The derivation copies the 2,560-byte secret key out of a native buffer and
// frees that buffer. Each case takes fresh native blocks of the same size
// afterwards and counts the bytes of the key they hold.
//
// Run from the package root with the host library built
// (native/dilithium/build_cli_dylib.sh).

import 'dart:ffi';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:soqushield/crypto/dilithium_ffi_bindings.dart';
import 'package:soqushield/services/key_service.dart';

/// A tenth of the key. A cleared block holds none of the key's non-zero bytes.
const int residueLimit = dilithiumSkBytes ~/ 10;

/// The most non-zero bytes of [secretKey] found at their own offsets in any of
/// [count] fresh native blocks of the key's size. Every block is cleared
/// before it is freed, so one call leaves nothing for the next.
int keyBytesInFreshBlocks(Uint8List secretKey, {int count = 32}) {
  final blocks = <Pointer<Uint8>>[];
  var most = 0;
  for (var n = 0; n < count; n++) {
    final block = malloc.allocate<Uint8>(dilithiumSkBytes);
    blocks.add(block);
    var held = 0;
    for (var i = 0; i < dilithiumSkBytes; i++) {
      if (secretKey[i] != 0 && block[i] == secretKey[i]) held++;
    }
    if (held > most) most = held;
  }
  for (final block in blocks) {
    for (var i = 0; i < dilithiumSkBytes; i++) {
      block[i] = 0;
    }
    malloc.free(block);
  }
  return most;
}

/// Hands out [inner]'s buffers and, as each is freed, records its size and
/// how many of its bytes are not zero.
final class _ReadingAllocator implements Allocator {
  _ReadingAllocator(this.inner);

  final Allocator inner;
  final _sizes = <int, int>{};

  /// (size, bytes that are not zero) of each buffer freed, in order.
  final freed = <(int, int)>[];

  /// Buffers handed out and not yet freed.
  int get live => _sizes.length;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    final p = inner.allocate<T>(byteCount, alignment: alignment);
    _sizes[p.address] = byteCount;
    return p;
  }

  @override
  void free(Pointer<NativeType> pointer) {
    final size = _sizes.remove(pointer.address)!;
    final bytes = pointer.cast<Uint8>().asTypedList(size);
    freed.add((size, bytes.where((b) => b != 0).length));
    inner.free(pointer);
  }
}

void main() {
  final native = DilithiumNative.instance;
  final seed = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));

  test('control: the signing call leaves no copy of the secret key', () {
    final (_, sk) = native.keypairFromSeed(seed);
    keyBytesInFreshBlocks(sk); // clear what the derivation left
    expect(keyBytesInFreshBlocks(sk), lessThan(residueLimit),
        reason: 'the blocks are clear before the signing call');

    native.sign(Uint8List(32), sk);

    expect(keyBytesInFreshBlocks(sk), lessThan(residueLimit));
  });

  test('a key derivation leaves no copy of the secret key in a freed block',
      () {
    final (_, reference) = native.keypairFromSeed(seed);
    keyBytesInFreshBlocks(reference);
    expect(keyBytesInFreshBlocks(reference), lessThan(residueLimit),
        reason: 'the blocks are clear before the derivation');

    final (_, sk) = native.keypairFromSeed(seed);
    sk.fillRange(0, sk.length, 0); // the caller clears its own copy

    expect(keyBytesInFreshBlocks(reference), lessThan(residueLimit),
        reason: 'a fresh native block holds the secret key after the '
            'derivation returned and the caller cleared its copy');
  });

  test('opening a wallet leaves no copy of its secret key in a freed block',
      () async {
    final keys = KeyService();
    final phrase = keys.generateMnemonic();
    final (_, reference) = await keys.deriveNativeKeyPair(phrase);
    keyBytesInFreshBlocks(reference);
    expect(keyBytesInFreshBlocks(reference), lessThan(residueLimit),
        reason: 'the blocks are clear before the wallet is opened');

    // The path of a create, a restore and every open: it derives the key
    // pair for the address and clears the secret key it was handed.
    await keys.deriveFromMnemonic(phrase);

    expect(keyBytesInFreshBlocks(reference), lessThan(residueLimit),
        reason: 'a fresh native block holds the wallet\'s secret key after '
            'the app cleared its own copy');
  });

  // The cases above sample the heap, so a wipe that leaves part of the key can
  // pass them. This one reads every native buffer of key material as it is
  // freed, the secret key's and the seed's, in a derivation, a signing call
  // and the opening of a wallet: each holds only zeros.
  test('every native buffer of key material is all zeros when it is freed',
      () async {
    final before = DilithiumNative.keyAllocator;
    final reader = _ReadingAllocator(before);
    DilithiumNative.keyAllocator = reader;
    addTearDown(() => DilithiumNative.keyAllocator = before);

    final (_, sk) = native.keypairFromSeed(seed);
    expect(reader.freed, [(dilithiumSkBytes, 0), (32, 0)],
        reason: 'the derivation frees its key and seed buffers as zeros');

    reader.freed.clear();
    native.sign(Uint8List(32), sk);
    expect(reader.freed, [(dilithiumSkBytes, 0)],
        reason: 'the signing call frees its key buffer as zeros');

    reader.freed.clear();
    final keys = KeyService();
    await keys.deriveFromMnemonic(keys.generateMnemonic());
    expect(reader.freed, isNotEmpty, reason: 'opening a wallet derives');
    expect(reader.freed.where((f) => f.$2 != 0), isEmpty,
        reason: 'opening a wallet frees every key and seed buffer as zeros');
    expect(reader.live, 0, reason: 'every buffer handed out was freed');
  });
}
