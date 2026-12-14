/// The depth a swap waits for and the transaction that funds the contract
/// (htlc/funding.go:20-99).
library;

import 'bech32m.dart';
import 'errors.dart';
import 'fees.dart';
import 'node_steps.dart';
import 'payment.dart';
import 'transaction.dart';
import 'utxo.dart';
import 'v6_template.dart';

/// The least number of confirmations a swap of [amount] shors waits for on
/// Soqucoin, by the party's own two value lines in shors (htlc.MinDepth,
/// htlc/funding.go:32): 30 for an amount at or below [line30], 120 at or
/// below [line120], and [maxReorgDepth], the chain's reorganisation depth
/// limit, for every other amount. A line of zero is not set, so with no
/// lines every amount waits 288, the one depth the node itself enforces. A
/// negative line, or a [line30] above a set [line120], gives 288 for every
/// amount; the terms refuse such lines. A party may wait longer and never
/// less.
///
/// The lines are the party's price of a reorganisation: below 288 a
/// producer with enough of the hashrate can replace the funding's blocks,
/// and a line says up to what value that bet is taken.
int minDepth(int amount, int line30, int line120) {
  if (valueLinesInvalid(line30, line120)) return maxReorgDepth;
  if (line30 > 0 && amount <= line30) return 30;
  if (line120 > 0 && amount <= line120) return 120;
  return maxReorgDepth;
}

/// Whether a line is negative, or [line30] is above a set [line120]
/// (htlc.linesInvalid, htlc/funding.go:47).
bool valueLinesInvalid(int line30, int line120) =>
    line30 < 0 || line120 < 0 || (line120 > 0 && line30 > line120);

/// The unsigned transaction that pays [amount] to the contract's output
/// from [inputs], with the remainder above the fee to [changeAddress]
/// (htlc.BuildFunding, htlc/funding.go:68-84). The contract is output 0.
/// The inputs are payment outputs, signed with [signAll].
///
/// Refused, in this order: parameters [V6Params.validate] refuses; a change
/// address that is not a payment address ([SwapErrorKind.destination]) or
/// is of another network than the first input ([SwapErrorKind.network]);
/// and what [buildSendTransaction] refuses, among it inputs of more than
/// one network, an amount below [minPaymentValue] of the output, a fee
/// outside [limits] and inputs worth less than the amount and the fee. A
/// remainder below [minPaymentValue] of the change script is left to the
/// fee, as there.
///
/// The function builds in every state of the chain and cannot see whether
/// the node runs the contract's script yet; the node call that funds
/// carries that check.
SoqTransaction buildFunding(
  V6Params p,
  List<Utxo> inputs,
  int amount,
  String changeAddress,
  int feeRate, {
  FeeLimits limits = defaultFeeLimits,
}) {
  final contract = p.outputScript();
  final List<int> change;
  try {
    change = scriptFor(changeAddress);
  } on SwapException catch (e) {
    throw SwapException(SwapErrorKind.destination, 'change address', cause: e);
  }
  if (inputs.isNotEmpty) {
    try {
      sameNetwork(changeAddress, inputs[0].address);
    } on SwapException catch (e) {
      throw SwapException(SwapErrorKind.network, 'change address', cause: e);
    }
  }
  return buildSendTransaction(
    inputs,
    contract,
    amount,
    change,
    feeRate,
    limits: limits,
  );
}
