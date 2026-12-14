// The helpers of the payment tests of package tx at SDK 6f003755e
// (tx/builder_test.go:14-31, tx/fees_test.go:12-26, tx/network_test.go:25-32,
// tx/payment_floor_test.go:28-37, tx/verify_test.go:20-59,
// tx/witness_test.go:27-44).
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';

import 'mldsa.dart';
import 'world.dart';

/// A transaction id in display order, as a node prints it.
const String displayTxId =
    '0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20';

/// utxo.MaxInputsPerTX: the most inputs a payment with change carries
/// under maxTxLaneWeight.
const int maxInputsPerTx = 25;

/// hash32: 32 bytes of [fill].
Uint8List hash32(int fill) => Uint8List(32)..fillRange(0, 32, fill);

/// tx.ScriptP2WPKH: OP_1, the push of 32 bytes, the program.
Uint8List scriptP2wpkh(List<int> program) =>
    Uint8List.fromList([0x51, 0x20, ...program]);

/// addrFor: the payment address under [hrp] of the program of 32 [fill]
/// bytes.
String addrFor(String hrp, int fill) => encodeBech32m(hrp, 1, hash32(fill));

/// realAddr: a stagenet payment address the builders can decode.
String realAddr(int fill) => addrFor(SoqNetwork.stagenet.hrp, fill);

/// realUTXO: an output of [realAddr] of [fill] at [displayTxId].
Utxo realUtxo(int fill, int vout, int value) =>
    Utxo(txid: displayTxId, vout: vout, value: value, address: realAddr(fill));

/// paid: what [inputs] hold above the outputs of [t], its fee.
int paid(List<Utxo> inputs, SoqTransaction t) {
  var total = 0;
  for (final u in inputs) {
    total += u.value;
  }
  for (final o in t.outputs) {
    total -= o.value;
  }
  return total;
}

/// realKeys: a signer that holds [n] stagenet keys, and the keys, in order.
/// The Go test generates them afresh; here each comes from a seed of one
/// repeated byte, as the world's keys do, so a run repeats.
Future<(HostSigner, List<Party>)> realKeys(int n) async {
  final host = await HostMlDsa44.load();
  final parties = <Party>[];
  for (var i = 0; i < n; i++) {
    for (var first = 0; ; first++) {
      final seed = Uint8List(32)..fillRange(0, 32, 0xb0 + i);
      seed[0] = first;
      final (pk, sk) = host.keypairFromSeed(seed);
      if (pk[0] == 0xff) continue;
      parties.add(
        Party(encodeBech32m(SoqNetwork.stagenet.hrp, 1, sha256Of(pk)), pk, sk),
      );
      break;
    }
  }
  return (HostSigner(host, parties), parties);
}

/// fakeSigner (tx/witness_test.go:27-44): fixed material of the given
/// sizes, so the witness form can be checked without signing.
final class FakeSigner implements Signer {
  const FakeSigner(this.signatureLength, this.publicKeyLength);

  final int signatureLength;
  final int publicKeyLength;

  @override
  Uint8List sign(String address, Uint8List digest) =>
      Uint8List(signatureLength)..fillRange(0, signatureLength, 0xaa);

  @override
  Uint8List publicKeyFor(String address) =>
      Uint8List(publicKeyLength)..fillRange(0, publicKeyLength, 0xbb);
}
