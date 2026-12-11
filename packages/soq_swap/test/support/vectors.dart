// The node-produced vectors, copied from the Soqucoin SDK and pinned by
// checksum, and the loaders the tests share. The SDK commit and each file's
// SHA-256 at it are the contract: a loader refuses a copy that drifted, as
// every Go loader of a vector file does. A vector is never edited to make a
// test pass; when the port and a vector disagree, the port is wrong.
import 'dart:convert' show json, utf8;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:hashlib/hashlib.dart';
import 'package:soq_swap/soq_swap.dart';

/// The SDK commit the vector copies are taken from, release v0.8.0.
const String sdkCommit = '6f003755e';

/// Each copy under test/vectors: its path in the SDK and its SHA-256 at
/// [sdkCommit].
const Map<String, ({String sdkPath, String sha256})> pinnedVectors = {
  'regtest_spends.json': (
    sdkPath: 'htlc/testdata/regtest_spends.json',
    sha256: '63cd4e14b4bc7b9006811ba1be6819fd39e9c70a1db041c65e47f4132c57515e',
  ),
  'witness_address_vectors.json': (
    sdkPath: 'address/testdata/witness_address_vectors.json',
    sha256: '8a1666fbdf4f8675aa34a6a54125de949b6bba2ebb7de49fffc7514b49fa4c4b',
  ),
  'sighash_node_vector.json': (
    sdkPath: 'tx/testdata/sighash_node_vector.json',
    sha256: '9538c940174dba87a9f581f93737eb47ca1b0c2ad9a0fa35684446638289076f',
  ),
};

/// The directory of the vector copies, found from the package itself so that
/// the tests pass from any working directory. Under `dart test` in the
/// package the package resolves; under a run from the app's root it does
/// not (flutter test does not support the lookup, and the root resolves no
/// soq_swap), and the copies are then found from the working directory.
Future<Directory> vectorsDirectory() async {
  Uri? lib;
  try {
    lib = await Isolate.resolvePackageUri(
      Uri.parse('package:soq_swap/soq_swap.dart'),
    );
  } on UnsupportedError {
    lib = null;
  }
  if (lib != null) {
    final packageRoot = File.fromUri(lib).parent.parent;
    return Directory('${packageRoot.path}/test/vectors');
  }
  for (final relative in ['test/vectors', 'packages/soq_swap/test/vectors']) {
    final dir = Directory(relative);
    if (dir.existsSync()) return dir;
  }
  throw StateError('test/vectors not found from ${Directory.current.path}');
}

/// The bytes of the pinned copy [name], once its SHA-256 matches the pin.
Future<Uint8List> vectorBytes(String name) async {
  final pin = pinnedVectors[name];
  if (pin == null) throw ArgumentError.value(name, 'name', 'is not pinned');
  final dir = await vectorsDirectory();
  final bytes = File('${dir.path}/$name').readAsBytesSync();
  final got = sha256.convert(bytes).hex();
  if (got != pin.sha256) {
    throw StateError(
      '$name has SHA-256 $got, want ${pin.sha256}: the file is a copy of '
      '${pin.sdkPath} at SDK $sdkCommit and is replaced as a whole',
    );
  }
  return bytes;
}

/// Each refusal reason of the witness address vectors and the kind
/// [decodeWitnessV6] refuses it with (address/witness_address_vectors_test.go,
/// reasonClass). A reason is the first check a string fails, in the order
/// the file's description lists them.
const Map<String, SwapErrorKind> reasonKind = {
  'empty': SwapErrorKind.invalidLength,
  'whitespace': SwapErrorKind.invalidChar,
  'mixed_case': SwapErrorKind.invalidChar,
  'length_over_90': SwapErrorKind.invalidLength,
  'separator_missing': SwapErrorKind.invalidHrp,
  'prefix_empty': SwapErrorKind.invalidHrp,
  'checksum_short': SwapErrorKind.invalidLength,
  'character': SwapErrorKind.invalidChar,
  'checksum_bech32': SwapErrorKind.invalidChecksum,
  'checksum': SwapErrorKind.invalidChecksum,
  'prefix': SwapErrorKind.invalidHrp,
  'version': SwapErrorKind.unsupportedWitnessVersion,
  'padding': SwapErrorKind.invalidPadding,
  'program_length': SwapErrorKind.invalidLength,
};

