/// An unspent output as the caller names it (types.UTXO): the transaction
/// id a node shows, the output's index, its value in shors, the address it
/// pays and the height of its block. A builder cannot see whether the
/// output exists, is confirmed or is already spent; the node calls read
/// that from the node.
library;

final class Utxo {
  const Utxo({
    required this.txid,
    required this.vout,
    required this.value,
    this.address = '',
    this.height = 0,
  });

  /// The transaction id in display order, 64 hexadecimal digits.
  final String txid;

  /// The output's index.
  final int vout;

  /// The output's value in shors.
  final int value;

  /// The payment address the output pays: the key a signer signs a payment
  /// input with, and the script the input commits to. '' where the caller
  /// does not name it, as for the contract's own output.
  final String address;

  /// The height of the block that holds the output, 0 where it is not
  /// known (auditFunding sets it from the node's count).
  final int height;

  /// This output with the given fields replaced.
  Utxo copyWith({
    String? txid,
    int? vout,
    int? value,
    String? address,
    int? height,
  }) => Utxo(
    txid: txid ?? this.txid,
    vout: vout ?? this.vout,
    value: value ?? this.value,
    address: address ?? this.address,
    height: height ?? this.height,
  );

  @override
  bool operator ==(Object other) =>
      other is Utxo &&
      other.txid == txid &&
      other.vout == vout &&
      other.value == value &&
      other.address == address &&
      other.height == height;

  @override
  int get hashCode => Object.hash(txid, vout, value, address, height);

  @override
  String toString() =>
      'Utxo($txid:$vout, $value shors'
      '${address.isEmpty ? '' : ', $address'}'
      '${height == 0 ? '' : ', height $height'})';
}
