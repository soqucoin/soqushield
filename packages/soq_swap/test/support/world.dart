// The fixture of htlc/spend_test.go:23-157 and :108-134, :409-446, :815-822:
// a contract between a payee and a payer on the "sq" prefix, a stranger's
// key on the same prefix, a key on the stagenet prefix, the secret, the
// funded output, one signer that holds all four keys, and the test signers
// the Go tests wrap it in. The claim and the refund come from the builders,
// as the Go fixture's do; handSpend writes the shapes the builders refuse
// to make.
import 'dart:convert' show base64, latin1;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'mldsa.dart';

/// One key of the fixture.
final class Party {
  Party(this.address, this.publicKey, this.secretKey)
    : keyHash = sha256Of(publicKey);

  final String address;
  final Uint8List publicKey;
  final Uint8List secretKey;
  final Uint8List keyHash;

  /// The payment script of the party's address: OP_1 and the key hash.
  Uint8List get paymentScript => witnessProgramScript(1, keyHash);
}

const int testFeeRate = 1000;
const int testFundedValue = 5 * 100000000;

/// A three-byte script number, as a mainnet lock is.
const int testLockHeight = 70000;

/// The fees the builders pay at [testFeeRate] for a lock height from
/// 32,768, as [testLockHeight] is: a claim and a refund. The tests that
/// pin the fee rule compute the size themselves; these are the figures the
/// guide names.
const int testClaimFee = 1676000;
const int testRefundFee = 1667000;

/// The host library as the package's [Verifier]. keys.Verify refuses the
/// node's invalid-key marker; so does this.
final class HostVerifier implements Verifier {
  const HostVerifier(this.host);

  final HostMlDsa44 host;

  @override
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature) {
    if (publicKey.length == publicKeySize && publicKey[0] == 0xff) {
      throw const SwapException(
        SwapErrorKind.invalidPublicKey,
        "public key first byte 0xff is the node's invalid-key marker",
      );
    }
    return host.verify(publicKey, digest, signature);
  }
}

/// A [Verifier] the test must not reach: it fails the test when asked. It
/// proves that a refusal comes before the verifier passed in is asked,
/// whatever that verifier would say.
final class NeverAskedVerifier implements Verifier {
  const NeverAskedVerifier();

  @override
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature) {
    // Registered as well as thrown: verifySpend wraps whatever a verifier
    // throws, and the test must fail even when the wrapped refusal matches.
    final failure = TestFailure('the verifier was asked');
    registerException(failure);
    throw failure;
  }
}

/// The keys.Manager of the Go fixture: a [Signer] over the host library
/// that holds the fixture's keys by address and throws for any other.
final class HostSigner implements Signer {
  HostSigner(this.host, Iterable<Party> parties)
    : _parties = {for (final p in parties) p.address: p};

  final HostMlDsa44 host;
  final Map<String, Party> _parties;

  Party _party(String address) {
    final party = _parties[address];
    if (party == null) throw StateError('the signer holds no key for $address');
    return party;
  }

  @override
  Uint8List publicKeyFor(String address) => _party(address).publicKey;

  @override
  Uint8List sign(String address, Uint8List digest) =>
      host.sign(_party(address).secretKey, digest);
}

/// counting (spend_test.go:109-115): a signer that counts what it was
/// asked to sign.
final class CountingSigner implements Signer {
  CountingSigner(this.inner);

  final Signer inner;
  int signs = 0;

  @override
  Uint8List publicKeyFor(String address) => inner.publicKeyFor(address);

  @override
  Uint8List sign(String address, Uint8List digest) {
    signs++;
    return inner.sign(address, digest);
  }
}

/// faulty (spend_test.go:410-446): a signer that does one thing wrong.
final class FaultySigner implements Signer {
  FaultySigner(
    this.inner, {
    this.otherKey,
    this.signAs,
    this.flipDigest = false,
    this.shortSignature = false,
    this.signError,
    this.publicKeyError,
  });

  final Signer inner;

  /// Returned by [publicKeyFor] when set.
  final Uint8List? otherKey;

  /// Signs with this address's key when set.
  final String? signAs;

  /// Signs another digest.
  final bool flipDigest;
  final bool shortSignature;
  final Object? signError;
  final Object? publicKeyError;

  @override
  Uint8List publicKeyFor(String address) {
    if (publicKeyError != null) throw publicKeyError!;
    if (otherKey != null) return otherKey!;
    return inner.publicKeyFor(address);
  }

  @override
  Uint8List sign(String address, Uint8List digest) {
    if (signError != null) throw signError!;
    var d = digest;
    if (flipDigest) {
      d = Uint8List.fromList(digest);
      d[0] ^= 1;
    }
    final signature = inner.sign(signAs ?? address, d);
    return shortSignature
        ? Uint8List.sublistView(signature, 0, signature.length - 1)
        : signature;
  }
}

/// sharing (spend_test.go:816-822): a signer that hands out one list of
/// its own for the key.
final class SharingSigner implements Signer {
  SharingSigner(this.inner, this.key);

  final Signer inner;
  final Uint8List key;

  @override
  Uint8List publicKeyFor(String address) => key;

  @override
  Uint8List sign(String address, Uint8List digest) =>
      inner.sign(address, digest);
}

final class World {
  World._(
    this.host,
    this.payee,
    this.payer,
    this.stranger,
    this.elsewhere,
    this.preimage,
    this.p,
  ) : signer = HostSigner(host, [payee, payer, stranger, elsewhere]);

