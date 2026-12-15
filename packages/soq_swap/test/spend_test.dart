// htlc/spend_test.go at SDK 6f003755e: the tests of the builders and of
// verifySpend. The spends read here come from the builders through the
// fixture (test/support/world.dart), signed with the host library, and the
// verifier passed in is the host library as well.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/inputs.dart';
import 'support/matchers.dart';
import 'support/world.dart';

typedef Change = void Function(SoqTransaction tx);
typedef Row = (String name, Change change, SwapErrorKind want);

void main() {
  late World w;

  setUpAll(() async {
    w = await World.create();
  });

  test('TestClaimHasTheRuledShape', () {
    final tr = w.claim();
    final script = w.p.script();
    final out = w.p.outputScript();

    expect(tr.version, 2);
    expect(tr.lockTime, 0);
    expect(tr.inputs, hasLength(1));
    expect(tr.outputs, hasLength(1));
    final input = tr.inputs[0];
    expect(input.sequence, 0xfffffffe, reason: 'claim sequence');
    expect(
      input.scriptPubKey,
      out,
      reason: 'the input names the funded output',
    );
    expect(input.value, testFundedValue);
    expect(input.vout, 1);
    expect(input.address, w.payee.address, reason: "the input's address");
    final item = input.witness;
    expect(item, hasLength(6));
    expect(item[0], hasLength(2421));
    expect(item[0][2420], 0x01, reason: 'the signature item ends SIGHASH_ALL');
    expect(item[1], w.payee.publicKey, reason: "item 2 is the payee's raw key");
    expect(item[2], w.preimage, reason: 'item 3 is the preimage');
    expect(item[3], [0x01], reason: 'the selector');
    expect(item[4], script, reason: 'item 5 is the witnessScript');
    expect(item[5], [
      0x00,
      ...w.payee.publicKey,
    ], reason: "the trailer is 0x00 and the payee's key");
    expect(
      tr.outputs[0].scriptPubKey,
      w.payee.paymentScript,
      reason: "the output pays the payee's payment script",
    );
    // The fee is the SDK's rule on the size of the largest form a node
    // relays, and the witness is the size the template's item lengths give
    // with a three-byte lock height.
    final fee = testFundedValue - tr.outputs[0].value;
    final size = largestForm(tr).vsize();
    expect(fee, (size + feeMarginVBytes) * testFeeRate, reason: 'the fee');
    expect(fee, testClaimFee, reason: 'the fee the guide names');
    expect(witnessBytes(input.witness), 5210, reason: 'the claim witness');
    expect(
      () => verifySpend(tr, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: "verifySpend refuses the builder's claim",
    );
    // The payment verifier keeps refusing the contract's spend.
    expect(
      () => verifyAll(tr, w.verifier),
      throwsKind(SwapErrorKind.txWitnessForm),
      reason: 'verifyAll on a claim',
    );
  });

  test('TestRefundHasTheRuledShape', () {
    final tr = w.refund();
    final input = tr.inputs[0];
    expect(tr.version, 2);
    expect(tr.lockTime, testLockHeight);
    expect(input.sequence, 0xfffffffd, reason: 'refund sequence');
    final item = input.witness;
    expect(item, hasLength(5));
    expect(item[0], hasLength(2421));
    expect(item[0][2420], 0x01);
    expect(item[1], w.payer.publicKey, reason: "the payer's key");
    expect(item[2], isEmpty, reason: 'the empty selector');
    expect(item[3], w.p.script(), reason: 'the script');
    expect(item[4], [0x00, ...w.payer.publicKey], reason: 'the trailer');
    expect(
      tr.outputs[0].scriptPubKey,
      w.payer.paymentScript,
      reason: "the refund pays the payer's address",
    );
    final fee = testFundedValue - tr.outputs[0].value;
    final size = largestForm(tr).vsize();
    expect(fee, (size + feeMarginVBytes) * testFeeRate, reason: 'the fee');
    expect(fee, testRefundFee, reason: 'the fee the guide names');
    expect(witnessBytes(item), 5176, reason: 'the refund witness');
    expect(
      () => verifySpend(tr, w.p, testFundedValue, w.verifier),
      returnsNormally,
      reason: "verifySpend refuses the builder's refund",
    );
  });

  // A claim that the node would refuse must not be signed: once sent it
  // has shown the secret. Each case is refused before the signer is asked.
  test('TestBuildersRefuseBeforeTheSignerIsAsked', () {
    final wrong = Uint8List.fromList(w.preimage);
    wrong[0] ^= 1;
    final v6 = w.p.address('sq');
    final bad = w.p.copyWith(lockHeight: 0);
    Utxo small(int v) => w.funded.copyWith(value: v);
    final badTxid = w.funded.copyWith(txid: 'zz');

    final fee = testFundedValue - w.claim().outputs[0].value;

    SoqTransaction claim(
      Signer s, {
      V6Params? p,
      Utxo? funded,
      List<int>? preimage,
      String? payTo,
      int feeRateShorsPerVB = testFeeRate,
      String? signerAddress,
      FeeLimits limits = defaultFeeLimits,
    }) => buildClaim(
      params: p ?? w.p,
      funded: funded ?? w.funded,
      preimage: preimage ?? w.preimage,
      payToAddress: payTo ?? w.payee.address,
      feeRateShorsPerVB: feeRateShorsPerVB,
      signer: s,
      signerAddress: signerAddress ?? w.payee.address,
      verifier: w.verifier,
      limits: limits,
    );
    SoqTransaction refund(
      Signer s, {
      V6Params? p,
      String? payTo,
      String? signerAddress,
      int feeRateShorsPerVB = testFeeRate,
    }) => buildRefund(
      params: p ?? w.p,
      funded: w.funded,
      payToAddress: payTo ?? w.payer.address,
      feeRateShorsPerVB: feeRateShorsPerVB,
      signer: s,
      signerAddress: signerAddress ?? w.payer.address,
      verifier: w.verifier,
    );

    final cases = <(String, SoqTransaction Function(Signer), SwapErrorKind)>[
      (
        'claim, wrong preimage',
        (s) => claim(s, preimage: wrong),
        SwapErrorKind.preimage,
      ),
      (
        'claim, the zero preimage',
        (s) => claim(s, preimage: Uint8List(32)),
        SwapErrorKind.preimage,
      ),
      (
        'claim signed by the payer',
        (s) => claim(s, payTo: w.payer.address, signerAddress: w.payer.address),
        SwapErrorKind.wrongKey,
      ),
      (
        'claim signed by a stranger',
        (s) => claim(
          s,
          payTo: w.stranger.address,
          signerAddress: w.stranger.address,
        ),
        SwapErrorKind.wrongKey,
      ),
      (
        'refund signed by the payee',
        (s) =>
            refund(s, payTo: w.payee.address, signerAddress: w.payee.address),
        SwapErrorKind.wrongKey,
      ),
      (
        'refund signed by a stranger',
        (s) => refund(
          s,
          payTo: w.stranger.address,
          signerAddress: w.stranger.address,
        ),
        SwapErrorKind.wrongKey,
      ),
      (
        "claim paid to the contract's own address",
        (s) => claim(s, payTo: v6),
        SwapErrorKind.destination,
      ),
      (
        'claim paid to another network',
        (s) => claim(s, payTo: w.elsewhere.address),
        SwapErrorKind.destination,
      ),
      (
        'claim paid to no address',
        (s) => claim(s, payTo: ''),
        SwapErrorKind.destination,
      ),
      (
        'refund paid to another network',
        (s) => refund(s, payTo: w.elsewhere.address),
        SwapErrorKind.destination,
      ),
      (
        'claim, lock height 0',
        (s) => claim(s, p: bad),
        SwapErrorKind.lockHeight,
      ),
      (
        'refund, lock height 0',
        (s) => refund(s, p: bad),
        SwapErrorKind.lockHeight,
      ),
      (
        'claim, fee rate 0',
        (s) => claim(s, feeRateShorsPerVB: 0),
        SwapErrorKind.txInvalidAmount,
      ),
      (
        'claim, fee rate below 0',
        (s) => claim(s, feeRateShorsPerVB: -1),
        SwapErrorKind.txInvalidAmount,
      ),
      // At -(2^63 - 1) shors a vbyte the claim's 1,676 vbytes give a product
      // that wraps to a fee of +1,676 shors, so only the rate check refuses
      // it.
      (
        'claim, fee rate -(2^63 - 1)',
        (s) => claim(s, feeRateShorsPerVB: -0x7fffffffffffffff),
        SwapErrorKind.txInvalidAmount,
      ),
      (
        'refund, fee rate -(2^63 - 1)',
        (s) => refund(s, feeRateShorsPerVB: -0x7fffffffffffffff),
        SwapErrorKind.txInvalidAmount,
      ),
      // One shor a vbyte above tx.MaxFeeRateShorsPerVB, 100,000
      // (tx/builder.go:111 at SDK 6f003755e), written as a literal so a
      // change to the package's limit fails here.
      (
        'claim, fee rate above the limit',
        (s) => claim(s, feeRateShorsPerVB: 100001),
        SwapErrorKind.txFeeTooHigh,
      ),
      // At the default limit no allowed rate brings a spend of the contract
      // above it, so the limit is tightened to one shor under this claim's
      // fee, as an operator may set it.
      (
        'claim, fee above a tightened limit',
        (s) => claim(s, limits: FeeLimits(maxFeeShors: fee - 1)),
        SwapErrorKind.txFeeTooHigh,
      ),
      // The limit set to the fee itself lets the fee pass, and the refusal
      // is then the next check's.
      (
        'claim, fee at a tightened limit, value too small',
        (s) => claim(
          s,
          limits: FeeLimits(maxFeeShors: fee),
          funded: small(fee),
        ),
        SwapErrorKind.txInsufficientFunds,
      ),
      (
        'claim, value equal to the fee',
        (s) => claim(s, funded: small(fee)),
        SwapErrorKind.txInsufficientFunds,
      ),
      (
        'claim, value one shor under the fee and the floor',
        (s) => claim(s, funded: small(fee + softDustLimit - 1)),
        SwapErrorKind.txBelowDust,
      ),
      (
        'claim, value 0',
        (s) => claim(s, funded: small(0)),
        SwapErrorKind.txInvalidAmount,
      ),
      // One shor above types.MaxMoney, 20 billion SOQ
      // (types/types.go:135 at SDK 6f003755e), written as a literal.
      (
        'claim, value above the money range',
        (s) => claim(s, funded: small(2000000000000000001)),
        SwapErrorKind.txInvalidAmount,
      ),
    ];
    for (final (name, run, want) in cases) {
      final s = CountingSigner(w.signer);
      expect(() => run(s), throwsKind(want), reason: name);
      expect(s.signs, 0, reason: '$name: the signer was asked to sign');
    }

    final s = CountingSigner(w.signer);
    expect(
      () => claim(s, funded: badTxid),
      throwsA(anything),
      reason: 'a transaction id that is not hex',
    );
    expect(s.signs, 0, reason: 'a transaction id that is not hex: signatures');

    // Go's types.UTXO.Vout is a uint32. An index outside 32 bits would be
    // written as its low 32 bits and name another output than the caller's,
    // so the transaction model refuses it before anything is signed; the
    // largest index is accepted.
    for (final vout in [-1, 0x100000000]) {
      final s = CountingSigner(w.signer);
      expect(
        () => claim(s, funded: w.funded.copyWith(vout: vout)),
        throwsArgumentError,
        reason: 'output index $vout',
      );
      expect(s.signs, 0, reason: 'output index $vout: signatures');
    }
    expect(
      claim(
        w.signer,
        funded: w.funded.copyWith(vout: 0xffffffff),
      ).inputs[0].vout,
      0xffffffff,
      reason: 'the largest output index',
    );

    // The floor itself is accepted: the value that leaves exactly
    // softDustLimit after the fee.
    final tr = claim(w.signer, funded: small(fee + softDustLimit));
    expect(
      tr.outputs[0].value,
      softDustLimit,
      reason: 'a value that leaves the floor',
    );
  });

  // Each limit of the builders from both sides, as literals. The values are
  // the SDK's at 6f003755e: tx.MaxFeeShors 2 SOQ and tx.MaxFeeRateShorsPerVB
  // 100,000 (tx/builder.go:110-111), types.MaxMoney 20 billion SOQ
  // (types/types.go:135), and the priced size of a claim and of a refund
  // from a lock height of 32,768, 1,676 and 1,667 virtual bytes with the
  // margin (htlc/fee_rate_test.go:73-77, 97-104). testLockHeight is 70,000.
  test('TestBuildersHoldEachLimitAtItsBoundary', () {
    expect(defaultFeeLimits.maxFeeShors, 200000000, reason: 'tx.MaxFeeShors');
    expect(
      defaultFeeLimits.maxFeeRateShorsPerVB,
      100000,
      reason: 'tx.MaxFeeRateShorsPerVB',
    );
    expect(maxMoney, 2000000000000000000, reason: 'types.MaxMoney');

    SoqTransaction claim({
      required int feeRateShorsPerVB,
      int value = testFundedValue,
      FeeLimits limits = defaultFeeLimits,
    }) => buildClaim(
      params: w.p,
      funded: w.funded.copyWith(value: value),
      preimage: w.preimage,
      payToAddress: w.payee.address,
      feeRateShorsPerVB: feeRateShorsPerVB,
      signer: w.signer,
      signerAddress: w.payee.address,
      verifier: w.verifier,
      limits: limits,
    );
    SoqTransaction refund({required int feeRateShorsPerVB}) => buildRefund(
      params: w.p,
      funded: w.funded,
      payToAddress: w.payer.address,
      feeRateShorsPerVB: feeRateShorsPerVB,
      signer: w.signer,
      signerAddress: w.payer.address,
      verifier: w.verifier,
    );
    int fee(SoqTransaction tr, [int value = testFundedValue]) =>
        value - tr.outputs[0].value;

    // A rate at the ceiling is accepted and one shor a vbyte above it is
    // refused, for a claim and for a refund.
    expect(
      fee(claim(feeRateShorsPerVB: 100000)),
      167600000,
      reason: 'a claim at the rate ceiling: 1,676 vbytes at 100,000',
    );
    expect(
      fee(refund(feeRateShorsPerVB: 100000)),
      166700000,
      reason: 'a refund at the rate ceiling: 1,667 vbytes at 100,000',
    );
    expect(
      () => refund(feeRateShorsPerVB: 100001),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a refund one shor a vbyte above the rate ceiling',
    );

    // The fee ceiling at its default, with only the rate ceiling raised so
    // a fee can reach it: 119,331 shors a vbyte prices a claim at
    // 199,998,756 shors, under 2 SOQ, and 119,332 at 200,000,432, over.
    const raised = FeeLimits(maxFeeRateShorsPerVB: 1000000);
    expect(
      fee(claim(feeRateShorsPerVB: 119331, limits: raised)),
      199998756,
      reason: 'a fee under the default fee ceiling',
    );
    expect(
      () => claim(feeRateShorsPerVB: 119332, limits: raised),
      throwsKind(SwapErrorKind.txFeeTooHigh),
      reason: 'a fee over the default fee ceiling',
    );

    // A funded value of exactly the money range is accepted.
    expect(
      fee(
        claim(feeRateShorsPerVB: testFeeRate, value: 2000000000000000000),
        2000000000000000000,
      ),
      testClaimFee,
      reason: 'a funded value of types.MaxMoney',
    );
  });

  // The secret is 32 bytes. The template asks OP_SIZE 32 before the hash
  // (htlc/template.go:13 at SDK 6f003755e) and Go's buildSpend takes the
  // secret as a *[32]byte (htlc/spend.go:113), so no other length reaches
  // a signature. A contract over the SHA-256 of a 31- or a 33-byte value is
  // refused as a preimage that does not open it (htlc.ErrPreimage,
  // htlc/spend.go:118-120) before the signer is asked; 32 bytes over the
  // hash of their own are claimed.
  test('TestClaimTakesOnlyA32ByteSecret', () {
    SoqTransaction claim(List<int> secret, Signer s) => buildClaim(
      params: w.p.copyWith(hash: sha256Of(secret)),
      funded: w.funded,
      preimage: secret,
      payToAddress: w.payee.address,
      feeRateShorsPerVB: testFeeRate,
      signer: s,
      signerAddress: w.payee.address,
      verifier: w.verifier,
    );
    for (final length in [31, 33]) {
      final secret = List<int>.filled(length, 0x5a);
      final s = CountingSigner(w.signer);
      expect(
        () => claim(secret, s),
        throwsKind(SwapErrorKind.preimage),
        reason: 'a secret of $length bytes',
      );
      expect(s.signs, 0, reason: 'a secret of $length bytes: signatures');
    }
    final secret = List<int>.filled(32, 0x5a);
    expect(
      claim(secret, w.signer).inputs[0].witness[2],
      secret,
      reason: 'a secret of 32 bytes is item 3 of the claim',
    );
  });

  test('TestBuildersRefuseWhatAFaultySignerReturns', () {
    final boom = StateError('signer unavailable');
    SoqTransaction claim(Signer s, {String? signerAddress}) => buildClaim(
      params: w.p,
      funded: w.funded,
      preimage: w.preimage,
      payToAddress: w.payee.address,
      feeRateShorsPerVB: testFeeRate,
      signer: s,
      signerAddress: signerAddress ?? w.payee.address,
      verifier: w.verifier,
    );
    final wrappedBoom = throwsA(
      isA<SwapException>()
          .having((e) => e.kind, 'kind', SwapErrorKind.signer)
          .having((e) => e.cause, 'cause', same(boom)),
    );
    final cases = <(String, FaultySigner, Matcher)>[
      (
        'a signature over another digest',
        FaultySigner(w.signer, flipDigest: true),
        throwsKind(SwapErrorKind.txSignature),
      ),
      (
        'a signature by another key',
        FaultySigner(w.signer, signAs: w.stranger.address),
        throwsKind(SwapErrorKind.txSignature),
      ),
      (
        'a short signature',
        FaultySigner(w.signer, shortSignature: true),
        throwsKind(SwapErrorKind.spendForm),
      ),
      (
        'the key with a leading zero',
        FaultySigner(
          w.signer,
          otherKey: Uint8List.fromList([0x00, ...w.payee.publicKey]),
        ),
        throwsKind(SwapErrorKind.keySize),
      ),
      (
        "another party's key",
        FaultySigner(w.signer, otherKey: w.stranger.publicKey),
        throwsKind(SwapErrorKind.wrongKey),
      ),
      (
        'an error from sign',
        FaultySigner(w.signer, signError: boom),
        wrappedBoom,
      ),
      (
        'an error from publicKeyFor',
        FaultySigner(w.signer, publicKeyError: boom),
        wrappedBoom,
      ),
    ];
    for (final (name, s, want) in cases) {
      expect(() => claim(s), want, reason: 'claim, $name');
    }
    // A signer that holds the payee's key under a name that is no address:
    // the builder has no network to hold the destination to, and refuses.
    expect(
      () => claim(
        FaultySigner(w.signer, otherKey: w.payee.publicKey),
        signerAddress: 'hot-wallet-key-1',
      ),
      throwsKind(SwapErrorKind.destination),
      reason: 'a signer address that is no address',
    );
    expect(
      () => buildRefund(
        params: w.p,
        funded: w.funded,
        payToAddress: w.payer.address,
        feeRateShorsPerVB: testFeeRate,
        signer: FaultySigner(w.signer, flipDigest: true),
        signerAddress: w.payer.address,
        verifier: w.verifier,
      ),
      throwsKind(SwapErrorKind.txSignature),
      reason: 'refund, a signature over another digest',
    );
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
        (tx) => bumpVout(tx, 0),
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

  test('TestSpendsPayTheDestinationAtTheRateAsked', () {
    final stranger = w.stranger.paymentScript;
    final claim = buildClaim(
      params: w.p,
      funded: w.funded,
      preimage: w.preimage,
      payToAddress: w.stranger.address,
      feeRateShorsPerVB: 3 * testFeeRate,
      signer: w.signer,
      signerAddress: w.payee.address,
      verifier: w.verifier,
    );
    final refund = buildRefund(
      params: w.p,
      funded: w.funded,
      payToAddress: w.stranger.address,
      feeRateShorsPerVB: 7,
      signer: w.signer,
      signerAddress: w.payer.address,
      verifier: w.verifier,
    );
    for (final (name, tr, rate) in [
      ('claim', claim, 3 * testFeeRate),
      ('refund', refund, 7),
    ]) {
      expect(tr.outputs, hasLength(1), reason: name);
      expect(
        tr.outputs[0].scriptPubKey,
        stranger,
        reason: '$name: the output pays the destination named',
      );
      final want = (largestForm(tr).vsize() + feeMarginVBytes) * rate;
      expect(
        testFundedValue - tr.outputs[0].value,
        want,
        reason: '$name at $rate shors/vB: the fee',
      );
      expect(
        () => verifySpend(tr, w.p, testFundedValue, w.verifier),
        returnsNormally,
        reason: '$name: verifySpend',
      );
    }
  });

  // A key that begins 0xff is the node's invalid-key marker, and the node
  // refuses every spend under it. A builder whose signer returns such a key
  // refuses before the signer is asked, whatever the contract commits to.
  test('TestBuildersRefuseTheInvalidKeyMarkerBeforeTheSignerIsAsked', () {
    final invalid = Uint8List.fromList([0xff, ...w.payee.publicKey.sublist(1)]);
    final hash = sha256Of(invalid);
    final p = w.p.copyWith(payeeKeyHash: hash, payerKeyHash: hash);
    final s = CountingSigner(FaultySigner(w.signer, otherKey: invalid));
    expect(
      () => buildClaim(
        params: p,
        funded: w.funded,
        preimage: w.preimage,
        payToAddress: w.payee.address,
        feeRateShorsPerVB: testFeeRate,
        signer: s,
        signerAddress: w.payee.address,
        verifier: w.verifier,
      ),
      throwsKind(SwapErrorKind.invalidPublicKey),
      reason: 'claim',
    );
    expect(
      () => buildRefund(
        params: p,
        funded: w.funded,
        payToAddress: w.payer.address,
        feeRateShorsPerVB: testFeeRate,
        signer: s,
        signerAddress: w.payer.address,
        verifier: w.verifier,
      ),
      throwsKind(SwapErrorKind.invalidPublicKey),
      reason: 'refund',
    );
    expect(s.signs, 0, reason: 'the signer was asked to sign');
  });

  // The key item of a returned transaction is the transaction's own bytes:
  // a change to the signer's list does not change the transaction, and a
  // change to the key item does not change the signer's key.
  test('TestSpendHoldsItsOwnCopyOfTheKey', () {
    for (final (kind, who) in [('claim', w.payee), ('refund', w.payer)]) {
      final own = Uint8List.fromList(who.publicKey);
      final signer = SharingSigner(w.signer, own);
      final tr = kind == 'claim'
          ? buildClaim(
              params: w.p,
              funded: w.funded,
              preimage: w.preimage,
              payToAddress: who.address,
              feeRateShorsPerVB: testFeeRate,
              signer: signer,
              signerAddress: who.address,
              verifier: w.verifier,
            )
          : buildRefund(
              params: w.p,
              funded: w.funded,
              payToAddress: who.address,
              feeRateShorsPerVB: testFeeRate,
              signer: signer,
              signerAddress: who.address,
              verifier: w.verifier,
            );
      own[5] ^= 1;
      expect(
        tr.inputs[0].witness[1],
        who.publicKey,
        reason: "$kind: the key item changed with the signer's list",
      );
      expect(
        () => verifySpend(tr, w.p, testFundedValue, w.verifier),
        returnsNormally,
        reason: "$kind: after the signer's list changed",
      );
      own[5] ^= 1;
      tr.inputs[0].witness[1][7] ^= 1;
      expect(
        own,
        who.publicKey,
        reason: "$kind: the signer's list changed with the key item",
      );
    }
  });

  // Limits a caller raises to the largest int leave no ceiling on the rate,
  // and 1,676 vbytes at 11,006,410,545,172,764 shors a vbyte pass 2^64 by
  // 848 shors. The rate is refused before the product is taken, so no
  // claim is signed with a fee that wrapped.
  test('TestBuildersBoundTheRateBeforeTheProduct', () {
    const most = 0x7fffffffffffffff;
    const raised = FeeLimits(maxFeeShors: most, maxFeeRateShorsPerVB: most);
    expect(
      () => buildClaim(
        params: w.p,
        funded: w.funded,
        preimage: w.preimage,
        payToAddress: w.payee.address,
        feeRateShorsPerVB: 11006410545172764,
        signer: w.signer,
        signerAddress: w.payee.address,
        verifier: w.verifier,
        limits: raised,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
    );
    expect(
      () => buildRefund(
        params: w.p,
        funded: w.funded,
        payToAddress: w.payer.address,
        feeRateShorsPerVB: most,
        signer: w.signer,
        signerAddress: w.payer.address,
        verifier: w.verifier,
        limits: raised,
      ),
      throwsKind(SwapErrorKind.txFeeTooHigh),
    );
  });

  // htlc.VerifySpend wraps every error of keys.Verify in ErrSpendForm
  // (htlc/spend.go:385-388 at SDK 6f003755e). A verifier that throws
  // something other than a SwapException is refused the same way, with
  // what it threw as the cause.
  test('TestVerifySpendWrapsAnyVerifierError', () {
    final thrown = StateError('verifier broke');
    expect(
      () => verifySpend(
        w.claim(),
        w.p,
        testFundedValue,
        _ThrowingVerifier(thrown),
      ),
      throwsA(
        isA<SwapException>()
            .having((e) => e.kind, 'kind', SwapErrorKind.spendForm)
            .having((e) => e.cause, 'cause', same(thrown)),
      ),
    );
  });

  // The outpoint index is checked when the input is built and cannot be
  // set after: a later value outside 32 bits would serialize as another
  // output's index.
  test('TestInputIndexCannotBeSetAfterItIsChecked', () {
    final dynamic input = w.claim().inputs[0];
    expect(() => input.vout = 0x100000001, throwsNoSuchMethodError);
  });
}

/// A [Verifier] that throws [error] in place of an answer.
final class _ThrowingVerifier implements Verifier {
  const _ThrowingVerifier(this.error);

  final Object error;

  @override
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature) =>
      throw error;
}
