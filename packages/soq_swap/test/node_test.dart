// htlc/node_test.go at SDK 23357ba35: the tests of reading a spend. The node
// calls and their tests come with task 6.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/world.dart';

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  test('TestSecretFromWitnessTakesTheItemThatHashesToTheHash', () {
    final claim = w.claim().inputs[0].witness;
    final refund = w.refund().inputs[0].witness;
    expect(
      secretFromWitness(claim, w.p),
      w.preimage,
      reason: "a claim's witness",
    );
    expect(
      secretFromWitness([
        Uint8List.fromList([0x01]),
        w.preimage,
      ], w.p),
      w.preimage,
      reason: 'the secret as the last of two items',
    );
    final long = Uint8List.fromList([...w.preimage, 0x00]);
    final forLong = w.p.copyWith(hash: sha256Of(long));
    final other = Uint8List.fromList(w.preimage);
    other[0] ^= 1;
    final cases = <String, (List<Uint8List>, V6Params)>{
      "a refund's witness": (refund, w.p),
      'no items': (const [], w.p),
      '32 other bytes': ([other], w.p),
      "33 bytes that hash to the contract's hash": ([long], forLong),
      "the secret's first 31 bytes": ([w.preimage.sublist(0, 31)], w.p),
    };
    cases.forEach((name, c) {
      final (items, p) = c;
      expect(
        () => secretFromWitness(items, p),
        throwsKind(SwapErrorKind.noSecret),
        reason: name,
      );
    });
  });
}