  /// newWorld: every key from a seed of one repeated byte, as the Go
  /// fixture derives them (spend_test.go:48-76). A seed whose key starts
  /// with the node's invalid-key marker derives nothing; the next first
  /// byte is tried.
  static Future<World> create() async {
    final host = await HostMlDsa44.load();
    Party mk(String hrp, int label) {
      for (var n = 0; ; n++) {
        final seed = Uint8List(32)..fillRange(0, 32, label);
        seed[0] = n;
        final (pk, sk) = host.keypairFromSeed(seed);
        if (pk[0] == 0xff) continue;
        return Party(encodeBech32m(hrp, 1, sha256Of(pk)), pk, sk);
      }
    }

    final preimage = Uint8List.fromList([for (var i = 0; i < 32; i++) i + 1]);
    final payee = mk('sq', 0xa1);
    final payer = mk('sq', 0xa2);
    return World._(
      host,
      payee,
      payer,
      mk('sq', 0xa3),
      mk('ssq', 0xa4),
      preimage,
      V6Params(
        hash: sha256Of(preimage),
        payeeKeyHash: payee.keyHash,
        payerKeyHash: payer.keyHash,
        lockHeight: testLockHeight,
      ),
    );
  }

  final HostMlDsa44 host;
  final Party payee;
  final Party payer;
  final Party stranger;
  final Party elsewhere;
  final Uint8List preimage;
  final V6Params p;

  /// w.m: the one signer that holds all four keys.
  final HostSigner signer;

  /// The funded output: w.funded of the Go fixture.
  final Utxo funded = Utxo(txid: '7a' * 32, vout: 1, value: testFundedValue);

  Verifier get verifier => HostVerifier(host);

  Uint8List sign(Party who, List<int> digest) =>
      host.sign(who.secretKey, digest);

  /// w.claim: the payee's claim with the secret, to the payee's address,
  /// from the builder.
  SoqTransaction claim() => buildClaim(
    params: p,
    funded: funded,
    preimage: preimage,
    payToAddress: payee.address,
    feeRateShorsPerVB: testFeeRate,
    signer: signer,
    signerAddress: payee.address,
    verifier: verifier,
  );

  /// w.refund: the payer's refund, to the payer's address, from the
  /// builder.
  SoqTransaction refund() => buildRefund(
    params: p,
    funded: funded,
    payToAddress: payer.address,
    feeRateShorsPerVB: testFeeRate,
    signer: signer,
    signerAddress: payer.address,
    verifier: verifier,
  );

  /// A spend before its witness, made by hand: the funded output in, one
  /// output to [to] of the funded value less [fee], the sequence and the
  /// lock time of the branch.
  SoqTransaction spend({
    required bool claim,
    required Party to,
    required int fee,
  }) {
    final tx = SoqTransaction();
    tx.addInput(
      txid: funded.txid,
      vout: funded.vout,
      value: funded.value,
      scriptPubKey: p.outputScript(),
      address: to.address,
    );
    if (claim) {
      tx.inputs[0].sequence = claimSequence;
      tx.lockTime = 0;
    } else {
      tx.inputs[0].sequence = refundSequence;
      tx.lockTime = p.lockHeight;
    }
    tx.addOutput(funded.value - fee, to.paymentScript);
    return tx;
  }

  /// handSpend: signs a spend of the contract as it stands in [tx] with any
  /// key of the fixture and any witness shape (spend_test.go:139-156). It
  /// is how the tests make the spends the builders refuse to make.
  void handSpend(
    SoqTransaction tx,
    Party who, {
    List<int>? preimage,
    required List<int> selector,
  }) {
    final script = p.script();
    final digest = sigHashWithScriptCode(tx, 0, script, sigHashAll);
    final signature = sign(who, digest);
    tx.inputs[0].witness = [
      Uint8List.fromList([...signature, sigHashAll]),
      Uint8List.fromList(who.publicKey),
      if (preimage != null) Uint8List.fromList(preimage),
      Uint8List.fromList(selector),
      script,
      Uint8List.fromList([trailerPrefix, ...who.publicKey]),
    ];
  }
}

/// largestForm (relayed_form_test.go:78-84): a copy of a spend with the key
/// item and the trailer at the largest lengths a node relays, the form
/// whose size the builders' fee pays for. The tests size it themselves, so
/// the package's own rule is checked against it and not against itself.
SoqTransaction largestForm(SoqTransaction tx) {
  final c = tx.clone();
  final items = c.inputs[0].witness;
  items[1] = Uint8List.fromList([0x00, ...items[1]]);
  items[items.length - 1] = Uint8List(signatureSize + 1);
  return c;
}

/// witnessBytes (spend_test.go:253-264): the serialized size of one
/// input's witness, the item count and each item with its length prefix.
int witnessBytes(List<Uint8List> items) {
  var n = 1;
  for (final it in items) {
    n += (it.length < 0xfd ? 1 : 3) + it.length;
  }
  return n;
}

/// holdsNoItem (spend_test.go:791): fails when the refusal's text holds any
/// witness item of eight bytes or more in any form a formatter writes:
/// hexadecimal in either case or spaced, a decimal list, a Dart list, base
/// 64, or the raw bytes. Items under eight bytes are left out: a selector
/// or a count is in many texts by chance.
void holdsNoItem(String name, Object error, List<Uint8List> items) {
  final text = error.toString();
  for (final item in items) {
    if (item.length < 8) continue;
    final lower = bytesToHex(item);
    final forms = {
      'hexadecimal': lower,
      'upper-case hexadecimal': lower.toUpperCase(),
      'spaced hexadecimal': [
        for (final b in item) b.toRadixString(16).padLeft(2, '0'),
      ].join(' '),
      'a decimal list': item.join(' '),
      'a Dart list': item.toString(),
      'base 64': base64.encode(item),
      'the raw bytes': latin1.decode(item, allowInvalid: true),
    };
    forms.forEach((form, written) {
      if (text.contains(written)) {
        fail('$name: the refusal holds a witness item as $form: $error');
      }
    });
  }
}
