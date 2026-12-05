// A signed transaction whose broadcast got no answer.
//
// Copyright 2026 Soqucoin Labs Inc.

/// A signed transaction the wallet sent to the gateway and got no answer
/// for: a dropped connection, a proxy error, a timeout. The request may have
/// reached the network, so the transaction may be in its mempool or in a
/// block. Kept, with everything the next send needs to settle it, until the
/// network says whether it has it; once the indexer has listed it ([found]),
/// until the next send.
class PendingBroadcast {
  /// The signed transaction, hex, exactly as it was sent. No secret: the
  /// witness holds the signature and the public key.
  final String hex;

  /// Its id, computed from the bytes, not taken from any reply.
  final String txid;

  final String toAddress;
  final int amountSat;
  final DateTime createdAt;

  /// True once the network has answered for this record and the record
  /// could not be deleted: a tombstone, so it is never taken for a
  /// broadcast still unanswered.
  final bool settled;

  /// True once the indexer has listed the transaction: it is on the
  /// network. The record stays for the next send, which returns this txid
  /// when it is the same payment and builds nothing new.
  final bool found;

  const PendingBroadcast({
    required this.hex,
    required this.txid,
    required this.toAddress,
    required this.amountSat,
    required this.createdAt,
    this.settled = false,
    this.found = false,
  });

  PendingBroadcast asSettled() => _copy(settled: true);

  PendingBroadcast asFound() => _copy(found: true);

  PendingBroadcast _copy({bool? settled, bool? found}) => PendingBroadcast(
        hex: hex,
        txid: txid,
        toAddress: toAddress,
        amountSat: amountSat,
        createdAt: createdAt,
        settled: settled ?? this.settled,
        found: found ?? this.found,
      );

  Map<String, dynamic> toJson() => {
        'hex': hex,
        'txid': txid,
        'toAddress': toAddress,
        'amountSat': amountSat,
        'createdAt': createdAt.toIso8601String(),
        'settled': settled,
        'found': found,
      };

  factory PendingBroadcast.fromJson(Map<String, dynamic> json) =>
      PendingBroadcast(
        hex: json['hex'] as String,
        txid: json['txid'] as String,
        toAddress: json['toAddress'] as String,
        amountSat: json['amountSat'] as int,
        createdAt: DateTime.parse(json['createdAt'] as String),
        settled: json['settled'] == true,
        found: json['found'] == true,
      );
}

/// Thrown when the record of a broadcast cannot be read or written: no send
/// goes out while the wallet cannot tell whether one is still unanswered,
/// or cannot keep the one it is about to make.
class SendJournalException implements Exception {
  final String message;
  const SendJournalException(this.message);

  @override
  String toString() => 'SendJournal: $message';
}
