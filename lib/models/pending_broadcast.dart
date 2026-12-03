// A signed transaction whose broadcast got no answer.
//
// Copyright 2026 Soqucoin Labs Inc.

/// A signed transaction the wallet sent to the gateway and got no answer
/// for: a dropped connection, a proxy error, a timeout. The request may have
/// reached the network, so the transaction may be in its mempool or in a
/// block. Kept, with everything the next send needs to settle it, until the
/// network says whether it has it.
class PendingBroadcast {
  /// The signed transaction, hex, exactly as it was sent. No secret: the
  /// witness holds the signature and the public key.
  final String hex;

  /// Its id, computed from the bytes, not taken from any reply.
  final String txid;

  final String toAddress;
  final int amountSat;
  final DateTime createdAt;

  const PendingBroadcast({
    required this.hex,
    required this.txid,
    required this.toAddress,
    required this.amountSat,
    required this.createdAt,
  });

  Map<String, dynamic> toJson() => {
        'hex': hex,
        'txid': txid,
        'toAddress': toAddress,
        'amountSat': amountSat,
        'createdAt': createdAt.toIso8601String(),
      };

  factory PendingBroadcast.fromJson(Map<String, dynamic> json) =>
      PendingBroadcast(
        hex: json['hex'] as String,
        txid: json['txid'] as String,
        toAddress: json['toAddress'] as String,
        amountSat: json['amountSat'] as int,
        createdAt: DateTime.parse(json['createdAt'] as String),
      );
}
