// The fixture of htlc/spend_test.go:23-157: a contract between a payee and a
// payer on the "sq" prefix, a stranger's key on the same prefix, a key on the
// stagenet prefix, the secret, the funded output, and the hand-made spends
// the tests of task 4 read. The builders of task 5 make the same spends; the
// hand-made ones here are the shapes the Go fixture's handSpend writes.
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

/// The fees task 5's builders pay at [testFeeRate] for a lock height from
/// 32,768: a claim and a refund. verifySpend does not read the fee; the
/// values here keep the fixture's spends the ones the builders make.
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
  bool verify(Uint8List publicKey, Uint8List digest, Uint8List signature) =>
      fail('the verifier was asked');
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
  );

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

  /// The funded output: w.funded of the Go fixture.
  final String fundedTxid = '7a' * 32;
  final int fundedVout = 1;
  final int fundedValue = testFundedValue;

  Verifier get verifier => HostVerifier(host);

  Uint8List sign(Party who, List<int> digest) =>
      host.sign(who.secretKey, digest);

  /// A spend before its witness: the funded output in, one output to [to]
  /// of the funded value less [fee], the sequence and the lock time of the
  /// branch.
  SoqTransaction spend({
    required bool claim,
    required Party to,
    required int fee,
  }) {
    final tx = SoqTransaction();
    tx.addInput(
      txid: fundedTxid,
      vout: fundedVout,
      value: fundedValue,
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
    tx.addOutput(fundedValue - fee, to.paymentScript);
    return tx;
  }

  /// handSpend: signs a spend of the contract as it stands in [tx] with any
  /// key of the fixture and any witness shape (spend_test.go:131-157). It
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

  /// w.claim: the payee's claim with the secret, to the payee's address.
  SoqTransaction claim() {
    final tx = spend(claim: true, to: payee, fee: testClaimFee);
    handSpend(tx, payee, preimage: preimage, selector: const [0x01]);
    return tx;
  }

  /// w.refund: the payer's refund, to the payer's address.
  SoqTransaction refund() {
    final tx = spend(claim: false, to: payer, fee: testRefundFee);
    handSpend(tx, payer, selector: const []);
    return tx;
  }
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