/// A row of the vectors' `valid` list.
typedef ValidVector = ({
  String prefix,
  int version,
  Uint8List program,
  String address,
});

/// A row of the vectors' `invalid` list.
typedef InvalidVector = ({
  String prefix,
  int version,
  String address,
  String reason,
});

/// witness_address_vectors.json, the file shared with the node.
final class WitnessAddressVectors {
  const WitnessAddressVectors({
    required this.description,
    required this.networks,
    required this.valid,
    required this.invalid,
  });

  final List<String> description;
  final Map<String, String> networks;
  final List<ValidVector> valid;
  final List<InvalidVector> invalid;
}

/// Refuses an object with a field the Go reader does not know
/// (json.Decoder.DisallowUnknownFields).
Map<String, Object?> _fields(Object? value, Set<String> known, String what) {
  final map = value as Map<String, Object?>;
  final unknown = map.keys.where((k) => !known.contains(k)).toList();
  if (unknown.isNotEmpty) {
    throw FormatException('$what has unknown fields $unknown');
  }
  return map;
}

/// The witness address vectors, read from the pinned copy.
Future<WitnessAddressVectors> loadWitnessAddressVectors() async {
  final raw = await vectorBytes('witness_address_vectors.json');
  final set = _fields(json.decode(utf8.decode(raw)), const {
    'description',
    'networks',
    'valid',
    'invalid',
  }, 'the vector set');
  return WitnessAddressVectors(
    description: (set['description'] as List).cast<String>(),
    networks: (set['networks'] as Map).cast<String, String>(),
    valid: [
      for (final row in set['valid'] as List)
        () {
          final v = _fields(row, const {
            'prefix',
            'version',
            'program',
            'address',
          }, 'a valid vector');
          return (
            prefix: v['prefix'] as String,
            version: v['version'] as int,
            program: hexToBytes(v['program'] as String),
            address: v['address'] as String,
          );
        }(),
    ],
    invalid: [
      for (final row in set['invalid'] as List)
        () {
          final v = _fields(row, const {
            'prefix',
            'version',
            'address',
            'reason',
          }, 'an invalid vector');
          return (
            prefix: v['prefix'] as String,
            version: v['version'] as int,
            address: v['address'] as String,
            reason: v['reason'] as String,
          );
        }(),
    ],
  );
}

/// A spend of regtest_spends.json: one claim and one refund that a node
/// accepted and mined (htlc/regtest_vectors_test.go:31-46).
typedef MinedSpend = ({
  String kind,
  Uint8List hash,
  Uint8List payeeHash,
  Uint8List payerHash,
  int lockHeight,
  String fundedTxid,
  int fundedVout,
  int fundedValue,
  int outputValue,
  Uint8List outputScript,
  List<Uint8List> witness,
  String txid,
  String raw,
  int minedAtHeight,
});

/// The two mined spends, the claim first, from the pinned copy
/// (loadMinedSpends).
Future<List<MinedSpend>> loadMinedSpends() async {
  final raw = await vectorBytes('regtest_spends.json');
  final file = json.decode(utf8.decode(raw)) as Map<String, Object?>;
  final source = file['source'] as String? ?? '';
  final spends = [
    for (final row in file['spends'] as List)
      () {
        final m = row as Map<String, Object?>;
        return (
          kind: m['kind'] as String,
          hash: hexToBytes(m['hash'] as String),
          payeeHash: hexToBytes(m['payee_hash'] as String),
          payerHash: hexToBytes(m['payer_hash'] as String),
          lockHeight: m['lock_height'] as int,
          fundedTxid: m['funded_txid'] as String,
          fundedVout: m['funded_vout'] as int,
          fundedValue: m['funded_value'] as int,
          outputValue: m['output_value'] as int,
          outputScript: hexToBytes(m['output_script'] as String),
          witness: [
            for (final item in m['witness'] as List) hexToBytes(item as String),
          ],
          txid: m['txid'] as String,
          raw: m['raw'] as String,
          minedAtHeight: m['mined_at_height'] as int,
        );
      }(),
  ];
  if (source.isEmpty ||
      spends.length != 2 ||
      spends[0].kind != 'claim' ||
      spends[1].kind != 'refund') {
    throw StateError(
      'fixture shape: source "$source", ${spends.length} spends',
    );
  }
  return spends;
}

