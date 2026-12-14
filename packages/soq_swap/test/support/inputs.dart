import 'package:soq_swap/soq_swap.dart';

/// Replaces input [i] of [tx] with a copy that names the next output index:
/// the index is fixed once an input is built.
void bumpVout(SoqTransaction tx, int i) {
  final input = tx.inputs[i];
  tx.inputs[i] = TxInput(
    txid: input.txid,
    vout: input.vout + 1,
    sequence: input.sequence,
    value: input.value,
    scriptPubKey: input.scriptPubKey,
    witness: input.witness,
    address: input.address,
  );
}
