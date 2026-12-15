// The template, htlc/template_test.go at SDK 6f003755e: one test here per
// Go test, under the Go test's name. The last four tests have no Go twin:
// they pin, from the SDK's code, what Go's types hold and Dart's do not.
import 'dart:typed_data';

import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/matchers.dart';

/// The node's vector: src/test/lightning_script_tests.cpp, b1_script_vectors,
/// at soqucoin a9692212d. The hash is 32 bytes of 0xab, the payee's key hash
/// 32 of 0x55, the payer's 32 of 0x66, the lock height 500, and the node
/// asserts the script's hex with BOOST_CHECK_EQUAL.
const String nodeVectorHex =
    '6382012088a820abababababababababababababababababababababababababababababababab88205555555555555555555555555555555555555555555555555555555555555555b6516702f401b175206666666666666666666666666666666666666666666666666666666666666666b65168';

Uint8List filled(int byte) => Uint8List(32)..fillRange(0, 32, byte);

V6Params nodeVectorParams() => V6Params(
  hash: filled(0xab),
  payeeKeyHash: filled(0x55),
  payerKeyHash: filled(0x66),
  lockHeight: 500,
);

/// [script] with the bytes from [from] to [to] replaced by [replacement].
Uint8List splice(
  List<int> script,
  int from,
  int to, [
  List<int> replacement = const [],
]) => Uint8List.fromList([
  ...script.sublist(0, from),
  ...replacement,
  ...script.sublist(to),
]);

