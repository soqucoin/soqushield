// tx/verify_test.go and tx/witness_test.go:132 at SDK 6f003755e: the
// signature of a payment input and its check. The keys come from the host
// library and the verifier passed in is the host library as well.
import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';
import 'support/payments.dart';
import 'support/world.dart';

void main() {
  late HostMlDsa44 host;
  late Verifier verifier;

  setUpAll(() async {
    host = await HostMlDsa44.load();
    verifier = HostVerifier(host);
  });

  /// signedByRealKeys: a two-input send, one input per key, signed.
  Future<SoqTransaction> signedByRealKeys() async {
    final (signer, pairs) = await realKeys(2);
    final inputs = [
      Utxo(
        txid: displayTxId,
        vout: 0,
        value: 3000000000,
        address: pairs[0].address,
      ),
      Utxo(
        txid: displayTxId,
        vout: 1,
        value: 2000000000,
        address: pairs[1].address,
      ),
    ];
    final tr = buildSendTransaction(
      inputs,
      scriptP2wpkh(hash32(0x02)),
      4000000000,
      scriptFor(pairs[0].address),
      recommendedFeeRate,
    );
    signAll(tr, signer);
    return tr;
  }

  /// The transaction with input 0's witness and script replaced, the rest
  /// as it stands.
  SoqTransaction mutated(
    SoqTransaction tr,
    List<Uint8List> witness,
    List<int> script,
  ) {
    final m = tr.clone();
    m.inputs[0].witness = [
      for (final item in witness) Uint8List.fromList(item),
    ];
    m.inputs[0].scriptPubKey = Uint8List.fromList(script);
    return m;
  }

  test('TestVerifyAllAcceptsWhatSignAllProduces', () async {
    final tr = await signedByRealKeys();
    expect(
      () => verifyAll(tr, verifier),
      returnsNormally,
      reason: "verifyAll on the package's own signed transaction",
    );
    for (var i = 0; i < tr.inputs.length; i++) {
      expect(
        () => verifyInput(tr, i, verifier),
        returnsNormally,
        reason: 'verifyInput($i)',
      );
    }
  });

  // The hash type the node uses is the byte at the end of the witness
  // signature. verifyInput reads the byte and refuses everything but
  // SIGHASH_ALL.
  test('TestVerifyInputReadsHashTypeFromWitness', () async {
    final tr = await signedByRealKeys();
    for (final b in [0x02, 0x03, 0x41, 0x42, sigHashAll | 0x80, 0x00]) {
      final signature = Uint8List.fromList(tr.inputs[0].witness[0]);
      signature[signatureSize] = b;
      final m = mutated(tr, [
        signature,
        tr.inputs[0].witness[1],
      ], tr.inputs[0].scriptPubKey);
      expect(
        () => verifyInput(m, 0, verifier),
        throwsKind(SwapErrorKind.txHashType),
        reason: 'hash type 0x${b.toRadixString(16)}',
      );
      expect(
        () => verifyAll(m, verifier),
        throwsKind(SwapErrorKind.txHashType),
        reason: 'hash type 0x${b.toRadixString(16)} through verifyAll',
      );
    }
  });

  // The digest is recomputed from the transaction as it stands, so a
  // change to anything the signature commits to is caught although the
  // witness bytes are untouched.
  test('TestVerifyInputRecomputesTheSighash', () async {
    final tr = await signedByRealKeys();
    tr.outputs[0].value++;
    expect(
      () => verifyInput(tr, 0, verifier),
      throwsKind(SwapErrorKind.txSignature),
      reason: 'an output changed after signing',
    );
    tr.outputs[0].value--;
    expect(() => verifyAll(tr, verifier), returnsNormally);
    tr.inputs[1].value++;
    expect(
      () => verifyInput(tr, 1, verifier),
      throwsKind(SwapErrorKind.txSignature),
      reason: 'an input value changed after signing',
    );
  });

  test('TestVerifyInputDetectsTamperedSignature', () async {
    final tr = await signedByRealKeys();
    tr.inputs[0].witness[0][100] ^= 0x01;
    expect(
      () => verifyInput(tr, 0, verifier),
      throwsKind(SwapErrorKind.txSignature),
      reason: 'a flipped signature bit',
    );

    // Not in the Go test: verifyAll checks every input, the last one too.
    final second = await signedByRealKeys();
    second.inputs[1].witness[0][100] ^= 0x01;
    expect(
      () => verifyInput(second, 0, verifier),
      returnsNormally,
      reason: 'input 0 is untouched',
    );
    expect(
      () => verifyAll(second, verifier),
      throwsKind(SwapErrorKind.txSignature),
      reason: 'a flipped signature bit in input 1',
    );
  });

  // A valid signature by a key that does not own the output is refused
  // before the signature is checked: the key's hash must be the output's
  // program.
  test('TestVerifyInputDetectsWrongKey', () async {
    final tr = await signedByRealKeys();
    final key0 = tr.inputs[0].witness[1];
    tr.inputs[0].witness[1] = tr.inputs[1].witness[1];
    tr.inputs[1].witness[1] = key0;
    for (var i = 0; i < tr.inputs.length; i++) {
      expect(
        () => verifyInput(tr, i, verifier),
        throwsKind(SwapErrorKind.txWrongKey),
        reason: "input $i with the other input's key",
      );
    }
  });

  test('TestVerifyInputWitnessForm', () async {
    final tr = await signedByRealKeys();
    final sig = tr.inputs[0].witness[0];
    final pk = tr.inputs[0].witness[1];
    final spk = tr.inputs[0].scriptPubKey;
    final cases = <String, (List<Uint8List>, List<int>, SwapErrorKind)>{
      'unsigned': (const [], spk, SwapErrorKind.txUnsigned),
      'three items': (
        [
          sig,
          pk,
          Uint8List.fromList([0x01]),
        ],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'one item': ([sig], spk, SwapErrorKind.txWitnessForm),
      'signature without byte': (
        [Uint8List.sublistView(sig, 0, signatureSize), pk],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'pubkey without prefix': (
        [sig, Uint8List.sublistView(pk, 1)],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'empty pubkey item': (
        [sig, Uint8List(0)],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'empty signature item': (
        [Uint8List(0), pk],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'pubkey prefix not zero': (
        [
          sig,
          Uint8List.fromList([0x01, ...pk.sublist(1)]),
        ],
        spk,
        SwapErrorKind.txWitnessForm,
      ),
      'v0 program': (
        [sig, pk],
        [0x00, 0x20, ...spk.sublist(2)],
        SwapErrorKind.txWitnessForm,
      ),
      'v7 program': (
        [sig, pk],
        [0x57, 0x20, ...spk.sublist(2)],
        SwapErrorKind.txWitnessForm,
      ),
      'short script': (
        [sig, pk],
        spk.sublist(0, 33),
        SwapErrorKind.txWitnessForm,
      ),
    };
    cases.forEach((name, c) {
      final (witness, script, want) = c;
      expect(
        () => verifyInput(mutated(tr, witness, script), 0, verifier),
        throwsKind(want),
        reason: name,
      );
    });
    expect(
      () => verifyInput(tr, 2, verifier),
      throwsA(anything),
      reason: 'an index out of range',
    );
    expect(
      () => verifyInput(tr, -1, verifier),
      throwsA(anything),
      reason: 'a negative index',
    );
  });

  // signInput refuses every hash type but SIGHASH_ALL: sigHash writes only
  // that preimage, so any other type would make a witness the node
  // verifies against a different message.
  test('TestSignInputRefusesNonAllHashType', () async {
    final (signer, pairs) = await realKeys(1);
    final tr = SoqTransaction();
    tr.addInput(
      txid: displayTxId,
      vout: 0,
      value: 5000000000,
      scriptPubKey: scriptFor(pairs[0].address),
      address: pairs[0].address,
    );
    tr.addOutput(4000000000, scriptP2wpkh(hash32(0x02)));
    for (final hashType in [0x02, 0x03, sigHashAll | 0x80, 0x41, 0x00]) {
      expect(
        () => signInput(tr, 0, signer, hashType: hashType),
        throwsKind(SwapErrorKind.txHashType),
        reason: 'hash type 0x${hashType.toRadixString(16)}',
      );
      expect(
        tr.inputs[0].witness,
        isEmpty,
        reason: 'hash type 0x${hashType.toRadixString(16)}: a witness',
      );
    }
    signInput(tr, 0, signer);
    expect(() => verifyInput(tr, 0, verifier), returnsNormally);
  });

  // A key whose first byte is 0xff is the node's invalid-key marker; the
  // node cannot spend from it. verifyInput reports it as txWitnessForm
  // with invalidPublicKey inside, before the verifier passed in is asked.
  test('TestVerifyInputRefusesInvalidMarkerKey', () {
    // The keys package's marker vector.
    final seed = sha256Of(utf8.encode('soqucoin-ff-143'));
    final (pk, sk) = host.keypairFromSeed(seed);
    expect(pk[0], 0xff, reason: 'vector drift: the first byte');
    final tr = SoqTransaction();
    tr.addInput(
      txid: displayTxId,
      vout: 0,
      value: 5000000000,
      scriptPubKey: scriptP2wpkh(sha256Of(pk)),
    );
    tr.addOutput(4000000000, scriptP2wpkh(hash32(0x02)));
    final digest = sigHash(tr, 0, sigHashAll);
    tr.inputs[0].witness = [
      Uint8List.fromList([...host.sign(sk, digest), sigHashAll]),
      Uint8List.fromList([0x00, ...pk]),
    ];
    for (final (name, v) in [
      ('the host verifier', verifier),
      ('a verifier that must not be asked', const NeverAskedVerifier()),
    ]) {
      expect(
        () => verifyInput(tr, 0, v),
        throwsA(
          isA<SwapException>()
              .having(
                (e) => e.isKind(SwapErrorKind.txWitnessForm),
                'isKind(txWitnessForm)',
                isTrue,
              )
              .having(
                (e) => e.isKind(SwapErrorKind.invalidPublicKey),
                'isKind(invalidPublicKey)',
                isTrue,
              ),
        ),
        reason: name,
      );
    }
  });

  /// signable (tx/witness_test.go:47-56): one input of an address the
  /// fixed-material signer signs for, and one output.
  SoqTransaction signable() {
    final tr = SoqTransaction();
    tr.addInput(
      txid: displayTxId,
      vout: 0,
      value: 5000000000,
      scriptPubKey: scriptP2wpkh(hash32(0x01)),
      address: 'ssq1ptest',
    );
    tr.addOutput(4000000000, scriptP2wpkh(hash32(0x02)));
    return tr;
  }

  // A signer returning the wrong sizes must be refused rather than
  // silently producing a transaction the network rejects.
  test('TestSignInputRejectsWrongSizedMaterial', () {
    for (final (name, s) in [
      ('short signature', const FakeSigner(signatureSize - 1, publicKeySize)),
      ('long signature', const FakeSigner(signatureSize + 1, publicKeySize)),
      ('short public key', const FakeSigner(signatureSize, publicKeySize - 1)),
      ('long public key', const FakeSigner(signatureSize, publicKeySize + 1)),
    ]) {
      final tr = signable();
      expect(
        () => signInput(tr, 0, s),
        throwsA(isA<SwapException>()),
        reason: 'accepted $name',
      );
      // Not in the Go test: the refusal is the signer's, and the input is
      // left unsigned.
      expect(
        () => signInput(tr, 0, s),
        throwsKind(SwapErrorKind.signer),
        reason: name,
      );
      expect(tr.inputs[0].witness, isEmpty, reason: '$name: a witness');
    }
  });

  test('TestSignInputBoundsAndMissingAddress', () {
    final tr = signable();
    const f = FakeSigner(signatureSize, publicKeySize);
    for (final i in [-1, 1, 99]) {
      expect(
        () => signInput(tr, i, f),
        throwsA(anything),
        reason: 'index $i accepted',
      );
    }
    tr.inputs[0].address = '';
    final counting = CountingSigner(f);
    expect(
      () => signInput(tr, 0, counting),
      throwsA(anything),
      reason: 'signed an input with no address',
    );
    // Not in the Go test: the refusal is the signer's and comes before the
    // signer is asked.
    expect(
      () => signInput(tr, 0, counting),
      throwsKind(SwapErrorKind.signer),
      reason: 'an input with no address',
    );
    expect(
      counting.signs,
      0,
      reason: 'the signer was asked to sign for no address',
    );
  });

  test('TestSignAllSignsEveryInput', () {
    final tr = SoqTransaction();
    for (var i = 0; i < 3; i++) {
      tr.addInput(
        txid: displayTxId,
        vout: i,
        value: 1000000000,
        scriptPubKey: scriptP2wpkh(hash32(0x01)),
        address: 'ssq1ptest',
      );
    }
    tr.addOutput(2500000000, scriptP2wpkh(hash32(0x02)));
    signAll(tr, const FakeSigner(signatureSize, publicKeySize));
    for (final (i, input) in tr.inputs.indexed) {
      expect(input.witness, hasLength(2), reason: 'input $i signed');
    }
  });
}
