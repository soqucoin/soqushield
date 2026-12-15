// The keys of a regtest run: fresh for each run, from the host library, and
// held nowhere but in the test's memory.
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';

import 'mldsa.dart';
import 'world.dart';

/// A key of the run on [network]: a fresh seed, passed over when its key
/// starts with the node's invalid-key marker.
Party freshKey(
  HostMlDsa44 host,
  Random random, [
  SoqNetwork network = SoqNetwork.regtest,
]) {
  while (true) {
    final seed = Uint8List.fromList([
      for (var i = 0; i < 32; i++) random.nextInt(256),
    ]);
    final (pk, sk) = host.keypairFromSeed(seed);
    if (pk[0] == 0xff) continue;
    return Party(encodeBech32m(network.hrp, 1, sha256Of(pk)), pk, sk);
  }
}
