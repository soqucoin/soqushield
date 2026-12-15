// htlc/relayed_form_test.go at SDK 6f003755e, and the sizes
// integration/relay_largest_swap_form_test.go pins against a node.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/world.dart';

/// relayedLastItemSizes: the lengths a node's relay rule takes for the last
/// witness item of a spend of the contract: 80 bytes or less, or exactly
/// the length of a public key or of a signature, each with or without its
/// one extra byte (soqucoin src/policy/policy.cpp:334-342 and
/// src/policy/policy.h:83-87 at 90c5a545e). Consensus asks only that the
/// item is not empty and begins 0x00.
const relayedLastItemSizes = [1, 80, 1312, 1313, 2420, 2421];

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  // The last witness item of a spend can take any of the lengths above
  // while the transaction id and the signature stay the same, so the same
  // transaction can reach a node with any of them in that place. The key
  // item can change length too: the node takes it as the raw 1,312-byte key
  // or as 0x00 and the key, 1,313 bytes, and hashes the key without the
  // byte (src/script/interpreter.cpp, OP_CHECKDILITHIUMKEYHASH). A node
  // keeps the copy it received first, and a block producer with default
  // settings takes a transaction only when its fee covers
  // recommendedFeeRate for the virtual size of that copy.
  //
  // A claim or a refund therefore pays the rate it was built at for every
  // form a node relays, at every lock height: the script holds the lock
  // height in one to four bytes, and the claim's largest form crosses a
  // virtual byte at 32,768.
  test('TestSpendAtTheRecommendedRatePaysItForEveryRelayedLastItem', () {
    for (final lock in [w.p.lockHeight, 32767, 32768, maxLockHeight]) {
      final p = w.p.copyWith(lockHeight: lock);
      for (final rate in [1, recommendedFeeRate, 3001]) {
        final claim = buildClaim(
          params: p,
          funded: w.funded,
          preimage: w.preimage,
          payToAddress: w.payee.address,
          feeRateShorsPerVB: rate,
          signer: w.signer,
          signerAddress: w.payee.address,
          verifier: w.verifier,
        );
        final refund = buildRefund(
          params: p,
          funded: w.funded,
          payToAddress: w.payer.address,
          feeRateShorsPerVB: rate,
          signer: w.signer,
          signerAddress: w.payer.address,
          verifier: w.verifier,
        );
        for (final (name, tr) in [('claim', claim), ('refund', refund)]) {
          final fee = testFundedValue - tr.outputs[0].value;
          final key = tr.inputs[0].witness[1];
          for (final keyItem in [
            key,
            Uint8List.fromList([0x00, ...key]),
          ]) {
            for (final size in relayedLastItemSizes) {
              final relayed = tr.clone();
              final items = relayed.inputs[0].witness;
              items[1] = keyItem;
              items[items.length - 1] = Uint8List(size); // begins 0x00
              expect(
                relayed.txid(),
                tr.txid(),
                reason:
                    '$name: the key item or the last witness item changed '
                    'the transaction id',
              );
              final floor = relayed.vsize() * rate;
              expect(
                fee,
                greaterThanOrEqualTo(floor),
                reason:
                    '$name at lock height $lock with a key item of '
                    '${keyItem.length} bytes and a last witness item of '
                    '$size bytes: ${relayed.vsize()} virtual bytes need '
                    '$floor shors at $rate a virtual byte',
              );
            }
          }
        }
      }
    }
  });

  // The sizes the SDK gives the largest relayed form of a claim and a
  // refund, for a lock height from 128 to 32,767, and the fees at
  // recommendedFeeRate; a regtest node sized the same forms the same in its
  // mempool and mined them (integration/relay_largest_swap_form_test.go:66).
  // The relay itself waits for the regtest run of task 6; the figures hold
  // here without a node, on the fixture's keys and on the mined vectors
  // (regtest_vectors_test.dart).
  test('TestLargestRelayedFormOfASwapSpendIsRelayedAndMined, the sizes', () {
    final p = w.p.copyWith(lockHeight: 1000);
    for (final (name, vsize, fee) in [
      ('claim', 1674, 1675000),
      ('refund', 1666, 1667000),
    ]) {
      final spend = name == 'claim'
          ? buildClaim(
              params: p,
              funded: w.funded,
              preimage: w.preimage,
              payToAddress: w.payee.address,
              feeRateShorsPerVB: recommendedFeeRate,
              signer: w.signer,
              signerAddress: w.payee.address,
              verifier: w.verifier,
            )
          : buildRefund(
              params: p,
              funded: w.funded,
              payToAddress: w.payer.address,
              feeRateShorsPerVB: recommendedFeeRate,
              signer: w.signer,
              signerAddress: w.payer.address,
              verifier: w.verifier,
            );
      expect(
        w.funded.value - spend.outputs[0].value,
        fee,
        reason: 'the $name pays',
      );
      expect(spend.inputs[0].witness[1], hasLength(publicKeySize));
      final large = largestRelayedForm(spend);
      expect(large.txid(), spend.txid(), reason: '$name: the id');
      expect(large.inputs[0].witness[1], [
        0x00,
        ...spend.inputs[0].witness[1],
      ], reason: '$name: the key item of the largest form');
      expect(
        large.inputs[0].witness.last,
        hasLength(signatureSize + 1),
        reason: '$name: the trailer of the largest form',
      );
      expect(large.vsize(), vsize, reason: 'the largest form of the $name');
      // The test's own sizing agrees with the package's one function.
      expect(largestForm(spend).vsize(), vsize);
      expect(pricedVSize(spend), vsize + feeMarginVBytes);
    }
  });

  // The one sizing function sizes a spend in the form this package writes
  // and refuses anything else: one input, six items for a claim or five
  // for a refund, the key item the raw key. In a witness of two items with
  // the key as its second, the key item is the last item too, and a copy
  // with the trailer written over the key would be sized instead of
  // refused.
  test('largestRelayedForm refuses what is not a spend of the contract', () {
    final claim = w.claim();
    final refund = w.refund();
    expect(largestRelayedForm(claim).inputs[0].witness, hasLength(claimItems));
    expect(
      largestRelayedForm(refund).inputs[0].witness,
      hasLength(refundItems),
    );

    final items = claim.inputs[0].witness;
    SoqTransaction withWitness(List<Uint8List> witness) {
      final t = claim.clone();
      t.inputs[0].witness
        ..clear()
        ..addAll(witness);
      return t;
    }

    final twoInputs = claim.clone();
    twoInputs.inputs.add(claim.clone().inputs[0]);
    final cases = <(String, SoqTransaction)>[
      ('no input', claim.clone()..inputs.clear()),
      ('two inputs', twoInputs),
      ('no witness item', withWitness([])),
      ('one item', withWitness([items[0]])),
      ('two items, the key last', withWitness([items[0], items[1]])),
      ('four items', withWitness(items.sublist(0, 4))),
      ('seven items', withWitness([...items, Uint8List(1)])),
      (
        'the key item already prefixed',
        withWitness([
          items[0],
          Uint8List.fromList([0x00, ...items[1]]),
          ...items.sublist(2),
        ]),
      ),
      (
        'the key item one byte short',
        withWitness([items[0], items[1].sublist(1), ...items.sublist(2)]),
      ),
    ];
    for (final (name, t) in cases) {
      expect(() => largestRelayedForm(t), throwsArgumentError, reason: name);
      expect(() => pricedVSize(t), throwsArgumentError, reason: name);
    }
  });
}
