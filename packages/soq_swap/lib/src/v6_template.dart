/// The hashed time-lock contract of a cross-chain swap on Soqucoin: the
/// witnessScript, its witness version 6 output and its address
/// (htlc/template.go). There is one template. Its bytes are those the node
/// asserts in src/test/lightning_script_tests.cpp (b1_script_vectors):
///
///     OP_IF
///       OP_SIZE 32 OP_EQUALVERIFY OP_SHA256 <hash> OP_EQUALVERIFY
///       <payee key hash> OP_CHECKDILITHIUMKEYHASH OP_1
///     OP_ELSE
///       <lock height> OP_CHECKLOCKTIMEVERIFY OP_DROP
///       <payer key hash> OP_CHECKDILITHIUMKEYHASH OP_1
///     OP_ENDIF
///
/// The payee claims with a 32-byte secret whose SHA-256 is the hash. The
/// payer funded the output and takes it back from the lock height on. A key
/// hash is the SHA-256 of a raw 1,312-byte ML-DSA-44 public key.
///
/// Nothing here reads a node, a clock or a file, so nothing here knows
/// whether the chain enforces witness version 6 yet, whether an output
/// exists, or how far the tip is from the lock height.
library;

import 'dart:typed_data';

import 'bech32m.dart';
import 'bytes.dart';
import 'errors.dart';
import 'script_number.dart';
import 'sizes.dart';

/// The largest lock height. From 500,000,000 on the node reads a lock time
/// as a time (src/script/script.h, LOCKTIME_THRESHOLD), and a refund whose
/// lock time is a height would then fail the script's comparison.
const int maxLockHeight = 499999999;

/// The sequence number of the one input of a claim. Not 0xffffffff, which
/// switches a transaction's lock time off. A claim's value does not signal
/// replacement (src/policy/rbf.cpp).
const int claimSequence = 0xfffffffe;

/// The sequence number of the one input of a refund. It signals replacement,
/// so a node's mempool can replace a refund with a claim that pays more.
const int refundSequence = 0xfffffffd;

// The opcodes of the template (src/script/script.h).
const int _op1 = 0x51;
const int _opIf = 0x63;
const int _opElse = 0x67;
const int _opEndIf = 0x68;
const int _opDrop = 0x75;
const int _opSize = 0x82;
const int _opEqualVerify = 0x88;
const int _opSha256 = 0xa8;
const int _opCheckLockTimeVerify = 0xb1;
const int _opCheckDilithiumKeyHash = 0xb6;
const int _push32 = 0x20;

/// The template is 115 bytes and the lock height's script number, which is
/// one to four bytes for a height up to [maxLockHeight].
const int scriptFixedBytes = 115;
const int minScriptBytes = scriptFixedBytes + 1;
const int maxScriptBytes = scriptFixedBytes + 4;

/// The offset of the lock height's push length byte.
const int lockPushOffset = 76;

/// The witness version 6 output script of a 32-byte program: OP_6, the push
/// of 32 bytes, the program (tx.ScriptWitnessV6). The program is the SHA-256
/// of the witnessScript that spends the output. A program of any other
/// length is refused with [SwapErrorKind.witnessProgramSize]: the node has
/// no spend path for it.
///
/// No function that takes an address returns this script. The payment
/// address path ([scriptFor]) stays witness version 1 only.
Uint8List scriptWitnessV6(List<int> program) {
  if (program.length != witnessProgramSize) {
    throw SwapException(
      SwapErrorKind.witnessProgramSize,
      'witness program must be 32 bytes: got ${program.length}',
    );
  }
  return Uint8List.fromList([0x56, 0x20, ...program]);
}

/// The four values a contract is made of. Both parties derive the same
/// script from the same four, so each can compare the funded output with
/// bytes it computed itself. Each hash is 32 bytes, held unmodifiable.
final class V6Params {
  V6Params({
    required List<int> hash,
    required List<int> payeeKeyHash,
    required List<int> payerKeyHash,
    required this.lockHeight,
  }) : hash = _field('hash', hash),
       payeeKeyHash = _field('payeeKeyHash', payeeKeyHash),
       payerKeyHash = _field('payerKeyHash', payerKeyHash);

