// htlc/spend_test.go at SDK 6f003755e: the tests of verifySpend. The tests
// of the builders come with task 5. The spends read here are the fixture's
// hand-made ones (test/support/world.dart), signed with the host library,
// and the verifier passed in is the host library as well.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/world.dart';

typedef Change = void Function(SoqTransaction tx);
typedef Row = (String name, Change change, SwapErrorKind want);

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  test('TestVerifySpendRefusesEachChange', () {
    final otherHeight = w.p.copyWith(lockHeight: w.p.lockHeight + 1);
    final otherScript = otherHeight.script();
    Change item(int i, Uint8List Function(Uint8List) f) =>
        (tx) => tx.inputs[0].witness[i] = f(tx.inputs[0].witness[i]);
    Uint8List Function(Uint8List) set(List<int> b) =>
        (_) => Uint8List.fromList(b);
    Change hashType(int b) => item(0, (s) {
      s[s.length - 1] = b;
      return s;
    });
    Uint8List withLeadingZero(Uint8List k) => Uint8List.fromList([0x00, ...k]);
    final strangerScript = w.stranger.paymentScript;

    final both = <Row>[
      (
        'an extra item under the signature',
        (tx) => tx.inputs[0].witness = [
          Uint8List.fromList([0x01]),
          ...tx.inputs[0].witness,
        ],
        SwapErrorKind.spendForm,
      ),
      (
        'an extra item above the selector',
        (tx) {
          final wd = tx.inputs[0].witness;
          final n = wd.length - 2;
          tx.inputs[0].witness = [
            ...wd.sublist(0, n),
            Uint8List.fromList([0x01]),
            ...wd.sublist(n),
          ];
        },
        SwapErrorKind.spendForm,
      ),
      (
        'no witness',
        (tx) => tx.inputs[0].witness = [],
        SwapErrorKind.spendForm,
      ),
      (
        'the trailer missing',
        (tx) => tx.inputs[0].witness.removeLast(),
        SwapErrorKind.spendForm,
      ),
      (
        'the key with a leading zero',
        item(1, withLeadingZero),
        SwapErrorKind.spendForm,
      ),
      (
        'a signature item one byte short',
        item(0, (s) => s.sublist(1)),
        SwapErrorKind.spendForm,
      ),
      (
        'a signature item with no hash type',
        item(0, (s) => s.sublist(0, s.length - 1)),
        SwapErrorKind.spendForm,
      ),
      (
        'a signature item one byte longer',
        item(0, (s) => Uint8List.fromList([...s, 0x01])),
        SwapErrorKind.spendForm,
      ),
      (
        'the key with a leading zero, and a trailer made for it',
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[1] = withLeadingZero(wd[1]);
          wd[wd.length - 1] = withLeadingZero(wd[1]);
        },
        SwapErrorKind.spendForm,
      ),
      ('hash type 0x00', hashType(0x00), SwapErrorKind.txHashType),
      ('hash type NONE', hashType(0x02), SwapErrorKind.txHashType),
      ('hash type SINGLE', hashType(0x03), SwapErrorKind.txHashType),
      ('hash type ANYPREVOUT', hashType(0x41), SwapErrorKind.txHashType),
      (
        'hash type ANYPREVOUTANYSCRIPT',
        hashType(0x42),
        SwapErrorKind.txHashType,
      ),
      (
        'hash type ALL with ANYONECANPAY',
        hashType(0x81),
        SwapErrorKind.txHashType,
      ),
      (
        'one bit of the signature',
        item(0, (s) {
          s[100] ^= 1;
          return s;
        }),
        SwapErrorKind.txSignature,
      ),
      (
        'the witnessScript of another height',
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[wd.length - 2] = otherScript;
        },
        SwapErrorKind.spendForm,
      ),
      (
        'a trailer with another key',
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[wd.length - 1] = withLeadingZero(w.stranger.publicKey);
        },
        SwapErrorKind.spendForm,
      ),
      (
        'a trailer that starts 0x01',
        (tx) => tx.inputs[0].witness.last[0] = 0x01,
        SwapErrorKind.spendForm,
      ),
      (
        'a one-byte trailer',
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[wd.length - 1] = Uint8List.fromList([0x00]);
        },
        SwapErrorKind.spendForm,
      ),
      (
        'an empty trailer',
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[wd.length - 1] = Uint8List(0);
        },
        SwapErrorKind.spendForm,
      ),
      (
        "a stranger's key and trailer",
        (tx) {
          final wd = tx.inputs[0].witness;
          wd[1] = Uint8List.fromList(w.stranger.publicKey);
          wd[wd.length - 1] = withLeadingZero(w.stranger.publicKey);
        },
        SwapErrorKind.wrongKey,
      ),
      (
        'sequence 0xffffffff',
        (tx) => tx.inputs[0].sequence = 0xffffffff,
        SwapErrorKind.spendForm,
      ),
      (
        'sequence 0',
        (tx) => tx.inputs[0].sequence = 0,
        SwapErrorKind.spendForm,
      ),
      ('version 1', (tx) => tx.version = 1, SwapErrorKind.spendForm),
      ('version 3', (tx) => tx.version = 3, SwapErrorKind.spendForm),
      (
        'a second input',
        (tx) => tx.inputs.add(tx.inputs[0].clone()),
        SwapErrorKind.spendForm,
      ),
      ('no input', (tx) => tx.inputs.clear(), SwapErrorKind.spendForm),
      (
        'an input that names a payment output',
        (tx) => tx.inputs[0].scriptPubKey = w.payee.paymentScript,
        SwapErrorKind.spendForm,
      ),
      (
        'an input that names another contract',
        (tx) => tx.inputs[0].scriptPubKey = otherHeight.outputScript(),
        SwapErrorKind.spendForm,
      ),
      (
        'another value in the input',
        (tx) => tx.inputs[0].value++,
        SwapErrorKind.spendForm,
      ),
      (
        'another outpoint index',
        (tx) => tx.inputs[0].vout++,
        SwapErrorKind.txSignature,
      ),
      (
        'another outpoint transaction',
        (tx) => tx.inputs[0].txid[0] ^= 1,
        SwapErrorKind.txSignature,
      ),
      (
        "the output's value changed",
        (tx) => tx.outputs[0].value--,
        SwapErrorKind.txSignature,
      ),
      (
        "the output's script changed",
        (tx) => tx.outputs[0].scriptPubKey = strangerScript,
        SwapErrorKind.txSignature,
      ),
      (
        'a second output',
        (tx) => tx.addOutput(1, strangerScript),
        SwapErrorKind.txSignature,
      ),
      ('no output', (tx) => tx.outputs.clear(), SwapErrorKind.txSignature),
    ];
    final claimOnly = <Row>[
      (
        '32 other bytes as the preimage',
        item(2, (p) {
          p[0] ^= 1;
          return p;
        }),
        SwapErrorKind.preimage,
      ),
      (
        'a 33-byte preimage item',
        item(2, (p) => Uint8List.fromList([...p, 0x00])),
        SwapErrorKind.spendForm,
      ),
      (
        'a 31-byte preimage item',
        item(2, (p) => p.sublist(0, 31)),
        SwapErrorKind.spendForm,
      ),
      ('an empty preimage item', item(2, set([])), SwapErrorKind.spendForm),
      ('selector 0x02', item(3, set([0x02])), SwapErrorKind.spendForm),
      (
        'selector 0x01 0x00',
        item(3, set([0x01, 0x00])),
        SwapErrorKind.spendForm,
      ),
      ('the empty selector', item(3, set([])), SwapErrorKind.spendForm),
      (
        "the refund's sequence",
        (tx) => tx.inputs[0].sequence = refundSequence,
        SwapErrorKind.spendForm,
      ),
      ('lock time 1', (tx) => tx.lockTime = 1, SwapErrorKind.spendForm),
      (
        "the contract's lock time",
        (tx) => tx.lockTime = testLockHeight,
        SwapErrorKind.spendForm,
      ),
      (
        'the preimage item dropped',
        (tx) => tx.inputs[0].witness.removeAt(2),
        SwapErrorKind.spendForm,
      ),
    ];
    final refundOnly = <Row>[
      ('selector 0x01', item(2, set([0x01])), SwapErrorKind.spendForm),
      ('selector 0x00', item(2, set([0x00])), SwapErrorKind.spendForm),
      (
        "the claim's sequence",
        (tx) => tx.inputs[0].sequence = claimSequence,
        SwapErrorKind.spendForm,
      ),
      (
        'lock time one below the height',
        (tx) => tx.lockTime = testLockHeight - 1,
        SwapErrorKind.spendForm,
      ),
      (
        'lock time one above the height',
        (tx) => tx.lockTime = testLockHeight + 1,
        SwapErrorKind.spendForm,
      ),
      ('lock time 0', (tx) => tx.lockTime = 0, SwapErrorKind.spendForm),
    ];

    void run(String kind, SoqTransaction good, Row row) {
      final (name, change, want) = row;
      final tx = good.clone();
      change(tx);
      final what = '$kind, $name';
      try {
        verifySpend(tx, w.p, testFundedValue, w.verifier);
        fail('$what: accepted, want ${want.name}');
      } on SwapException catch (e) {
        expect(e.isKind(want), isTrue, reason: '$what: got $e');
        // The node takes several other hash types, so the refusal of one is
        // also a refusal of the form.
        if (want == SwapErrorKind.txHashType) {
          expect(
            e.isKind(SwapErrorKind.spendForm),
            isTrue,
            reason: '$what: $e is not spendForm',
          );
        }
        // No refusal prints an item of the witness it refused: a claim's
        // witness holds the secret.
        for (final input in tx.inputs) {
          holdsNoItem(what, e, input.witness);
        }
      }
    }

    final claim = w.claim();
    final refund = w.refund();
    for (final row in both) {
      run('claim', claim, row);
      run('refund', refund, row);
    }
    for (final row in claimOnly) {
      run('claim', claim, row);
    }
    for (final row in refundOnly) {
      run('refund', refund, row);
    }

    // The unchanged spends still pass, so the table changed copies only.
    expect(
      () => verifySpend(claim, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: 'the claim after the table',
    );
    expect(
      () => verifySpend(refund, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: 'the refund after the table',
    );
    // The value is an argument: a caller that states another value is
    // refused whatever the transaction carries.
    expect(
      () => verifySpend(claim, w.p, testFundedValue + 1, w.verifier),
      throwsKind(SwapErrorKind.spendForm),
      reason: 'another value as the argument',
    );
    // Go's nil transaction has no Dart form: the parameter is not nullable.
    // Another contract's parameters refuse the spend, and invalid ones are
    // reported as such.
    expect(
      () => verifySpend(claim, otherHeight, testFundedValue, w.verifier),
      throwsKind(SwapErrorKind.spendForm),
      reason: 'the claim against another contract',
    );
    final bad = w.p.copyWith(lockHeight: 0);
    expect(
      () => verifySpend(claim, bad, testFundedValue, w.verifier),
      throwsKind(SwapErrorKind.lockHeight),
      reason: 'parameters with lock height 0',
    );
  });

  // Spends signed correctly by the wrong party, in the right shape: the
  // payer, who may know the secret, on the claim branch; the payee on the
  // refund branch; a stranger on both. The signature is good and the key is
  // not the branch's.
  test('TestVerifySpendRefusesTheOtherPartysBranch', () {
    final claim = w.claim();
    final refund = w.refund();
    for (final who in [w.payer, w.stranger]) {
      final tx = claim.clone();
      w.handSpend(tx, who, preimage: w.preimage, selector: const [0x01]);
      expect(
        () => verifySpend(tx, w.p, testFundedValue, w.verifier),
        throwsKind(SwapErrorKind.wrongKey),
        reason: 'a claim signed by ${who.address}',
      );
    }
    for (final who in [w.payee, w.stranger]) {
      final tx = refund.clone();
      w.handSpend(tx, who, selector: const []);
      expect(
        () => verifySpend(tx, w.p, testFundedValue, w.verifier),
        throwsKind(SwapErrorKind.wrongKey),
        reason: 'a refund signed by ${who.address}',
      );
    }
    // The helper itself makes spends that pass when the party is the right
    // one, so the refusals above are about the key.
    var tx = claim.clone();
    w.handSpend(tx, w.payee, preimage: w.preimage, selector: const [0x01]);
    expect(
      () => verifySpend(tx, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: 'a hand-made claim by the payee',
    );
    tx = refund.clone();
    w.handSpend(tx, w.payer, selector: const []);
    expect(
      () => verifySpend(tx, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: 'a hand-made refund by the payer',
    );
  });

  // A signature made over the output script, the script code of a payment
  // spend, does not verify: the contract's spend signs over the
  // witnessScript.
  test('TestVerifySpendRefusesASignatureOverTheOutputScript', () {
    final tx = w.claim().clone();
    final digest = sigHash(tx, 0, sigHashAll);
    final signature = w.sign(w.payee, digest);
    tx.inputs[0].witness[0] = Uint8List.fromList([...signature, sigHashAll]);
    expect(
      () => verifySpend(tx, w.p, testFundedValue, w.verifier),
      throwsKind(SwapErrorKind.txSignature),
    );
  });

  // A contract that commits to a key the node treats as invalid (first byte
  // 0xff) cannot be spent on that branch; the verifier reports the key.
  // keys.Verify refuses the key before it verifies, and verifySpend keeps
  // that order whatever verifier is passed in: the one here fails the test
  // if it is reached.
  test('TestVerifySpendRefusesTheInvalidKeyMarker', () {
    final invalid = Uint8List.fromList([0xff, ...w.payee.publicKey.sublist(1)]);
    final p = w.p.copyWith(payeeKeyHash: sha256Of(invalid));
    final tx = w.claim().clone();
    tx.inputs[0].scriptPubKey = p.outputScript();
    final wd = tx.inputs[0].witness;
    wd[1] = invalid;
    wd[4] = p.script();
    wd[5] = Uint8List.fromList([0x00, ...invalid]);
    expect(
      () => verifySpend(tx, p, testFundedValue, const NeverAskedVerifier()),
      throwsA(
        isA<SwapException>()
            .having(
              (e) => e.isKind(SwapErrorKind.spendForm),
              'spendForm',
              isTrue,
            )
            .having(
              (e) => e.isKind(SwapErrorKind.invalidPublicKey),
              'invalidPublicKey',
              isTrue,
            ),
      ),
    );
  });

  // A refusal names a length or a field and never prints a witness item.
  // Two hand-assembled shapes carry the secret where the selector is read:
  // six items with the secret as items 3 and 4, and the refund's five with
  // the secret as item 3. The whole text of the refusal is compared, so the
  // item is in it in no encoding.
  test('TestVerifySpendErrorsDoNotPrintTheSecret', () {
    final secret = bytesToHex(w.preimage);
    const want = 'SwapException(spendForm): selector of 32 bytes';

    final six = w.claim().clone();
    six.inputs[0].witness[3] = Uint8List.fromList(w.preimage);
    final five = w.refund().clone();
    five.inputs[0].witness[2] = Uint8List.fromList(w.preimage);
    for (final (name, tx) in [('six items', six), ('five items', five)]) {
      try {
        verifySpend(tx, w.p, testFundedValue, w.verifier);
        fail('$name: accepted');
      } on SwapException catch (e) {
        expect(e.isKind(SwapErrorKind.spendForm), isTrue, reason: '$name: $e');
        expect(
          e.toString().toLowerCase().contains(secret),
          isFalse,
          reason: '$name: the error holds the secret',
        );
        expect(e.toString(), want, reason: '$name: the refusal reads');
      }
    }
  });
}
