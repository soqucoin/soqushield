/// The Soqucoin side of an atomic swap: the witness version 6 contract, its
/// output and address, the claim and the refund that spend it, and the node
/// calls around them.
///
/// A port of the `htlc` package of the Soqucoin SDK
/// (github.com/soqucoin-labs/soqucoin-sdk) at commit 23357ba35. The Go tests
/// are the contract: each Dart test is named after the Go test it ports, and
/// the node-produced vectors under `test/vectors` are pinned by checksum. The
/// package imports no Flutter, holds no private key and makes no network
/// call: the signer, the verifier and the node are passed in.
library;
