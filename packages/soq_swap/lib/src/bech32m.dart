/// The bech32m codec of Soqucoin addresses (address/bech32m.go and
/// address/witness_v6.go). A payment address is witness version 1 over a
/// 32-byte program; the contract's address is witness version 6 over the
/// SHA-256 of its script. The two forms share the prefix of the network, and
/// each decoder refuses the other's version.
library;

import 'dart:typed_data';

import 'errors.dart';
import 'network.dart';

/// The bech32 alphabet.
const String bech32Charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

/// The checksum constant of bech32m (BIP-350).
const int bech32mConst = 0x2bc830a3;

/// The checksum constant of bech32 (BIP-173). A string whose checksum
/// verifies under it is refused: addresses of witness version 1 and above
/// are bech32m.
const int bech32Const = 1;

/// The only witness program length the node accepts as a destination: every
/// Soqucoin witness version is OP_N and 32 bytes.
const int witnessProgramSize = 32;

/// The node's bech32 decoder limit (src/bech32.cpp).
const int maxAddressLength = 90;

/// The witness version of a script-hash output.
const int witnessV6 = 6;

final List<int> _charsetRev = () {
  final rev = List<int>.filled(128, -1);
  for (var i = 0; i < bech32Charset.length; i++) {
    rev[bech32Charset.codeUnitAt(i)] = i;
  }
  return rev;
}();

/// Whether this package accepts an address at [version] as a payment
/// destination: version 1, the Dilithium (ML-DSA-44) key-hash form, and no
/// other. Every Soqucoin witness version shares the prefix, so a version
/// check is what keeps a payment away from an output nothing authorises.
bool isSupportedWitnessVersion(int version) => version == 1;

/// The bech32 polymod over [values].
int bech32Polymod(List<int> values) {
  const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  var chk = 1;
  for (final v in values) {
    final b = chk >> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (var i = 0; i < 5; i++) {
      if ((b >> i) & 1 == 1) chk ^= gen[i];
    }
  }
  return chk;
}

/// The prefix as the checksum reads it: the high bits of each character, a
/// zero, the low bits of each.
List<int> bech32HrpExpand(String hrp) => [
  for (final c in hrp.codeUnits) c >> 5,
  0,
  for (final c in hrp.codeUnits) c & 31,
];

/// Whether [data], checksum included, verifies under bech32m for [hrp].
bool bech32mVerifyChecksum(String hrp, List<int> data) =>
    bech32Polymod([...bech32HrpExpand(hrp), ...data]) == bech32mConst;

/// The six checksum groups of [data] under bech32m for [hrp].
List<int> bech32mCreateChecksum(String hrp, List<int> data) {
  final mod =
      bech32Polymod([...bech32HrpExpand(hrp), ...data, 0, 0, 0, 0, 0, 0]) ^
      bech32mConst;
  return [for (var i = 0; i < 6; i++) (mod >> (5 * (5 - i))) & 31];
}

/// Regroups [data] from [fromBits] to [toBits] a value. With [pad] the last
/// group is zero-padded; without it, spare bits that are not zero or a spare
/// group throw a [FormatException], as does a value out of range.
Uint8List convertBits(
  List<int> data,
  int fromBits,
  int toBits, {
  required bool pad,
}) {
  var acc = 0;
  var bits = 0;
  final result = <int>[];
  final maxv = (1 << toBits) - 1;
  for (final d in data) {
    if (d < 0 || d >= (1 << fromBits)) {
      throw FormatException('invalid data value: $d');
    }
    acc = (acc << fromBits) | d;
    bits += fromBits;
    while (bits >= toBits) {
      bits -= toBits;
      result.add((acc >> bits) & maxv);
    }
  }
  if (pad) {
    if (bits > 0) result.add((acc << (toBits - bits)) & maxv);
  } else if (bits >= fromBits || (acc << (toBits - bits)) & maxv != 0) {
    throw const FormatException('invalid padding');
  }
  return Uint8List.fromList(result);
}

/// The bech32m string of [version] and [program] under [hrp], in lower case
/// (address.Encode). A version above 16 is refused with
/// [SwapErrorKind.invalidVersion]. The prefix is lower-cased: the checksum is
/// defined over the lower-case prefix and the decoders refuse mixed case.
String encodeBech32m(String hrp, int version, List<int> program) {
  if (version < 0 || version > 16) {
    throw SwapException(
      SwapErrorKind.invalidVersion,
      'witness version out of range: v$version (max 16)',
    );
  }
  final lower = hrp.toLowerCase();
  final data = [version, ...convertBits(program, 8, 5, pad: true)];
  final sb = StringBuffer(lower)..write('1');
  for (final d in [...data, ...bech32mCreateChecksum(lower, data)]) {
    sb.writeCharCode(bech32Charset.codeUnitAt(d));
  }
  return sb.toString();
}