  static Uint8List _field(String name, List<int> value) {
    final bytes = _byteCopy(value);
    if (bytes == null) {
      throw ArgumentError.value(value, name, 'holds a value outside 0 to 255');
    }
    if (bytes.length != 32) {
      throw ArgumentError.value(bytes.length, name, 'must be 32 bytes');
    }
    return bytes.asUnmodifiableView();
  }

  /// The SHA-256 of the 32-byte secret.
  final Uint8List hash;

  /// The SHA-256 of the raw public key that claims.
  final Uint8List payeeKeyHash;

  /// The SHA-256 of the raw public key that refunds.
  final Uint8List payerKeyHash;

  /// The height from which the refund is valid: a refund is accepted by a
  /// node whose tip is at this height and can be in the next block.
  final int lockHeight;

  /// These parameters with the given fields replaced.
  V6Params copyWith({
    List<int>? hash,
    List<int>? payeeKeyHash,
    List<int>? payerKeyHash,
    int? lockHeight,
  }) => V6Params(
    hash: hash ?? this.hash,
    payeeKeyHash: payeeKeyHash ?? this.payeeKeyHash,
    payerKeyHash: payerKeyHash ?? this.payerKeyHash,
    lockHeight: lockHeight ?? this.lockHeight,
  );

  /// Refuses a lock height of 0 or above [maxLockHeight] with
  /// [SwapErrorKind.lockHeight]. Whether a height is far enough ahead of the
  /// tip is a rule of the swap and is not checked here.
  void validate() {
    if (lockHeight < 1 || lockHeight > maxLockHeight) {
      throw SwapException(
        SwapErrorKind.lockHeight,
        'lock height must be a block height from 1 to 499,999,999: '
        'got $lockHeight',
      );
    }
  }

  /// The witnessScript of the contract. The lock height is written as a
  /// data push of its script number at every value, 1 to 16 included, as the
  /// node's own builder writes it; a script that uses OP_1 to OP_16 there is
  /// another script with another output.
  Uint8List script() {
    validate();
    final n = scriptNumber(lockHeight);
    final s = BytesBuilder(copy: false)
      ..add([_opIf, _opSize, 0x01, 0x20, _opEqualVerify, _opSha256, _push32])
      ..add(hash)
      ..add([_opEqualVerify, _push32])
      ..add(payeeKeyHash)
      ..add([_opCheckDilithiumKeyHash, _op1, _opElse, n.length])
      ..add(n)
      ..add([_opCheckLockTimeVerify, _opDrop, _push32])
      ..add(payerKeyHash)
      ..add([_opCheckDilithiumKeyHash, _op1, _opEndIf]);
    return s.toBytes();
  }

  /// The witness program of the contract: one SHA-256 of the script.
  Uint8List _program() => sha256Of(script());

  /// The 34-byte output script of the contract: OP_6 and the SHA-256 of the
  /// witnessScript. These bytes, and no address string, are what a party
  /// compares with the output it was shown.
  ///
  /// The node enforces the contract through three deployments: the witness
  /// version 6 script path, the key hash opcode and the control flow
  /// opcodes. Below the height at which the last of them is active consensus
  /// does not check all of the script the output commits to, so an output of
  /// this form is funded only after that height is buried.
  Uint8List outputScript() => scriptWitnessV6(_program());

  /// The display form of the output under the prefix of one of the
  /// networks. It is for showing and for comparing: an address of another
  /// script passes every checksum, so the script is always derived from the
  /// parameters and never from an address.
  String address(String hrp) => encodeWitnessV6(hrp, _program());

