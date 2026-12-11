// The node-produced vectors, copied from the Soqucoin SDK and pinned by
// checksum. The SDK commit and each file's SHA-256 at it are the contract:
// when a copy drifts, these tests fail. A vector is never edited to make a
// test pass; when the port and a vector disagree, the port is wrong.
import 'dart:io';
import 'dart:isolate';

import 'package:hashlib/hashlib.dart';
import 'package:test/test.dart';

/// The SDK commit the vector copies are taken from.
const String sdkCommit = '23357ba35';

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

/// Every entry under [dir], at any depth and without following links, as a
/// path relative to [dir]. A directory, a link and a nested file are entries
/// too, so that nothing under test/vectors escapes the inventory check.
Set<String> entriesUnder(Directory dir) {
  final separator = Platform.pathSeparator;
  final prefix = dir.path.endsWith(separator)
      ? dir.path
      : '${dir.path}$separator';
  return dir
      .listSync(recursive: true, followLinks: false)
      .map(
        (entry) => entry.path.startsWith(prefix)
            ? entry.path.substring(prefix.length)
            : entry.path,
      )
      .toSet();
}

void main() {
  late final Directory dir;
  setUpAll(() async {
    dir = await vectorsDirectory();
  });

  group('the vector copies are the SDK files at $sdkCommit', () {
    for (final MapEntry(key: name, value: pin) in pinnedVectors.entries) {
      test('$name is ${pin.sdkPath}', () {
        final bytes = File('${dir.path}/$name').readAsBytesSync();
        expect(
          sha256.convert(bytes).hex(),
          pin.sha256,
          reason: '$name differs from ${pin.sdkPath} at SDK $sdkCommit',
        );
      });
    }
  });

  test('test/vectors holds the pinned files and no other', () {
    expect(
      entriesUnder(dir),
      pinnedVectors.keys.toSet(),
      reason: 'every entry under test/vectors, at any depth, is a pinned file',
    );
  });

  test('the inventory lists a nested file and its directory', () {
    final temp = Directory.systemTemp.createTempSync('soq_swap_vectors_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final separator = Platform.pathSeparator;
    File('${temp.path}${separator}pinned.json').writeAsStringSync('{}');
    Directory('${temp.path}${separator}extra').createSync();
    File('${temp.path}${separator}extra${separator}new.json')
        .writeAsStringSync('{}');
    expect(entriesUnder(temp), {
      'pinned.json',
      'extra',
      'extra${separator}new.json',
    });
  });
}