/// The witness version and program of a payment address under [hrp]
/// (address.Decode). A well-formed address at a version other than 1 is
/// refused with [SwapErrorKind.unsupportedWitnessVersion]: paying it would
/// make an output nothing authorises. The program is 32 bytes and no other
/// length.
///
/// Every character is checked against 33 to 126 before the string is
/// lowercased, as [decodeWitnessV6] and the node's decoder do, so a case
/// mapping from outside ASCII never reaches the alphabet check.
({int version, Uint8List program}) decodeBech32m(String hrp, String address) {
  _printableAscii(address);
  if (address.length > maxAddressLength) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      '${address.length} characters, limit $maxAddressLength',
    );
  }
  final lower = address.toLowerCase();
  if (lower != address && address.toUpperCase() != address) {
    throw const SwapException(SwapErrorKind.invalidChar, 'mixed case');
  }
  final pos = lower.lastIndexOf('1');
  if (pos < 1 || pos + 7 > lower.length) {
    throw const SwapException(
      SwapErrorKind.invalidHrp,
      'no separator, nothing before it, or too little after it',
    );
  }
  final gotHrp = lower.substring(0, pos);
  if (gotHrp != hrp.toLowerCase()) {
    throw SwapException(SwapErrorKind.invalidHrp, 'expected $hrp, got $gotHrp');
  }
  final data = _groups(lower, pos + 1);
  if (!bech32mVerifyChecksum(gotHrp, data)) {
    throw const SwapException(
      SwapErrorKind.invalidChecksum,
      'invalid checksum',
    );
  }
  final payload = data.sublist(0, data.length - 6);
  if (payload.isEmpty) {
    throw const SwapException(
      SwapErrorKind.invalidLength,
      'no witness version',
    );
  }
  final version = payload[0];
  final program = _programOf(payload.sublist(1));
  if (!isSupportedWitnessVersion(version)) {
    throw SwapException(
      SwapErrorKind.unsupportedWitnessVersion,
      'v$version (only v1 Dilithium addresses are payment destinations)',
    );
  }
  if (program.length != witnessProgramSize) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      'witness program length ${program.length}, want $witnessProgramSize',
    );
  }
  return (version: version, program: program);
}

/// Refuses a character below 33 or above 126, a space included, with
/// [SwapErrorKind.invalidChar]. It runs before any case mapping: outside
/// ASCII a letter can lowercase to an ASCII one, the Kelvin sign to k.
void _printableAscii(String address) {
  for (var i = 0; i < address.length; i++) {
    final c = address.codeUnitAt(i);
    if (c < 33 || c > 126) {
      throw SwapException(
        SwapErrorKind.invalidChar,
        'character 0x${c.toRadixString(16).padLeft(2, '0')} at offset $i',
      );
    }
  }
}

/// The groups of five bits written from [from] to the end of [address], an
/// address already checked for case and length. A character outside the
/// alphabet, or above ASCII, is refused with [SwapErrorKind.invalidChar].
List<int> _groups(String address, int from) {
  final data = List<int>.filled(address.length - from, 0);
  for (var i = 0; i < data.length; i++) {
    final c = address.codeUnitAt(from + i);
    final value = c > 127 ? -1 : _charsetRev[c];
    if (value == -1) {
      throw SwapException(
        SwapErrorKind.invalidChar,
        '${String.fromCharCode(c)} is outside the bech32 alphabet',
      );
    }
    data[i] = value;
  }
  return data;
}

/// The bytes of the groups after the witness version. With groups in range,
/// the conversion fails on the padding and on nothing else.
Uint8List _programOf(List<int> groups) {
  try {
    return convertBits(groups, 5, 8, pad: false);
  } on FormatException catch (e) {
    throw SwapException(
      SwapErrorKind.invalidPadding,
      'the data part is not a whole number of bytes',
      cause: e,
    );
  }
}

/// The output script of a payment address: OP_1, the push of 32 bytes, the
/// program (address.WitnessProgram). The function that writes the script
/// refuses a version other than 1 and a program that is not 32 bytes, as the
/// decoder does: defence in depth, since this is where a script is made.
Uint8List witnessProgramScript(int version, List<int> program) {
  if (!isSupportedWitnessVersion(version)) {
    throw SwapException(
      SwapErrorKind.unsupportedWitnessVersion,
      'v$version is no payment destination',
    );
  }
  if (program.length != witnessProgramSize) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      'witness program length ${program.length}, want $witnessProgramSize',
    );
  }
  return Uint8List.fromList([0x50 + version, witnessProgramSize, ...program]);
}

/// The prefix of an address as written, lower-cased, with no check of the
/// checksum or of the network (address.HRPOf).
String hrpOf(String address) {
  final a = address.trim().toLowerCase();
  final pos = a.lastIndexOf('1');
  if (pos < 1 || pos + 7 > a.length) {
    throw const SwapException(
      SwapErrorKind.invalidHrp,
      'no separator, nothing before it, or too little after it',
    );
  }
  return a.substring(0, pos);
}

/// The network an address belongs to, from its prefix (address.NetworkOf).
/// Mainnet and regtest share `sq`, so an address under it resolves to
/// mainnet. A prefix of no network is refused: a made-up prefix carries a
/// valid checksum as easily as a real one.
SoqNetwork networkOf(String address) {
  final hrp = hrpOf(address);
  for (final n in SoqNetwork.all) {
    if (hrp == n.hrp) return n;
  }
  throw SwapException(
    SwapErrorKind.invalidHrp,
    'unknown network prefix "$hrp" in $address',
  );
}