  /// The four parameters of a witnessScript, returned only if the script is
  /// the template for exactly those parameters: the script is built again
  /// from what was read and compared byte for byte. Every other script is
  /// refused with [SwapErrorKind.notTemplate], among them a contract with
  /// another hash function, another signature opcode, a relative lock, a key
  /// in place of a key hash, no length check on the secret, a lock height
  /// written in another form or as a time, and one with a byte more or less,
  /// and a list holding a value outside 0 to 255.
  static V6Params parseScript(List<int> input) {
    final script = _byteCopy(input);
    if (script == null) {
      throw const SwapException(
        SwapErrorKind.notTemplate,
        'script is not the swap contract template: a value outside 0 to 255',
      );
    }
    if (script.length < minScriptBytes || script.length > maxScriptBytes) {
      throw SwapException(
        SwapErrorKind.notTemplate,
        'script is not the swap contract template: ${script.length} bytes',
      );
    }
    final n = script[lockPushOffset];
    if (script.length != scriptFixedBytes + n) {
      throw SwapException(
        SwapErrorKind.notTemplate,
        'script is not the swap contract template: lock height push of '
        '$n bytes in a script of ${script.length}',
      );
    }
    var height = 0;
    for (var i = n - 1; i >= 0; i--) {
      height = (height << 8) | script[lockPushOffset + 1 + i];
    }
    final payer = lockPushOffset + 1 + n + 3;
    final p = V6Params(
      hash: script.sublist(7, 39),
      payeeKeyHash: script.sublist(41, 73),
      payerKeyHash: script.sublist(payer, payer + 32),
      lockHeight: height,
    );
    final Uint8List want;
    try {
      want = p.script();
    } on SwapException catch (e) {
      throw SwapException(
        SwapErrorKind.notTemplate,
        'script is not the swap contract template',
        cause: e,
      );
    }
    if (!bytesEqual(want, script)) {
      throw const SwapException(
        SwapErrorKind.notTemplate,
        'script is not the swap contract template',
      );
    }
    return p;
  }

  @override
  bool operator ==(Object other) =>
      other is V6Params &&
      lockHeight == other.lockHeight &&
      bytesEqual(hash, other.hash) &&
      bytesEqual(payeeKeyHash, other.payeeKeyHash) &&
      bytesEqual(payerKeyHash, other.payerKeyHash);

  @override
  int get hashCode => Object.hash(
    lockHeight,
    Object.hashAll(hash),
    Object.hashAll(payeeKeyHash),
    Object.hashAll(payerKeyHash),
  );

  @override
  String toString() =>
      'V6Params(hash: ${bytesToHex(hash)}, '
      'payeeKeyHash: ${bytesToHex(payeeKeyHash)}, '
      'payerKeyHash: ${bytesToHex(payerKeyHash)}, '
      'lockHeight: $lockHeight)';
}

/// The SHA-256 of a raw 1,312-byte ML-DSA-44 public key, the value the
/// template commits to for each party (htlc.KeyHash). It is also the
/// witness program of that key's payment address. A key of any other length,
/// the 1,313-byte form with a leading zero included, is refused with
/// [SwapErrorKind.keySize], as is a list holding a value outside 0 to 255:
/// an [Int8List] holds the byte 0xff as -1.
///
/// A key whose first byte is 0xff is refused with
/// [SwapErrorKind.invalidPublicKey]: the node reads that byte as its
/// invalid-key marker (src/pubkey.h) and refuses every spend under the key,
/// so a branch that commits to its hash can never be spent. The check holds
/// only for a key hash derived here: the other party's key hash arrives as
/// 32 bytes that cannot be checked.
Uint8List v6KeyHash(List<int> publicKey) {
  final key = _byteCopy(publicKey);
  if (key == null) {
    throw const SwapException(
      SwapErrorKind.keySize,
      'public key holds a value outside 0 to 255',
    );
  }
  if (key.length != publicKeySize) {
    throw SwapException(
      SwapErrorKind.keySize,
      'public key must be the raw 1,312-byte ML-DSA-44 key: '
      'got ${key.length}',
    );
  }
  if (key[0] == 0xff) {
    throw const SwapException(
      SwapErrorKind.invalidPublicKey,
      "public key first byte 0xff is the node's invalid-key marker; "
      'nothing can spend under it',
    );
  }
  return sha256Of(key);
}

/// A copy of [list] as bytes, or null when it holds a value outside 0 to
/// 255. A list that is not a [Uint8List], an [Int8List] among them, can hold
/// values a copy into one would change, so the values are read once and
/// checked before any other check reads them.
Uint8List? _byteCopy(List<int> list) {
  if (list is Uint8List) return Uint8List.fromList(list);
  final values = List<int>.of(list);
  for (final b in values) {
    if (b < 0 || b > 0xff) return null;
  }
  return Uint8List.fromList(values);
}