void main() {
  test('TestScriptIsTheNodeVector', () {
    final want = hexToBytes(nodeVectorHex);
    expect(want.length, 117, reason: "the node's vector is 117 bytes");
    final got = nodeVectorParams().script();
    expect(
      bytesToHex(got),
      bytesToHex(want),
      reason: "the script differs from the node's vector",
    );
    expect(
      V6Params.parseScript(want),
      nodeVectorParams(),
      reason: "parseScript read other parameters from the node's vector",
    );
  });

  // The lock height is a script number of one to four bytes, written as a
  // data push. The node asserts the template at one height, 500, so the
  // bytes below are pinned by the SDK alone until the node carries a vectors
  // file for them: each row is the push as the node's CScriptNum serializer
  // writes the number (little-endian, a zero byte added when the top bit of
  // the last byte is set), worked out by hand. The heights are the edges of
  // each length, the two sides of the OP_1 to OP_16 range that another
  // builder would write as one opcode, and the two sides of 65,536, where
  // the three-byte form stops carrying the added zero.
  test('TestLockHeightPushAtTheBoundaryHeights', () {
    const cases = [
      (1, '0101'),
      (16, '0110'),
      (17, '0111'),
      (127, '017f'),
      (128, '028000'),
      (255, '02ff00'),
      (256, '020001'),
      (32767, '02ff7f'),
      (32768, '03008000'),
      (65535, '03ffff00'),
      (65536, '03000001'),
      (8388607, '03ffff7f'),
      (8388608, '0400008000'),
      (499999999, '04ff64cd1d'),
    ];
    for (final (height, pushHex) in cases) {
      final p = nodeVectorParams().copyWith(lockHeight: height);
      final script = p.script();
      final push = hexToBytes(pushHex);
      expect(
        script.length,
        115 + push.length - 1,
        reason: 'height $height: script length',
      );
      expect(
        script.sublist(76, 76 + push.length),
        push,
        reason: 'height $height: push',
      );
      expect(
        script[76 + push.length],
        0xb1,
        reason:
            'height $height: the byte after the push is '
            'OP_CHECKLOCKTIMEVERIFY',
      );
      expect(
        V6Params.parseScript(script),
        p,
        reason: 'height $height: parseScript',
      );
    }
  });

  test('TestValidateHoldsTheLockHeightToABlockHeight', () {
    for (final h in [1, 2, 500, maxLockHeight]) {
      final p = nodeVectorParams().copyWith(lockHeight: h);
      expect(p.validate, returnsNormally, reason: 'height $h refused');
    }
    for (final h in [0, maxLockHeight + 1, 500000001, 1 << 31, (1 << 32) - 1]) {
      final p = nodeVectorParams().copyWith(lockHeight: h);
      const kind = SwapErrorKind.lockHeight;
      expect(p.validate, throwsKind(kind), reason: 'height $h: validate');
      expect(p.script, throwsKind(kind), reason: 'height $h: script');
      expect(p.outputScript, throwsKind(kind), reason: 'height $h: output');
      expect(
        () => p.address('sq'),
        throwsKind(kind),
        reason: 'height $h: address',
      );
    }
  });

  // Each script is a contract another builder could write, or the template
  // with one thing changed. Each is another script with another output,
  // which this package does not build and does not spend. Some of them a
  // node spends on the swap's own terms: the lock height as OP_5, OP_NOTIF
  // for OP_IF and the two branches exchanged.
  test('TestParseScriptRefusesWhatIsNotTheTemplate', () {
    final v = hexToBytes(nodeVectorHex);
    // The lock height push 01 05 at offset 76.
    final five = nodeVectorParams().copyWith(lockHeight: 5).script();

    final cases = <String, List<int>>{
      'nil': Uint8List(0),
      'empty': Uint8List(0),
      'one byte short': v.sublist(0, v.length - 1),
      'one trailing byte': [...v, 0x00],
      'OP_HASH160 for the hashlock': splice(v, 5, 6, [0xa9]),
      'OP_HASH256 for the hashlock': splice(v, 5, 6, [0xaa]),
      'OP_CHECKSIG on the claim branch': splice(v, 73, 74, [0xac]),
      'OP_CHECKSIG on the refund branch': splice(v, 114, 115, [0xac]),
      'a relative lock': splice(v, 79, 80, [0xb2]),
      'no length check on the secret': splice(v, 1, 5),
      'a length check of 33': splice(v, 3, 4, [0x21]),
      'OP_NOTIF for OP_IF': splice(v, 0, 1, [0x64]),
      'OP_0 for the final OP_1': splice(v, 115, 116, [0x00]),
      'a 20-byte hash': splice(v, 6, 39, [0x14, ...List.filled(20, 0)]),
      'a key in place of the key hash': splice(v, 40, 73, [
        0x4d,
        0x20,
        0x05,
        ...List.filled(1312, 0),
      ]),
      'the lock height as OP_5': splice(five, 76, 78, [0x55]),
      'the lock height with a spare zero': splice(five, 76, 78, [
        0x02,
        0x05,
        0x00,
      ]),
      'the lock height negative': splice(five, 76, 78, [0x01, 0x85]),
      'the lock height zero': splice(five, 76, 78, [0x01, 0x00]),
      'the lock height as an empty push': splice(five, 76, 78, [0x00]),
      'a three-byte height, no added zero': splice(v, 76, 79, [
        0x02,
        0x00,
        0x80,
      ]),
      'a negative three-byte height': splice(v, 76, 79, [
        0x03,
        0x00,
        0x80,
        0x80,
      ]),
      'a time for the lock': splice(v, 76, 79, [0x04, 0x00, 0x65, 0xcd, 0x1d]),
      'a five-byte lock': splice(v, 76, 79, [
        0x05,
        0x00,
        0x65,
        0xcd,
        0x1d,
        0x00,
      ]),
      'a four-byte lock with the sign set': splice(v, 76, 79, [
        0x04,
        0x00,
        0x65,
        0xcd,
        0x9d,
      ]),
      'the branches exchanged': [
        0x63,
        ...v.sublist(76, 116),
        0x67,
        ...v.sublist(1, 75),
        0x68,
      ],
    };
    for (final MapEntry(key: name, value: script) in cases.entries) {
      expect(
        () => V6Params.parseScript(script),
        throwsKind(SwapErrorKind.notTemplate),
        reason: '$name: parseScript did not refuse with notTemplate',
      );
    }
  });

  // Every single-byte change of the node's vector is either refused, or is
  // the template of other parameters: the script built again from what
  // parseScript returned is the changed script. No change at a byte that is
  // not part of a parameter is accepted.
  test('TestParseScriptOnEverySingleByteChangeOfTheVector', () {
    final v = hexToBytes(nodeVectorHex);
    bool parameter(int i) =>
        (i >= 7 && i < 39) ||
        (i >= 41 && i < 73) ||
        (i >= 77 && i < 79) ||
        (i >= 82 && i < 114);
    var accepted = 0;
    for (var i = 0; i < v.length; i++) {
      for (var b = 0; b < 256; b++) {
        if (b == v[i]) continue;
        final changed = Uint8List.fromList(v);
        changed[i] = b;
        final V6Params p;
        try {
          p = V6Params.parseScript(changed);
        } on SwapException catch (e) {
          if (!e.isKind(SwapErrorKind.notTemplate)) {
            fail('offset $i, byte $b: $e does not wrap notTemplate');
          }
          if (parameter(i) && (i < 77 || i >= 79)) {
            fail(
              'offset $i, byte $b: a change inside a 32-byte parameter '
              'is refused: $e',
            );
          }
          continue;
        }
        accepted++;
        if (!parameter(i)) {
          fail('offset $i, byte $b: accepted a change outside the parameters');
        }
        if (!bytesEqual(p.script(), changed)) {
          fail(
            'offset $i, byte $b: the parameters returned do not build the '
            'script given',
          );
        }
        if (p == nodeVectorParams()) {
          fail(
            "offset $i, byte $b: a changed script gave the vector's "
            'parameters',
          );
        }
      }
    }
    // 96 parameter bytes take any value: 96 x 255. Of the two height bytes
    // (f4 01), the low byte takes any other value (255) and the high byte
    // any value from 00 to 7f but its own (127): f4 00 is 244, whose one
    // byte has the top bit set and so carries the added zero, and 80 up
    // sets the sign.
    expect(accepted, 96 * 255 + 255 + 127);
  });

  test('TestOutputScriptAndAddressCommitToTheScript', () {
    final p = nodeVectorParams();
    final script = p.script();
    final program = sha256Of(script);

    final out = p.outputScript();
    expect(out, [
      0x56,
      0x20,
      ...program,
    ], reason: "the output script is OP_6 and the script's SHA-256");
    expect(out, scriptWitnessV6(program));

    for (final hrp in ['sq', 'ssq']) {
      final addr = p.address(hrp);
      expect(
        decodeWitnessV6(hrp, addr),
        program,
        reason: '$hrp: the address decodes to the program',
      );
      // The address is not a payment address: no function that takes one
      // accepts it.
      expect(
        () => scriptFor(addr),
        throwsA(isA<SwapException>()),
        reason: "$hrp: scriptFor accepts the contract's address",
      );
    }
    expect(
      () => p.address('bc'),
      throwsKind(SwapErrorKind.invalidHrp),
      reason: 'an address under a prefix of no network',
    );

    // One changed parameter is another output.
    final other = p.copyWith(lockHeight: p.lockHeight + 1).outputScript();
    expect(
      bytesEqual(out, other),
      isFalse,
      reason: 'two lock heights give one output script',
    );
  });

  test('TestKeyHashTakesTheRawKeyOnly', () {
    final key = Uint8List(1312)..fillRange(0, 1312, 0x07);
    expect(v6KeyHash(key), sha256Of(key));
    for (final n in [0, 32, 1311, 1313, 2420]) {
      expect(
        () => v6KeyHash(Uint8List(n)),
        throwsKind(SwapErrorKind.keySize),
        reason: 'a key of $n bytes',
      );
    }
    expect(() => v6KeyHash(const []), throwsKind(SwapErrorKind.keySize));
    // The node reads a first byte of 0xff as its invalid-key marker and
    // refuses every spend under such a key (src/pubkey.h, CPubKey::GetLen).
    final marker = Uint8List.fromList(key);
    marker[0] = 0xff;
    expect(() => v6KeyHash(marker), throwsKind(SwapErrorKind.invalidPublicKey));
    marker[0] = 0xfe;
    expect(() => v6KeyHash(marker), returnsNormally);
    // An Int8List holds the byte 0xff as -1, which a copy into a Uint8List
    // would turn back into 0xff after the marker check had passed.
    final signed = Int8List(1312)..fillRange(0, 1312, 0x07);
    signed[0] = -1;
    expect(() => v6KeyHash(signed), throwsKind(SwapErrorKind.keySize));
    expect(
      () => v6KeyHash([0x107, ...key.sublist(1)]),
      throwsKind(SwapErrorKind.keySize),
    );
    // A plain list of bytes is taken, 0 and 255 included.
    final plain = <int>[0x00, 0xff, ...key.sublist(2)];
    expect(v6KeyHash(plain), sha256Of(Uint8List.fromList(plain)));
  });

  // tx.ScriptWitnessV6 (tx/witness_v6.go:36-45 at SDK 6f003755e) refuses a
  // program of 0, 31 or 33 bytes with ErrWitnessProgramSize and writes
  // OP_6, a 32-byte push and the program for 32 bytes. The expected script
  // is the one it returns at that commit for the bytes 1 to 32.
  test('TestScriptWitnessV6TakesOnly32Bytes', () {
    for (final n in [0, 31, 33]) {
      expect(
        () => scriptWitnessV6(Uint8List(n)),
        throwsKind(SwapErrorKind.witnessProgramSize),
        reason: 'a program of $n bytes',
      );
    }
    expect(
      bytesToHex(scriptWitnessV6([for (var i = 1; i <= 32; i++) i])),
      '5620'
      '0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20',
    );
  });

  // Go's Params holds the hash and the two key hashes as [32]byte values
  // (htlc/template.go:113-119 at SDK 6f003755e): no other length can be
  // set, and a caller's later write cannot reach them. Here a field of 31
  // or 33 bytes is refused, and a field cannot be written.
  test('TestParamsFieldsAre32BytesAndCannotBeWritten', () {
    for (final n in [31, 33]) {
      final field = Uint8List(n);
      for (final (name, build) in <(String, V6Params Function())>[
        ('hash', () => nodeVectorParams().copyWith(hash: field)),
        (
          'payeeKeyHash',
          () => nodeVectorParams().copyWith(payeeKeyHash: field),
        ),
        (
          'payerKeyHash',
          () => nodeVectorParams().copyWith(payerKeyHash: field),
        ),
      ]) {
        expect(build, throwsArgumentError, reason: '$name of $n bytes');
      }
    }
    // 0x1ab is no byte: a copy into a Uint8List would keep 0xab.
    final wide = List<int>.filled(32, 0x1ab);
    for (final (name, build) in <(String, V6Params Function())>[
      ('hash', () => nodeVectorParams().copyWith(hash: wide)),
      ('payeeKeyHash', () => nodeVectorParams().copyWith(payeeKeyHash: wide)),
      ('payerKeyHash', () => nodeVectorParams().copyWith(payerKeyHash: wide)),
    ]) {
      expect(build, throwsArgumentError, reason: '$name holding 0x1ab');
    }
    final edges = [0x00, 0xff, ...List<int>.filled(30, 0x80)];
    expect(nodeVectorParams().copyWith(hash: edges).hash, edges);
    final p = nodeVectorParams();
    for (final (name, field) in [
      ('hash', p.hash),
      ('payeeKeyHash', p.payeeKeyHash),
      ('payerKeyHash', p.payerKeyHash),
    ]) {
      expect(
        () => field[0] = 0,
        throwsUnsupportedError,
        reason: 'a write to $name',
      );
    }
    expect(bytesToHex(p.script()), nodeVectorHex);
  });

  // A time in place of the lock height: ParseScript wraps the refusal of
  // the rebuilt script in ErrNotTemplate, so errors.Is holds for both
  // ErrNotTemplate and ErrLockHeight (htlc/template.go:247-249 at SDK
  // 6f003755e; both hold on this script at that commit).
  test('TestParseScriptOfATimeLockIsAlsoALockHeightRefusal', () {
    final v = hexToBytes(nodeVectorHex);
    final script = splice(v, 76, 79, [0x04, 0x00, 0x65, 0xcd, 0x1d]);
    expect(
      () => V6Params.parseScript(script),
      throwsKind(SwapErrorKind.notTemplate),
    );
    expect(
      () => V6Params.parseScript(script),
      throwsKind(SwapErrorKind.lockHeight),
    );
  });

  // Go's []byte holds only bytes. A Dart list can hold a value outside 0 to
  // 255, and parseScript refuses one as it refuses every other script that
  // is not the template, before it builds the parameters.
  test('TestParseScriptRefusesAValueThatIsNoByte', () {
    final v = hexToBytes(nodeVectorHex);
    final wide = List<int>.of(v)..[7] = 0x1ab;
    final signed = Int8List.fromList(v);
    for (final (name, script) in <(String, List<int>)>[
      ('0x1ab in the hash', wide),
      ('an Int8List copy of the vector', signed),
    ]) {
      expect(
        () => V6Params.parseScript(script),
        throwsKind(SwapErrorKind.notTemplate),
        reason: '$name: parseScript did not refuse with notTemplate',
      );
    }
  });
}