/// The output script a payment address names, with the network read from
/// the address itself (address.ScriptFor). The contract's version 6 address
/// is refused here as everywhere a user-supplied address becomes a script.
Uint8List scriptFor(String address) {
  final n = networkOf(address);
  final decoded = decodeBech32m(n.hrp, address);
  return witnessProgramScript(decoded.version, decoded.program);
}

/// The witness version 6 address of a 32-byte program under a network's
/// prefix, in lower case (address.EncodeWitnessV6). A program of another
/// length is refused with [SwapErrorKind.invalidLength]: the node runs the
/// version 6 spend path for 32 bytes only, so another length could never be
/// spent. A prefix of no network is refused with [SwapErrorKind.invalidHrp].
String encodeWitnessV6(String hrp, List<int> program) {
  if (!isNetworkPrefix(hrp)) {
    throw SwapException(
      SwapErrorKind.invalidHrp,
      '"$hrp" is the prefix of no network',
    );
  }
  if (program.length != witnessProgramSize) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      'witness program length ${program.length}, want $witnessProgramSize',
    );
  }
  return encodeBech32m(hrp, witnessV6, program);
}

/// The 32-byte program of a witness version 6 address written under [hrp]
/// (address.DecodeWitnessV6). Like the node it accepts the string in lower
/// case or entirely in upper case.
///
/// The checks run in the order of the vectors shared with the node, and each
/// refusal is one kind:
///
/// - the empty string: invalidLength
/// - a byte below 33 or above 126, a space included: invalidChar
/// - mixed case: invalidChar
/// - more than [maxAddressLength] characters: invalidLength
/// - no separator, or nothing before it: invalidHrp
/// - fewer than six characters after the separator: invalidLength
/// - a character outside the bech32 alphabet: invalidChar
/// - a bech32 checksum, or any other that is not bech32m: invalidChecksum
/// - a prefix other than [hrp]: invalidHrp
/// - no witness version, or a version other than 6: unsupportedWitnessVersion
/// - non-zero padding bits or a spare group: invalidPadding
/// - a program that is not 32 bytes: invalidLength
///
/// The version check also refuses a well-formed version 1 payment address.
/// A [hrp] that is the prefix of no network is refused with invalidHrp
/// before the string is read.
Uint8List decodeWitnessV6(String hrp, String address) {
  if (!isNetworkPrefix(hrp)) {
    throw SwapException(
      SwapErrorKind.invalidHrp,
      '"$hrp" is the prefix of no network',
    );
  }
  if (address.isEmpty) {
    throw const SwapException(SwapErrorKind.invalidLength, 'empty string');
  }
  _printableAscii(address);
  var lower = false;
  var upper = false;
  for (final c in address.codeUnits) {
    if (c >= 0x61 && c <= 0x7a) {
      lower = true;
    } else if (c >= 0x41 && c <= 0x5a) {
      upper = true;
    }
  }
  if (lower && upper) {
    throw const SwapException(SwapErrorKind.invalidChar, 'mixed case');
  }
  if (address.length > maxAddressLength) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      '${address.length} characters, limit $maxAddressLength',
    );
  }
  final addr = address.toLowerCase();
  final pos = addr.lastIndexOf('1');
  if (pos < 0) {
    throw const SwapException(SwapErrorKind.invalidHrp, 'no separator');
  }
  if (pos == 0) {
    throw const SwapException(
      SwapErrorKind.invalidHrp,
      'nothing before the separator',
    );
  }
  if (pos + 7 > addr.length) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      '${addr.length - pos - 1} characters after the separator, '
      'the checksum alone is 6',
    );
  }
  final data = _groups(addr, pos + 1);
  final gotHrp = addr.substring(0, pos);
  switch (bech32Polymod([...bech32HrpExpand(gotHrp), ...data])) {
    case bech32mConst:
      break;
    case bech32Const:
      throw const SwapException(
        SwapErrorKind.invalidChecksum,
        'a bech32 checksum where bech32m is required',
      );
    default:
      throw const SwapException(
        SwapErrorKind.invalidChecksum,
        'invalid checksum',
      );
  }
  if (gotHrp != hrp) {
    throw SwapException(SwapErrorKind.invalidHrp, 'expected $hrp, got $gotHrp');
  }
  final payload = data.sublist(0, data.length - 6);
  if (payload.isEmpty) {
    throw const SwapException(
      SwapErrorKind.unsupportedWitnessVersion,
      'no witness version',
    );
  }
  if (payload[0] != witnessV6) {
    throw SwapException(
      SwapErrorKind.unsupportedWitnessVersion,
      'version ${payload[0]} where the version 6 form was asked for',
    );
  }
  final program = _programOf(payload.sublist(1));
  if (program.length != witnessProgramSize) {
    throw SwapException(
      SwapErrorKind.invalidLength,
      'witness program length ${program.length}, want $witnessProgramSize',
    );
  }
  return program;
}