/// An input of sighash_node_vector.json.
typedef NodeVectorInput = ({
  String txid,
  int vout,
  int value,
  int sequence,
  Uint8List scriptPubKey,
});

/// An output of sighash_node_vector.json.
typedef NodeVectorOutput = ({int value, Uint8List scriptPubKey});

/// sighash_node_vector.json: a two-input payment the node built, signed and
/// serialized itself (tx/sighash_node_test.go:41-68).
final class NodeVector {
  const NodeVector({
    required this.description,
    required this.nodeSource,
    required this.seedLabel,
    required this.seed,
    required this.packedSha256,
    required this.program,
    required this.addressSq,
    required this.version,
    required this.lockTime,
    required this.inputs,
    required this.outputs,
    required this.digests,
    required this.witness,
    required this.txid,
    required this.signedTx,
  });

  final String description;
  final String nodeSource;
  final String seedLabel;
  final Uint8List seed;
  final String packedSha256;
  final String program;
  final String addressSq;
  final int version;
  final int lockTime;
  final List<NodeVectorInput> inputs;
  final List<NodeVectorOutput> outputs;
  final List<String> digests;
  final List<List<Uint8List>> witness;
  final String txid;
  final String signedTx;
}

/// The node vector, from the pinned copy (loadNodeVector).
Future<NodeVector> loadNodeVector() async {
  final raw = await vectorBytes('sighash_node_vector.json');
  final v = json.decode(utf8.decode(raw)) as Map<String, Object?>;
  final key = v['key'] as Map<String, Object?>;
  final vector = NodeVector(
    description: v['description'] as String,
    nodeSource: v['node_source'] as String,
    seedLabel: key['seed_label'] as String,
    seed: hexToBytes(key['seed'] as String),
    packedSha256: key['packed_sha256'] as String,
    program: key['program'] as String,
    addressSq: key['address_sq'] as String,
    version: v['version'] as int,
    lockTime: v['locktime'] as int,
    inputs: [
      for (final row in v['inputs'] as List)
        () {
          final i = row as Map<String, Object?>;
          return (
            txid: i['txid'] as String,
            vout: i['vout'] as int,
            value: i['value'] as int,
            sequence: i['sequence'] as int,
            scriptPubKey: hexToBytes(i['script_pubkey'] as String),
          );
        }(),
    ],
    outputs: [
      for (final row in v['outputs'] as List)
        () {
          final o = row as Map<String, Object?>;
          return (
            value: o['value'] as int,
            scriptPubKey: hexToBytes(o['script_pubkey'] as String),
          );
        }(),
    ],
    digests: (v['digests'] as List).cast<String>(),
    witness: [
      for (final stack in v['witness'] as List)
        [for (final item in stack as List) hexToBytes(item as String)],
    ],
    txid: v['txid'] as String,
    signedTx: v['signed_tx'] as String,
  );
  if (vector.inputs.length != 2 ||
      vector.outputs.length != 2 ||
      vector.digests.length != 2 ||
      vector.witness.length != 2) {
    throw StateError(
      'fixture shape: ${vector.inputs.length} inputs, '
      '${vector.outputs.length} outputs, ${vector.digests.length} digests, '
      '${vector.witness.length} witnesses',
    );
  }
  return vector;
}
