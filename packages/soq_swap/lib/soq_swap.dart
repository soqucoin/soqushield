/// The Soqucoin side of an atomic swap: the witness version 6 contract, its
/// output and address, the claim and the refund that spend it, and the node
/// calls around them.
///
/// A port of the `htlc` package of the Soqucoin SDK
/// (github.com/soqucoin-labs/soqucoin-sdk) at commit 6f003755e. The Go tests
/// are the contract: each Dart test is named after the Go test it ports, and
/// the node-produced vectors under `test/vectors` are pinned by checksum. The
/// package imports no Flutter, holds no private key and makes no network
/// call: the signer, the verifier, the node and the fee source are passed
/// in.
library;

export 'src/bech32m.dart'
    show
        decodeBech32m,
        decodeWitnessV6,
        encodeBech32m,
        encodeWitnessV6,
        hrpOf,
        isSupportedWitnessVersion,
        maxAddressLength,
        networkOf,
        scriptFor,
        witnessProgramScript,
        witnessProgramSize,
        witnessV6;
export 'src/bytes.dart'
    show
        bytesEqual,
        bytesToHex,
        compactSize,
        hexToBytes,
        i64le,
        sha256Of,
        sha256d,
        u32le;
export 'src/deserialize.dart';
export 'src/errors.dart';
export 'src/fee_source.dart';
export 'src/fees.dart';
export 'src/funding.dart' show buildFunding, minDepth;
export 'src/network.dart';
export 'src/node.dart';
export 'src/node_calls.dart';
export 'src/party.dart';
export 'src/payment.dart';
export 'src/raise.dart';
export 'src/script_number.dart';
export 'src/secret.dart';
export 'src/sighash.dart';
export 'src/signer.dart';
export 'src/sizes.dart';
export 'src/spend.dart' hide buildSpend;
export 'src/transaction.dart';
export 'src/utxo.dart';
export 'src/v6_template.dart';
export 'src/verifier.dart';
