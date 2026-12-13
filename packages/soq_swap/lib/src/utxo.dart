/// An unspent output as the caller names it (types.UTXO): the transaction
/// id a node shows, the output's index and its value in shors. A builder
/// cannot see whether the output exists, is confirmed or is already spent;
/// the node calls of task 6 read that.
library;

final class Utxo {
  const Utxo({required this.txid, required this.vout, required this.value});

  /// The transaction id in display order, 64 hexadecimal digits.
  final String txid;

  /// The output's index.
  final int vout;

  /// The output's value in shors.
  final int value;

  /// This output with the given fields replaced.
  Utxo copyWith({String? txid, int? vout, int? value}) => Utxo(
    txid: txid ?? this.txid,
    vout: vout ?? this.vout,
    value: value ?? this.value,
  );

  @override
  bool operator ==(Object other) =>
      other is Utxo &&
      other.txid == txid &&
      other.vout == vout &&
      other.value == value;

  @override
  int get hashCode => Object.hash(txid, vout, value);

  @override
  String toString() => 'Utxo($txid:$vout, $value shors)';
}
