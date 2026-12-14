// Node-derived key vectors, keys/node_vectors_test.go:20-45 at SDK 6f003755e
// (the 2026-09-03 review). Public keys come from FIPS 204 KeyGen_internal on
// the seed, through the host library; the witness program and both
// addresses were produced by the node's own EncodeDilithiumAddress,
// DecodeDestination and GetScriptForDestination linked from the node build,
// not by the SDK. If the port ever disagrees with these, the port is wrong.
import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';
import 'support/mldsa.dart';

Uint8List seedBytes(int b) => Uint8List(32)..fillRange(0, 32, b);

typedef NodeVector = ({
  String name,
  Uint8List seed,
  String program,
  String sq,
  String ssq,
});

final List<NodeVector> nodeVectors = [
  (
    name: 'zero seed',
    seed: seedBytes(0x00),
    program: 'eb4e7302842153b0fa19e8620739ad258af4929c26dd89079a7ec7d4282208e1',
    sq: 'sq1pad88xq5yy9fmp7seap3qwwddyk90fy5uymwcjpu60mrag2pzprssvu8yzx',
    ssq: 'ssq1pad88xq5yy9fmp7seap3qwwddyk90fy5uymwcjpu60mrag2pzprssak92hv',
  ),
  (
    name: '0x01 seed',
    seed: seedBytes(0x01),
    program: 'bc7f72c940225e3998067ebef1d7cd2cad938de8f70b34c515a81d9efacac204',
    sq: 'sq1ph3lh9j2qyf0rnxqx06l0r47d9jke8r0g7u9nf3g44qwea7k2cgzq4ywnrx',
    ssq: 'ssq1ph3lh9j2qyf0rnxqx06l0r47d9jke8r0g7u9nf3g44qwea7k2cgzqywvakv',
  ),
  (
    name: 'sha256(soqucoin)',
    seed: sha256Of(utf8.encode('soqucoin')),
    program: 'ec671f444afa19d8ee919c21c76fd2fbda2d17dc173fe75e94c2fdbea5ef366b',
    sq: 'sq1pa3n373z2lgva3m53nssuwm7jl0dz697uzul7wh55ct7maf00xe4s2m80fs',
    ssq: 'ssq1pa3n373z2lgva3m53nssuwm7jl0dz697uzul7wh55ct7maf00xe4sm39pu6',
  ),
  (
    name: 'sha256(nonkyc)',
    seed: sha256Of(utf8.encode('nonkyc')),
    program: '93a1a51925ca42babd7c83dfccd6479cb7ea6a6d396f14960375c882c02221c8',
    sq: 'sq1pjws62xf9efpt40tus00ue4j8njm756nd89h3f9srwhyg9spzy8yqxwzy6t',
    ssq: 'ssq1pjws62xf9efpt40tus00ue4j8njm756nd89h3f9srwhyg9spzy8yqhyq20p',
  ),
];

void main() {
  late final HostMlDsa44 host;
  setUpAll(() async {
    host = await HostMlDsa44.load();
  });

  test('TestAddressDerivationMatchesNodeVectors', () {
    for (final v in nodeVectors) {
      final (pk, _) = host.keypairFromSeed(v.seed);
      final program = v6KeyHash(pk);
      expect(
        bytesToHex(program),
        v.program,
        reason: '${v.name}: witness program',
      );
      for (final (hrp, want) in [('sq', v.sq), ('ssq', v.ssq)]) {
        final got = encodeBech32m(hrp, 1, program);
        expect(got, want, reason: '${v.name}/$hrp: address');
        expect(
          bytesToHex(scriptFor(got)),
          '5120${v.program}',
          reason: '${v.name}/$hrp: scriptPubKey',
        );
      }
    }
  });

  // keys/node_vectors_test.go:47-63 and :106-124: a seed whose FIPS 204
  // public key begins with 0xff, the node's invalid-key marker. The node's
  // verdict for this key: CPubKey::IsValid = false. The Go test checks that
  // AddressFor refuses it; here the key hash does.
  test('TestImportRejectsInvalidMarkerKey', () {
    final seed = sha256Of(utf8.encode('soqucoin-ff-143'));
    final (pk, _) = host.keypairFromSeed(seed);
    expect(
      pk[0],
      0xff,
      reason: 'vector drift: the marker seed gives a key that begins 0xff',
    );
    expect(() => v6KeyHash(pk), throwsKind(SwapErrorKind.invalidPublicKey));
  });

  test('the host library signs and verifies with the raw key', () {
    final (pk, sk) = host.keypairFromSeed(seedBytes(0x01));
    expect(pk.length, publicKeySize);
    expect(sk.length, secretKeySize);
    final digest = sha256Of(utf8.encode('withdrawal'));
    final sig = host.sign(sk, digest);
    expect(sig.length, signatureSize);
    expect(host.verify(pk, digest, sig), isTrue);
    final other = Uint8List.fromList(digest);
    other[0] ^= 0x01;
    expect(host.verify(pk, other, sig), isFalse);
  });
}
