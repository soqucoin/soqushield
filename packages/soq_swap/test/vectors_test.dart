// The pinned vector copies: each file's SHA-256 is the one recorded at the
// SDK commit, and test/vectors holds those files and no other.
import 'dart:io';

import 'package:hashlib/hashlib.dart';
import 'package:test/test.dart';

import 'support/vectors.dart';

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
    File(
      '${temp.path}${separator}extra${separator}new.json',
    ).writeAsStringSync('{}');
    expect(entriesUnder(temp), {
      'pinned.json',
      'extra',
      'extra${separator}new.json',
    });
  });
}
