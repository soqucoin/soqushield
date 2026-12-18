// ignore_for_file: unused_element
import 'dart:async';
import 'dart:math' show min;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:convert/convert.dart';
import 'package:hashlib/hashlib.dart';
import '../crypto/dilithium_ffi_bindings.dart';
import '../models/pending_broadcast.dart';
import '../models/utxo.dart';
import '../models/transaction.dart';
import '../services/rpc_service.dart';
import '../models/wallet_keys.dart';
import '../services/utxo_service.dart';
import 'tx_parser.dart';

/// Asset type byte for multi-asset output construction.
/// Matches CTxOut::nAssetType in the L1 consensus.
const int kAssetTypeSoq = 0x00;
const int kAssetTypeUsdsoq = 0x01;

/// Witness version opcodes (OP_N = 0x50 + N for N >= 1; OP_0 = 0x00).
const int kOpWitnessV1 = 0x51; // Dilithium single-key
const int kOpWitnessV7 = 0x57; // USDSOQ holding (0x50 + 7)

/// Witness versions this wallet will send funds to on [network].
///
/// ⛔ WHY AN ALLOWLIST AND NOT JUST A LENGTH CHECK. Every Soqucoin witness
/// version shares the same HRP (`sq` / `ssq`), so checking only the HRP and the
/// 32-byte program length accepts an address for a version this chain does not
/// spend. A witness version with no active consensus rule is anyone-can-spend
/// under BIP-141, so paying one is a LOSS-OF-FUNDS path: the payment confirms
/// and any observer can then sweep it.
///
/// This is the same defence the mining pool already applies
/// (soqupool-server/bitcoin/soqucoin.go, bead gp9): "Other witness versions
/// share the same HRP but are anyone-can-spend on mainnet, so an HRP-only check
/// would wave loss-of-funds addresses through."
///
///   v1 — Dilithium single-key. The primary spendable form.
///   v5 — USDSOQ authority marker.  } only usable where the USDSOQ
///   v7 — USDSOQ holding.           } deployment is active.
///
/// The set is per network because those rules are. The USDSOQ deployment is
/// active on stagenet and not on mainnet, so on mainnet nothing makes a v5 or
/// v7 output require an authorization to spend and the set is v1 alone.
///
/// A set is a constant and follows no deployment. If the USDSOQ deployment is
/// ever scheduled on mainnet, the mainnet set stays v1 alone until the rule is
/// active there: between the schedule and the activation a v5 or v7 output is
/// still anyone's to spend. 5 and 7 join the mainnet set in a release made
/// after the activation, and the sets pinned in
/// test/witness_version_pin_test.dart change with it. Nodes refuse to relay
/// an output at a version with no active rule, but that is their policy and
/// not consensus, so the wallet does not count on it.
///
/// ⛔ Do NOT widen a set because a version "exists" or because an opcode for
/// it is active. Add one only when its consensus rule, on THAT network, makes
/// outputs of that version require a real authorization to spend. v2 (PAT
/// attestation) must never be added: PAT commits to signatures rather than
/// verifying them, so a v2 output authorizes nothing (bead
/// pat-v2-anyone-can-spend-ae6u).
Set<int> supportedWitnessVersions(SoqNetwork network) => switch (network) {
      SoqNetwork.mainnet => const {1},
      SoqNetwork.stagenet => const {1, 5, 7},
    };

/// Whether this wallet will send funds to [witnessVersion] on [network].
bool isSupportedWitnessVersion(int witnessVersion, SoqNetwork network) =>
    supportedWitnessVersions(network).contains(witnessVersion);

/// Builds and signs Soqucoin transactions using ML-DSA-44 (Dilithium).
///
/// Transaction format follows BIP141 segwit serialization with witness v1:
///   - Signatures go in the witness data section, not scriptSig
///   - BIP143 sighash algorithm (commits to amount, prevouts, sequences)
///   - CTxOut includes nVisibility and nAssetType (Soqucoin extension)
///   - ML-DSA-44 signatures are 2420 bytes (vs ECDSA ~72 bytes)
///
/// The witness of a spend is two items, the signature with its hash type
/// (2,421 bytes) and the public key with its prefix (1,313 bytes); the
/// scriptSig is empty. The scriptPubKey of an address is its witness
/// version and a 32-byte program.
class TxBuilder {
  final RpcService _rpc;
  final UtxoService _utxoService;

  /// The longest the check of a send's parent transactions may take, all
  /// requests together; past it the send is refused before anything is
  /// signed. The gateway's own timeout bounds each request, not their sum.
  final Duration inputCheckDeadline;

  TxBuilder(this._rpc, this._utxoService,
      {this.inputCheckDeadline = const Duration(seconds: 60)});

  /// The least rate a send is priced at, in koinu per kB of virtual size:
  /// 0.01 SOQ/kB, the node's -blockmintxfee (RECOMMENDED_MIN_TX_FEE in its
  /// policy.h). It is the lowest rate a node's block assembly takes outside
  /// the space it keeps for priority, the rate the node's own wallet pays,
  /// and ten times the rate a node relays from. A rate under it, from a
  /// node with no estimate or from any other answer, is priced as this one.
  static const int minFeeRateSatPerKb = 1000000;

  /// [minFeeRateSatPerKb] in SOQ/kB, as a rate is handed to a send.
  static const double minFeeRateSoqPerKb = minFeeRateSatPerKb / 100000000;

  /// The virtual byte added to a transaction's virtual size before its fee
  /// is computed, so a rounding difference against a node's own size never
  /// leaves a send one koinu under a floor (the SDK's tx.FeeMarginVBytes).
  static const int feeMarginVBytes = 1;

  /// The most koinu one transaction carries: 20 billion SOQ, the node's
  /// MAX_MONEY. A fee is never priced above it.
  static const int maxMoneySat = 2000000000000000000;

  /// The node's soft dust limit, in koinu: 0.01 SOQ. A node takes a
  /// transaction from a peer only when its fee covers this much more for
  /// each output under the limit, which the fee here is not priced for, and
  /// it refuses an address output under 279,500 koinu as non-standard.
  /// Change under the limit is therefore not paid out: it stays in the
  /// transaction as fee. The quote counts it, as the builder's check of the
  /// fee paid does.
  ///
  /// It is also the least a send carries: the wallet's own floor, set at the
  /// node's soft dust limit (DEFAULT_DUST_LIMIT, COIN / 100, in the node's
  /// policy.h). Under 279,500 koinu the node refuses a payee output at
  /// broadcast. From there to the limit a peer takes the transaction only
  /// when its fee covers the limit once more: a send from one coin whose
  /// change is paid out does not pay that at the least rate, and one whose
  /// change under the limit is left as fee can (one coin of 2,100,000 koinu
  /// sending 900,000 pays 1,200,000, and peers relay it). The floor refuses
  /// both, so it refuses some sends a peer would relay. A send of less is
  /// refused with [AmountBelowMinimumException].
  static const int softDustSat = 1000000;

  /// The fee, in koinu, a transaction of [inputCount] inputs and
  /// [outputCount] outputs pays at [feeRateSatPerKb], a rate per kB of
  /// virtual size, and at no less than [minFeeRateSatPerKb]. The one
  /// function every fee figure comes from: the send screen's quote, coin
  /// selection, the change arithmetic and the bound.
  ///
  /// A node charges for the virtual size, a quarter of the weight, in which
  /// the witness counts once and the rest four times. The size priced is
  /// [virtualSizeFor] and [feeMarginVBytes], as the SDK prices a payment
  /// (tx.Transaction.EstimateFee). An input signed with ML-DSA-44 is 3,782
  /// bytes and about 976 virtual bytes, 976,000 koinu of fee at the least
  /// rate, which is why the count matters.
  static int feeSatFor({
    required int feeRateSatPerKb,
    required int inputCount,
    required int outputCount,
  }) {
    final priced =
        virtualSizeFor(inputCount: inputCount, outputCount: outputCount) +
            feeMarginVBytes;
    final rate = feeRateSatPerKb < minFeeRateSatPerKb
        ? minFeeRateSatPerKb
        : feeRateSatPerKb;
    // ⛔ NO PRODUCT THAT WRAPS. A gateway can answer any rate, and the rate
    // times the size is past 64 bits long before the fee is. So the rate is
    // taken in two parts, its whole koinu a virtual byte and the thousandths
    // left over, and neither product can wrap: the fee is exact, in whole
    // koinu rounded up, up to the most a transaction carries, and is held
    // there. It never wraps into a figure that is small, or under nothing.
    final wholeSat = rate ~/ 1000;
    if (wholeSat > maxMoneySat ~/ priced) return maxMoneySat;
    final feeSat =
        wholeSat * priced + ((rate % 1000) * priced + 999) ~/ 1000;
    return feeSat > maxMoneySat ? maxMoneySat : feeSat;
  }

  /// The most fee a send pays when its caller states no bound: the standard
  /// two-input, two-output transaction at the least rate, 2,050,000 koinu.
  /// A send that would pay more has to carry the figure a screen showed for
  /// it, so no caller pays a fee nobody saw.
  static final int defaultMaxFeeSat = feeSatFor(
    feeRateSatPerKb: minFeeRateSatPerKb,
    inputCount: 2,
    outputCount: 2,
  );

  /// The heaviest transaction a send builds, in the weight a node's block
  /// assembly counts in its standard lane: four times the virtual size.
  ///
  /// A node refuses at broadcast a transaction heavier than its lane that
  /// pays less than its bulk rate, 10 SOQ/kB by default, which no fee here
  /// is priced for. The default lane is 200,000. This is half of it: the
  /// bound the node's own wallet holds (MAX_WALLET_TX_LANE_WEIGHT) and the
  /// SDK's payment builder (tx.MaxTxLaneWeight), and the least lane a node
  /// that runs a wallet starts with. A send whose coins would weigh more is
  /// refused with [TooManyInputsException], and its amount is never lowered
  /// to fit.
  static const int maxTxLaneWeight = 100000;

  /// The weight, as the standard lane counts it, of the transaction this
  /// builder serializes for [inputCount] inputs and [outputCount] outputs,
  /// while each count is under 253, which [maxTxLaneWeight] keeps them.
  ///
  /// Without the witness: the version (4), the two counts (1 each) and the
  /// lock time (4); 41 an input (the outpoint 36, the empty scriptSig 1, the
  /// sequence 4); 43 an output (the value 8, the script's length 1, the
  /// script 34). The witness: the marker and the flag (2), and 3,741 an
  /// input (the item count 1, the signature with its hash type 3 + 2,421,
  /// the key with its prefix 3 + 1,313). The weight is four times the first
  /// plus the second, and the lane rounds it up to whole virtual bytes.
  static int laneWeightFor(
      {required int inputCount, required int outputCount}) {
    final withoutWitness = 10 + 41 * inputCount + 43 * outputCount;
    final witness = 2 + 3741 * inputCount;
    final weight = 4 * withoutWitness + witness;
    return 4 * ((weight + 3) ~/ 4);
  }

  /// The virtual size of the transaction this builder serializes for
  /// [inputCount] inputs and [outputCount] outputs, as a node sizes it for
  /// its fee: a quarter of [laneWeightFor].
  static int virtualSizeFor(
          {required int inputCount, required int outputCount}) =>
      laneWeightFor(inputCount: inputCount, outputCount: outputCount) ~/ 4;

  /// The most inputs a transaction of [outputCount] outputs takes within
  /// [maxTxLaneWeight]: 25 for the one to three outputs a send has.
  static int maxInputsFor(int outputCount) {
    var inputs = 0;
    while (laneWeightFor(inputCount: inputs + 1, outputCount: outputCount) <=
        maxTxLaneWeight) {
      inputs++;
    }
    return inputs;
  }

  /// The fee a SOQ send of [amountSat] pays at [feePerKb] from the coins the
  /// tracker holds now, with the inputs it takes. This is what the send
  /// screen shows, and the bound it then hands [sendTransaction] as
  /// [maxFeeSat]. Null when the coins do not cover the amount and the fee,
  /// or cover it only in a transaction heavier than [maxTxLaneWeight], which
  /// [sendTransaction] refuses: no quote, so no screen approves that send.
  FeeQuote? quoteSoqFee({required int amountSat, required double feePerKb}) {
    final feeRateSatPerKb = (feePerKb * 100000000).round();
    int feeFor(int inputCount) => feeSatFor(
          feeRateSatPerKb: feeRateSatPerKb,
          inputCount: inputCount,
          outputCount: 2, // recipient + change, as the SOQ branch below prices
        );
    final selected = _utxoService.selectUtxosForVariableFee(
      amountSat,
      feeFor,
      assetType: AssetType.soq,
    );
    if (selected == null) return null;
    // The largest coins were taken first, so no other choice of coins
    // carries the amount in fewer inputs.
    if (laneWeightFor(inputCount: selected.length, outputCount: 2) >
        maxTxLaneWeight) {
      return null;
    }
    final feeSat = feeFor(selected.length);
    // Change under the dust threshold is dropped into the fee below, so the
    // quote counts it, as the builder's check of the fee paid does.
    final changeSat = Utxo.totalValueSat(selected) - amountSat - feeSat;
    final droppedSat = changeSat > 0 && changeSat < softDustSat ? changeSat : 0;
    return FeeQuote(
      amountSat: amountSat,
      feePerKb: feePerKb,
      inputCount: selected.length,
      feeSat: feeSat + droppedSat,
    );
  }

  /// The most one SOQ send carries at [feePerKb] from the coins the tracker
  /// holds now: the largest amount [quoteSoqFee] quotes. It is the coins a
  /// transaction within [maxTxLaneWeight] spends, the largest first, less
  /// the fee of spending them; a coin worth less than the fee its input adds
  /// is left out. Zero when no coin covers the fee of spending it.
  SendCeiling soqSendCeiling({required double feePerKb}) {
    final feeRateSatPerKb = (feePerKb * 100000000).round();
    final coins = _utxoService.spendableSoq
      ..sort((a, b) => b.valueSat.compareTo(a.valueSat));
    final maxInputs = maxInputsFor(2);
    var heldSat = 0;
    var mostSat = 0;
    var mostAtAnyWeightSat = 0;
    for (var i = 0; i < coins.length; i++) {
      heldSat += coins[i].valueSat;
      final carriesSat = heldSat -
          feeSatFor(
            feeRateSatPerKb: feeRateSatPerKb,
            inputCount: i + 1,
            outputCount: 2, // recipient + change, as the quote prices
          );
      if (carriesSat > mostAtAnyWeightSat) mostAtAnyWeightSat = carriesSat;
      if (i < maxInputs && carriesSat > mostSat) mostSat = carriesSat;
    }
    return SendCeiling(
      mostSat: mostSat,
      mostAtAnyWeightSat: mostAtAnyWeightSat,
      heldSat: heldSat,
    );
  }

  /// Build, sign, and broadcast a transaction.
  ///
  /// Returns the transaction ID on success, or throws on failure.
  ///
  /// [amountSat] is the amount in koinu, a whole number of at least
  /// [softDustSat]: it is the value of the recipient's output, as handed. No
  /// amount reaches this method as a fraction of a coin.
  /// [feePerKb] is the rate the caller showed, so the fee is priced at the
  /// rate the person saw and the gateway is not asked a second time.
  /// [maxFeeSat] is the fee figure the caller showed: a selection that would
  /// pay more is refused before anything is signed. Without it the send is
  /// held to [defaultMaxFeeSat].
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    required Uint8List secretKey,
    required Uint8List publicKey,
    required String myAddress,
    double? feePerKb,
    int? maxFeeSat,
    AssetType assetType = AssetType.soq,
    bool confidential = false,
  }) async {
    // An output of zero koinu or less pays nobody, whoever asks for it.
    if (amountSat <= 0) {
      throw ArgumentError.value(
          amountSat, 'amountSat', 'A send carries at least one koinu');
    }
    // ⛔ THE LEAST A SEND CARRIES, held here for every caller, before any
    // request and before anything is signed. The amount is refused as it
    // stands and never raised to the limit: the recipient's output below is
    // [amountSat] or there is no transaction.
    if (amountSat < softDustSat) {
      throw AmountBelowMinimumException(
          amountSat: amountSat, minimumSat: softDustSat);
    }

    // 0. A broadcast whose reply was lost comes first. The network may hold
    // that transaction, and this send may well be the person trying it
    // again. It is settled by sending the SAME bytes again, never by
    // building a new transaction that would pay the recipient twice. A
    // record the indexer has already listed (found) is on the network: the
    // same payment returns its txid, and any other send goes ahead. The
    // refresh may have marked it found without a history row; the history
    // sync lists the transaction later.
    final scope = _utxoService.pendingScope;
    final pending = await _utxoService.pendingBroadcast();
    if (pending != null) {
      final sameSend =
          pending.toAddress == toAddress && pending.amountSat == amountSat;
      if (pending.found) {
        await _utxoService.clearPendingBroadcast(pending.txid, scope);
        if (sameSend) return pending.txid;
      } else if (await _settlePendingBroadcast(pending, scope)) {
        if (sameSend) return pending.txid; // this send is that one, sent
        throw EarlierSendSettledException(pending);
      }
    }

    // 1. Estimate fee rate (returned as SOQ/kB from the node)
    final feeRateSoqPerKb = feePerKb ?? await _estimateFee();
    // Convert to satoshis/kB for integer arithmetic
    final feeRateSatPerKb = (feeRateSoqPerKb * 100000000).round();
    // The most this send may pay: the figure the caller showed, or the
    // standard transaction at the floor when it showed none.
    final feeBoundSat = maxFeeSat ?? defaultMaxFeeSat;

    /// The fee, in koinu, a transaction with [inputCount] inputs and
    /// [outputCount] outputs would pay, at no less than the least rate.
    ///
    /// ⛔ THE SINGLE SOURCE OF FEE TRUTH for this send. Selection, the change
    /// arithmetic and the amount actually deducted all read THIS, so they
    /// cannot disagree. They used to: selection priced a guessed two inputs
    /// and the builder then re-priced the real count, which is how a wallet
    /// with enough money could be told it had none. The send screen's quote
    /// ([quoteSoqFee]) reads the same [feeSatFor].
    int feeFor(int inputCount, int outputCount) => feeSatFor(
          feeRateSatPerKb: feeRateSatPerKb,
          inputCount: inputCount,
          outputCount: outputCount,
        );

    // The output count selection prices against. A send is recipient + change;
    // a USDSOQ send is USDSOQ recipient + USDSOQ change + SOQ change. Pricing
    // for the maximum the branch can emit never under-collects — a dropped
    // dust change output only leaves the fee slightly over-funded, which the
    // change arithmetic below then settles exactly.
    final isUsdsoq = assetType == AssetType.usdsoq;
    final outputCount = isUsdsoq ? 3 : 2;

    // 2. Select UTXOs. USDSOQ requires ASSET ISOLATION: the USDSOQ inputs fund
    // the USDSOQ recipient + USDSOQ change and must be CONSERVED exactly
    // (USDSOQ_in == USDSOQ_out); the miner fee is paid from SEPARATE SOQ inputs
    // with SOQ change. (Mirrors the signer's BuildSendUSDSOQTransaction. The old
    // single-asset path deducted the SOQ fee out of the USDSOQ value → a
    // non-conserving tx the node rejects — and crashed pre-fix nodes.)
    final List<Utxo> selected;
    List<Utxo> usdsoqInputs = const [];
    List<Utxo> soqFeeInputs = const [];
    if (isUsdsoq) {
      // USDSOQ inputs carry no fee of their own — the fee is SOQ-side — but
      // they DO add to the transaction's size, so the SOQ selection below is
      // priced for the combined input count.
      final u = _utxoService.selectUtxos(amountSat, 0,
          assetType: AssetType.usdsoq);
      if (u == null) {
        throw InsufficientFundsException(
          available: _utxoService.usdsoqBalance,
          requested: amountSat / 100000000);
      }
      final s = _utxoService.selectUtxosForVariableFee(
        0,
        (soqCount) => feeFor(u.length + soqCount, outputCount),
        assetType: AssetType.soq,
      );
      if (s == null) {
        // Selection failed having consumed every spendable SOQ coin, so the
        // fee it could not meet is the one for THAT input count — not for a
        // guessed single fee input, which would under-report the shortfall
        // and send someone topping up by too little.
        final exhausted = _utxoService.spendableSoq.length;
        throw InsufficientFundsException(
          available: _utxoService.soqBalanceSat / 100000000,
          requested:
              feeFor(u.length + exhausted, outputCount) / 100000000);
      }
      usdsoqInputs = u;
      soqFeeInputs = s;
      selected = [...u, ...s];
    } else {
      final sel = _utxoService.selectUtxosForVariableFee(
        amountSat,
        (inputCount) => feeFor(inputCount, outputCount),
        assetType: AssetType.soq,
      );
      if (sel == null) {
        // Report the wallet's real spendable balance, not the running total of
        // a partial selection — "0.21 SOQ available" on a 1.0 SOQ wallet sent
        // people hunting for funds that were never missing.
        throw InsufficientFundsException(
          available: _utxoService.soqBalanceSat / 100000000,
          requested: amountSat / 100000000,
        );
      }
      selected = sel;
    }

    // ⛔ NO HEAVIER THAN ONE TRANSACTION MAY BE, held here for every caller,
    // before a coin is reserved, a parent read or anything signed. Each
    // selection above took the largest coins first, so no other choice of
    // coins carries [amountSat] in fewer inputs. The send is refused as it
    // stands: the amount is never lowered to what would fit, and no second
    // transaction is made for the rest.
    if (laneWeightFor(inputCount: selected.length, outputCount: outputCount) >
        maxTxLaneWeight) {
      throw TooManyInputsException(
        inputCount: selected.length,
        maxInputs: maxInputsFor(outputCount),
      );
    }

    // SB-8: reserve the selected coins for the duration of this send so a
    // concurrent selection (e.g. a parallel bridge/send flow) can't pick the
    // same UTXOs and double-spend. Reservation is in-memory only (cleared on
    // crash/restart) and released in the finally below — on success the inputs
    // are also removed from the tracker by recordSentTransaction.
    _utxoService.reserveUtxos(selected);
    try {
      await _checkInputValues(selected);

      // The fee this transaction pays, from the SAME function selection
      // priced against — so the amount deducted is the amount collected for,
      // and the change arithmetic below can never come out negative on a
      // selection that was accepted.
      final actualFeeSat = feeFor(selected.length, outputCount);

      // ⛔ NO MORE THAN THE FIGURE THE PERSON SAW. The screen quoted this send
      // from the same coins at the same rate; a selection that now needs more
      // (a coin spent elsewhere since, a rate the caller did not state) is
      // refused here, before anything is signed, and the screen quotes
      // again. The amount is never touched to make room for a fee.
      if (actualFeeSat > feeBoundSat) {
        throw FeeAboveQuoteException(
          feeSat: actualFeeSat,
          quotedSat: feeBoundSat,
        );
      }

      final outputs = <_RawOutput>[];
      final outputVisibility = confidential ? 0x01 : 0x00;
      final recipientSpk = _addressToScriptPubKey(toAddress);
      final changeSpk = _addressToScriptPubKey(myAddress);

      if (isUsdsoq) {
        final usdsoqIn = Utxo.totalValueSat(usdsoqInputs);
        final soqIn = Utxo.totalValueSat(soqFeeInputs);
        final usdsoqChange = usdsoqIn - amountSat; // conservation remainder
        final soqChange = soqIn - actualFeeSat;
        if (usdsoqChange < 0) {
          throw InsufficientFundsException(
            available: usdsoqIn / 100000000,
            requested: amountSat / 100000000);
        }
        if (soqChange < 0) {
          throw InsufficientFundsException(
            available: soqIn / 100000000, requested: actualFeeSat / 100000000);
        }
        // USDSOQ recipient (re-key OP_1 → OP_7 v7 holding). Confidential USDSOQ
        // is not supported yet, so these stay transparent.
        outputs.add(_RawOutput(
          valueSat: amountSat,
          scriptPubKey: _rekeyToV7Holding(recipientSpk),
          visibility: 0x00,
          assetType: kAssetTypeUsdsoq,
        ));
        // USDSOQ change — ALWAYS emitted when non-zero (conservation is exact,
        // NOT subject to the dust threshold; dropping it would destroy USDSOQ).
        if (usdsoqChange > 0) {
          outputs.add(_RawOutput(
            valueSat: usdsoqChange,
            scriptPubKey: _rekeyToV7Holding(changeSpk),
            visibility: 0x00,
            assetType: kAssetTypeUsdsoq,
          ));
        }
        // SOQ fee change (subject to dust).
        if (soqChange >= softDustSat) {
          outputs.add(_RawOutput(
            valueSat: soqChange,
            scriptPubKey: changeSpk,
            visibility: 0x00,
            assetType: kAssetTypeSoq,
          ));
        }
      } else {
        final totalInputSat = Utxo.totalValueSat(selected);
        final changeSat = totalInputSat - amountSat - actualFeeSat;
        if (changeSat < 0) {
          throw InsufficientFundsException(
            available: totalInputSat / 100000000,
            requested: (amountSat + actualFeeSat) / 100000000,
          );
        }
        outputs.add(_RawOutput(
          valueSat: amountSat,
          scriptPubKey: recipientSpk,
          visibility: outputVisibility,
          assetType: kAssetTypeSoq,
        ));
        if (changeSat >= softDustSat) {
          outputs.add(_RawOutput(
            valueSat: changeSat,
            scriptPubKey: changeSpk,
            visibility: outputVisibility,
            assetType: kAssetTypeSoq,
          ));
        }
      }

      // ⛔ THE FEE PAID, not the fee modelled: change under the dust threshold
      // was just dropped into it. SOQ in less SOQ out, computed from the coin
      // values checked against their parent transactions above, may not
      // exceed the figure the person saw either.
      final soqInSat = Utxo.totalValueSat(
          selected.where((u) => u.assetType == AssetType.soq).toList());
      final soqOutSat = outputs
          .where((o) => o.assetType == kAssetTypeSoq)
          .fold<int>(0, (sum, o) => sum + o.valueSat);
      final paidFeeSat = soqInSat - soqOutSat;
      if (paidFeeSat > feeBoundSat) {
        throw FeeAboveQuoteException(
          feeSat: paidFeeSat,
          quotedSat: feeBoundSat,
        );
      }

      // 4. Build unsigned transaction
      final unsignedTx = _buildUnsignedTx(selected, outputs);

      // 5. Sign each input
      final signedTx = _signTransaction(
        unsignedTx,
        selected,
        secretKey,
        publicKey,
      );

      // 6. Broadcast
      debugPrint('TxBuilder: Broadcasting ${signedTx.length ~/ 2} bytes');
      debugPrint('TxBuilder: Raw hex (first 200): ${signedTx.substring(0, signedTx.length.clamp(0, 200))}...');

      // SB-6: once sendRawTransaction answers without an error, the funds have
      // MOVED — the send has succeeded. Broadcast is its own try/catch; only a
      // broadcast failure may propagate as a failed send.
      //
      // ⛔ The id is the builder's own, the hash of the bytes it signed. The
      // reply's text is never the id: a gateway that answers with another
      // transaction's id, or with any other string, cannot put it in the
      // history or on the sent screen.
      //
      // ⛔ The signed bytes and their id are recorded BEFORE the request. A
      // reply that never arrives (a dropped connection, a proxy error, a
      // timeout) leaves the record, and the next send settles it by sending
      // the same bytes again, in place of a new transaction that pays the
      // recipient twice. Only the node's refusal of the bytes themselves
      // ([refusedBytes]) means they did not enter the network, and the record
      // goes with it. The node already holding them (-27) is a send that went
      // through.
      final txid = _txidFromUnsigned(unsignedTx);
      await _utxoService.setPendingBroadcast(PendingBroadcast(
        hex: signedTx,
        txid: txid,
        toAddress: toAddress,
        amountSat: amountSat,
        createdAt: DateTime.now(),
      ));
      try {
        await _rpc.sendRawTransaction(signedTx);
        debugPrint('TxBuilder: Broadcast success — txid=$txid');
      } on RpcException catch (e) {
        debugPrint('TxBuilder: Broadcast FAILED — $e');
        debugPrint('TxBuilder: Full hex length=${signedTx.length ~/ 2}');
        if (e.code != -27) {
          if (!refusedBytes(e)) {
            throw BroadcastReplyLostException(txid, e);
          }
          await _utxoService.clearPendingBroadcast(txid, scope);
          rethrow;
        }
        debugPrint('TxBuilder: the node already holds $txid; sent');
      } catch (e) {
        // A reply that came but cannot be read says nothing of the bytes.
        debugPrint('TxBuilder: Broadcast FAILED — $e');
        throw BroadcastReplyLostException(txid,
            RpcException(code: -1, message: 'No usable reply: $e'));
      }
      await _utxoService.clearPendingBroadcast(txid, scope);

      // 7. Record in UTXO tracker — best-effort bookkeeping, in a SEPARATE
      // try/catch that can ONLY log. A decode/record error here must never flip
      // an already-broadcast tx to "failed" — that mislead users into retrying
      // and double-spending (SS-05).
      await _recordBroadcast(signedTx, myAddress, txid);

      return txid;
    } finally {
      // SB-8: release the reservation on every exit (success, throw, or
      // insufficient-change) so the coins aren't stranded as unspendable.
      _utxoService.releaseUtxos(selected);
    }
  }

  /// Whether [e] is the node's refusal of the bytes themselves: it read
  /// them and did not take them (-22, they do not decode or are invalid;
  /// -25, an input is missing; -26, the mempool's rules refuse them). Every
  /// other answer says nothing of the bytes: no reply (-1), an HTTP status
  /// with no JSON body, a proxy's JSON-RPC error such as -32603, or a node
  /// still loading (-28).
  static bool refusedBytes(RpcException e) =>
      e.code == -22 || e.code == -25 || e.code == -26;

  /// Whether [pending] is on the network, found out by sending its bytes
  /// again: the node takes them, or says it already has them (-27, in its
  /// mempool or in a block). A refusal of the bytes ([refusedBytes]) is
  /// weighed before anything is rebuilt: the tracker holding an output of
  /// the transaction (its change, synced from the indexer) or the node
  /// handing it back by id means it is on the network. Bytes the node cannot
  /// read (-22), with the node's word that it has no such transaction (-5),
  /// never entered it, and the record goes. Inputs gone or in conflict (-25,
  /// -26) without a word of the transaction may still be this send confirmed
  /// and spent on, so the record stays and the send is refused
  /// ([BroadcastUnsettledException]). Any other answer, to the bytes or to
  /// the lookup, keeps the record and fails this send as the first one
  /// failed.
  Future<bool> _settlePendingBroadcast(
      PendingBroadcast pending, PendingScope scope) async {
    debugPrint('TxBuilder: settling the broadcast of ${pending.txid}');
    try {
      await _rpc.sendRawTransaction(pending.hex);
    } on RpcException catch (e) {
      if (e.code != -27) {
        if (!refusedBytes(e)) {
          throw BroadcastReplyLostException(pending.txid, e);
        }
        if (!_utxoService.holdsOutputOf(pending.txid)) {
          final known = await _knownToNode(pending.txid);
          if (known == null) {
            throw BroadcastUnsettledException(
                pending, 'the node gave no answer about it');
          }
          if (known == false) {
            if (e.code != -22) {
              throw BroadcastUnsettledException(pending, e.message);
            }
            debugPrint('TxBuilder: ${pending.txid} never entered the '
                'network ($e); a fresh transaction follows');
            await _utxoService.clearPendingBroadcast(pending.txid, scope);
            return false;
          }
        }
      }
    } catch (e) {
      // A reply that came but cannot be read says nothing of the bytes.
      throw BroadcastReplyLostException(pending.txid,
          RpcException(code: -1, message: 'No usable reply: $e'));
    }
    await _utxoService.clearPendingBroadcast(pending.txid, scope);
    await _recordBroadcast(pending.hex, null, pending.txid);
    return true;
  }

  /// Whether the node can hand back the transaction [txid]: true when it
  /// returns bytes that hash to [txid] (its mempool, or a block with a
  /// transaction index), false when it answers that it has no such
  /// transaction (-5), null on any other answer or none.
  Future<bool?> _knownToNode(String txid) async {
    try {
      final tx = await _rpc.getRawTransaction(txid);
      final bytes = tx['hex'];
      if (bytes is! String) return null;
      return TxParser.parse(bytes).txid == txid ? true : null;
    } on RpcException catch (e) {
      return e.code == -5 ? false : null;
    } catch (_) {
      return null;
    }
  }

  /// Best-effort bookkeeping after a broadcast, in a try/catch that can
  /// ONLY log: the coins the transaction spent leave the tracker and its
  /// change joins it. With no [myAddress] (a settled record) the change is
  /// left to the next sync.
  Future<void> _recordBroadcast(
      String signedTx, String? myAddress, String txid) async {
    try {
      final decodedTx = await _rpc.decodeRawTransaction(signedTx);
      final soqTx = SoqTransaction.fromRpc(decodedTx);
      await _utxoService.recordSentTransaction(soqTx, myAddress ?? '');
    } catch (e) {
      debugPrint('TxBuilder: post-broadcast bookkeeping failed (non-fatal — '
          'txid=$txid is already broadcast): $e');
    }
  }

  /// ⛔ THE VALUES SIGNED ARE THE CHAIN'S. Each input's signature commits to
  /// that input's own value only, so a value the gateway reported is not
  /// signed until it is checked: the coin's parent transaction is fetched,
  /// must hash to the coin's txid, and must hold the reported value at the
  /// coin's output index. A difference, or a parent that cannot be read,
  /// throws [InputValueMismatchException]; a parent that cannot be fetched
  /// throws the gateway's error, and the whole check past
  /// [inputCheckDeadline] a [TimeoutException]. Either way nothing is signed.
  Future<void> _checkInputValues(List<Utxo> inputs) async {
    final clock = Stopwatch()..start();
    // Each parent once, with the first coin it holds for a refusal to name.
    final firstVout = <String, int>{};
    for (final input in inputs) {
      firstVout.putIfAbsent(input.txid.toLowerCase(), () => input.vout);
    }
    final txids = firstVout.keys.toList();
    final parents = <String, ParsedTx>{};
    // The parents go in batches of up to [RpcService.maxBatch] calls, which
    // the public routes count as one request each.
    for (var i = 0; i < txids.length; i += RpcService.maxBatch) {
      final batch = txids.sublist(i, min(i + RpcService.maxBatch, txids.length));
      // Each request waits only for what is left of the deadline, and none
      // starts after it.
      final left = inputCheckDeadline - clock.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('checking the coins\' parents', inputCheckDeadline);
      }
      final raws = await _rpc.getRawTransactionHexes(batch).timeout(left);
      for (final txid in batch) {
        final ParsedTx parent;
        try {
          parent = TxParser.parse(raws[txid]!);
        } catch (_) {
          throw InputValueMismatchException(txid: txid, vout: firstVout[txid]!);
        }
        if (parent.txid != txid) {
          throw InputValueMismatchException(txid: txid, vout: firstVout[txid]!);
        }
        parents[txid] = parent;
      }
    }
    for (final input in inputs) {
      final txid = input.txid.toLowerCase();
      final parent = parents[txid]!;
      if (input.vout < 0 ||
          input.vout >= parent.outputs.length ||
          parent.outputs[input.vout].valueSat != input.valueSat) {
        throw InputValueMismatchException(txid: txid, vout: input.vout);
      }
    }
  }

  /// The scriptPubKey an address pays to (the history sync compares outputs
  /// against it).
  Uint8List scriptPubKeyForAddress(String address) => _addressToScriptPubKey(address);

  /// The fee rate (SOQ/kB) for a caller that states none: the node's
  /// estimate, or the least rate when it does not answer. [feeSatFor]
  /// prices no rate under the least, so a quote at the least rate and a
  /// send that could not ask the node pay the same.
  Future<double> _estimateFee() async {
    try {
      return await _rpc.estimateSmartFee(6); // Target 6-block confirm
    } catch (_) {
      return minFeeRateSoqPerKb;
    }
  }

  /// Convert a Bech32m address to a scriptPubKey.
  ///
  /// Version-aware: the decoded witness version determines the OP_N opcode.
  ///   - v1 → OP_1 (0x51) — Dilithium single-key (SOQ or legacy USDSOQ)
  ///   - v5 → OP_5 (0x55) — USDSOQ authority marker
  ///   - v7 → OP_7 (0x57) — USDSOQ v7 holding
  /// Only for a version in [supportedWitnessVersions] of the network this
  /// builder sends on: v1 alone on mainnet.
  ///
  /// See: soqucoin-build/src/wallet/rpcwallet.cpp:145
  ///      WitnessV1ScriptHash dest(pubkeyHash);
  Uint8List _addressToScriptPubKey(String address) {
    // Decode Bech32m to get the witness program (32-byte SHA-256 hash)
    final decoded = _decodeBech32m(address);
    final witnessProgram = decoded.program;

    if (witnessProgram.length != 32) {
      throw ArgumentError(
        'Invalid witness program: expected 32 bytes, got ${witnessProgram.length}. '
        'Address may be using old BLAKE2b-160 format (SOQ-INFRA-009).',
      );
    }

    // Defence in depth: validateAddress already rejects unsupported versions,
    // but this is the function that actually mints the scriptPubKey, so it
    // refuses too. Never build a script for a version this chain cannot spend.
    final witVer = decoded.witnessVersion;
    final network = _rpc.network;
    if (!isSupportedWitnessVersion(witVer, network)) {
      throw ArgumentError(
        'Refusing to build a scriptPubKey for witness v$witVer: this chain does '
        'not spend that version, so the output would be anyone-can-spend '
        '(bead pat-v2-anyone-can-spend-ae6u). Supported on '
        '${network.displayName}: '
        '${supportedWitnessVersions(network).join(", ")}.',
      );
    }

    // Build scriptPubKey: OP_N + PUSH_32 (0x20) + 32-byte program
    // OP_0 = 0x00, OP_N = 0x50 + N for N >= 1
    final opcode = witVer == 0 ? 0x00 : 0x50 + witVer;
    final script = Uint8List(34);
    script[0] = opcode;
    script[1] = 0x20; // Push 32 bytes
    script.setRange(2, 34, witnessProgram);
    return script;
  }

  /// Re-key a witness-v1 Dilithium scriptPubKey to a v7 USDSOQ holding.
  ///
  /// Input:  OP_1 (0x51) || PUSH_32 (0x20) || [32-byte pubkey hash]
  /// Output: OP_7 (0x57) || PUSH_32 (0x20) || [same 32-byte hash]
  ///
  /// Mirrors Go's V7HoldingFromRecipientScript (v7_holding.go) and
  /// C++ rpc/usdsoq.cpp:usdsoqmint. Only v1 inputs are accepted;
  /// v7 inputs pass through unchanged (already a holding).
  Uint8List _rekeyToV7Holding(Uint8List spk) {
    if (spk.length != 34 || spk[1] != 0x20) {
      throw ArgumentError(
        'USDSOQ holding requires a 34-byte witness program, got ${spk.length}',
      );
    }
    // Already v7 — pass through (spending an existing v7 holding's change)
    if (spk[0] == kOpWitnessV7) return spk;
    // Must be v1 — reject other versions
    if (spk[0] != kOpWitnessV1) {
      throw ArgumentError(
        'USDSOQ destination must be witness v1 (Dilithium), '
        'got 0x${spk[0].toRadixString(16)}',
      );
    }
    final v7 = Uint8List.fromList(spk);
    v7[0] = kOpWitnessV7;
    return v7;
  }

  /// The BIP143 scriptCode used when SIGNING [input].
  ///
  /// A v7 USDSOQ holding must be signed against its real on-chain scriptPubKey
  /// OP_7`<program>` — that is what the node uses as the scriptCode when it verifies.
  /// The UTXO tracker can hold the v1 form OP_1`<program>` for a USDSOQ coin (refresh()
  /// updates assetType from the chain but not the stored SPK), so the correct scriptCode
  /// is derived from the input's ASSET TYPE, not the stored prefix. This is the single
  /// source of truth for step 5 of _computeBip143Sighash.
  Uint8List _scriptCodeForInput(Utxo input) {
    final storedSpk = Uint8List.fromList(hex.decode(input.scriptPubKey));
    return input.assetType == AssetType.usdsoq
        ? _rekeyToV7Holding(storedSpk)
        : storedSpk;
  }

  // ── Test hooks (CTxOut migration Phase 3) ──
  // The v7 send-path re-keying helpers are private; these @visibleForTesting wrappers
  // let test/v7_holding_test.dart behaviour-test them. Not for normal callers.
  @visibleForTesting
  Uint8List debugRekeyToV7Holding(Uint8List spk) => _rekeyToV7Holding(spk);
  @visibleForTesting
  Uint8List debugScriptCodeForInput(Utxo input) => _scriptCodeForInput(input);
  @visibleForTesting
  Uint8List debugAddressToScriptPubKey(String address) =>
      _addressToScriptPubKey(address);

  /// Build an unsigned transaction (raw bytes).
  Uint8List _buildUnsignedTx(List<Utxo> inputs, List<_RawOutput> outputs) {
    final buf = BytesBuilder();

    // Version (little-endian uint32) — v2 enables BIP68/BIP112 (CSV)
    buf.add(_uint32LE(2));

    // Input count (varint)
    buf.add(_varint(inputs.length));

    // Inputs
    for (final input in inputs) {
      // Previous txid (reversed — internal byte order)
      buf.add(_hexToReversed(input.txid));
      // Previous vout (little-endian uint32)
      buf.add(_uint32LE(input.vout));
      // ScriptSig (empty for unsigned)
      buf.add(_varint(0));
      // Sequence
      buf.add(_uint32LE(0xFFFFFFFF));
    }

    // Output count (varint)
    buf.add(_varint(outputs.length));

    // Outputs (Soqucoin CTxOut: value + scriptPubKey + nVisibility + nAssetType)
    for (final output in outputs) {
      // Value (little-endian int64)
      buf.add(_int64LE(output.valueSat));
      // ScriptPubKey
      buf.add(_varint(output.scriptPubKey.length));
      buf.add(output.scriptPubKey);
      // Phase 4: CTxOut is byte-less — no nVisibility/nAssetType (asset/visibility = witness version).
    }

    // Lock time
    buf.add(_uint32LE(0));

    return buf.toBytes();
  }

  /// The txid (display order) of a tx from its NON-witness serialization. For a
  /// segwit tx the witness data doesn't affect the txid, so the unsigned form
  /// ([_buildUnsignedTx] — empty scriptSigs) IS the txid preimage. Computed
  /// locally (sha256d, reversed) so the unbroadcast funding flow needs no RPC
  /// (the node's `decoderawtransaction` is rejected by the proxy backend).
  String _txidFromUnsigned(Uint8List unsignedTx) {
    final first = sha256.convert(unsignedTx);
    final second = sha256.convert(first.bytes);
    return hex.encode(second.bytes.reversed.toList());
  }

  /// Sign all inputs of the transaction.
  ///
  /// For each input, we:
  ///   1. Create a BIP143 sighash (witness v0 sighash algorithm)
  ///   2. Sign the sighash with ML-DSA-44
  ///   3. Build the witness stack: [sig||hashtype, 0x00||pubkey]
  String _signTransaction(
    Uint8List unsignedTx,
    List<Utxo> inputs,
    Uint8List secretKey,
    Uint8List publicKey,
  ) {
    final pubBytes = publicKey;
    // Witness pubkey is prefixed with 0x00 (NIST FIPS 204 Table 3)
    final witnessPubkey = Uint8List(pubBytes.length + 1);
    witnessPubkey[0] = 0x00;
    witnessPubkey.setRange(1, witnessPubkey.length, pubBytes);

    // Precompute BIP143 components
    final hashPrevouts = _computeHashPrevouts(inputs);
    final hashSequence = _computeHashSequence(inputs);
    final hashOutputs = _computeHashOutputs(unsignedTx, inputs.length);

    debugPrint('TxBuilder: hashPrevouts=${hex.encode(hashPrevouts)}');
    debugPrint('TxBuilder: hashSequence=${hex.encode(hashSequence)}');
    debugPrint('TxBuilder: hashOutputs=${hex.encode(hashOutputs)}');
    debugPrint('TxBuilder: witnessPubkey len=${witnessPubkey.length}');

    final witnessStacks = <List<Uint8List>>[];
    final native = DilithiumNative.instance;

    for (var i = 0; i < inputs.length; i++) {
      // BIP143 sighash for this input
      final sighash = _computeBip143Sighash(
        inputs, i, hashPrevouts, hashSequence, hashOutputs, unsignedTx,
      );

      debugPrint('TxBuilder: sighash[$i]=${hex.encode(sighash)}');
      debugPrint('TxBuilder: input[$i] txid=${inputs[i].txid} vout=${inputs[i].vout} valueSat=${inputs[i].valueSat}');
      debugPrint('TxBuilder: input[$i] scriptPubKey=${inputs[i].scriptPubKey}');

      // Sign with native FIPS 204 ML-DSA-44 (same C code as the node)
      final sigBytes = native.sign(sighash, secretKey);

      // Append SIGHASH_ALL byte
      final sigWithHashType = Uint8List(sigBytes.length + 1);
      sigWithHashType.setRange(0, sigBytes.length, sigBytes);
      sigWithHashType[sigBytes.length] = 0x01; // SIGHASH_ALL

      // Witness stack: [sig+hashtype, pubkey_with_prefix]
      witnessStacks.add([sigWithHashType, witnessPubkey]);
    }

    // Build segwit serialized transaction
    return _buildWitnessTxHex(inputs, unsignedTx, witnessStacks);
  }

  /// Compute hashPrevouts for BIP143 (double SHA-256 of all outpoints)
  Uint8List _computeHashPrevouts(List<Utxo> inputs) {
    final buf = BytesBuilder();
    for (final input in inputs) {
      buf.add(_hexToReversed(input.txid));
      buf.add(_uint32LE(input.vout));
    }
    final first = sha256.convert(buf.toBytes());
    final second = sha256.convert(first.bytes);
    return Uint8List.fromList(second.bytes);
  }

  /// Compute hashSequence for BIP143 (double SHA-256 of all sequences)
  Uint8List _computeHashSequence(List<Utxo> inputs) {
    final buf = BytesBuilder();
    for (var i = 0; i < inputs.length; i++) {
      buf.add(_uint32LE(0xFFFFFFFF));
    }
    final first = sha256.convert(buf.toBytes());
    final second = sha256.convert(first.bytes);
    return Uint8List.fromList(second.bytes);
  }

  /// Compute hashOutputs for BIP143 (double SHA-256 of all serialized outputs).
  /// Per BIP143: each output is serialized as value+scriptPubKey+nVisibility+nAssetType.
  /// The output count varint is NOT included (matches node's `for(txout: vout) ss<<txout`).
  Uint8List _computeHashOutputs(Uint8List unsignedTx, int inputCount) {
    final outputs = _parseOutputs(unsignedTx, inputCount);
    final buf = BytesBuilder();
    for (final output in outputs) {
      buf.add(_int64LE(output.valueSat));
      // scriptPubKey with CompactSize length prefix
      buf.add(_varint(output.scriptPubKey.length));
      buf.add(output.scriptPubKey);
      // Phase 4: byte-less CTxOut — no nVisibility/nAssetType in the BIP143 output commitment.
    }
    final first = sha256.convert(buf.toBytes());
    final second = sha256.convert(first.bytes);
    return Uint8List.fromList(second.bytes);
  }

  /// Compute BIP143 sighash for a witness v1 input.
  ///
  /// BIP143 preimage:
  ///   1. nVersion (4)
  ///   2. hashPrevouts (32)
  ///   3. hashSequence (32)
  ///   4. outpoint being spent (36)
  ///   5. scriptCode of the input (serialized as script)
  ///   6. value of the output being spent (8)
  ///   7. nSequence of the input (4)
  ///   8. hashOutputs (32)
  ///   9. nLockTime (4)
  ///  10. sighash type (4)
  Uint8List _computeBip143Sighash(
    List<Utxo> inputs,
    int inputIndex,
    Uint8List hashPrevouts,
    Uint8List hashSequence,
    Uint8List hashOutputs,
    Uint8List unsignedTx,
  ) {
    final buf = BytesBuilder();

    // 1. nVersion (must match TX version for valid sighash)
    buf.add(_uint32LE(2));

    // 2. hashPrevouts
    buf.add(hashPrevouts);

    // 3. hashSequence
    buf.add(hashSequence);

    // 4. outpoint (txid + vout)
    buf.add(_hexToReversed(inputs[inputIndex].txid));
    buf.add(_uint32LE(inputs[inputIndex].vout));

    // 5. scriptCode — the scriptPubKey of the output being spent, length-prefixed.
    //    CRITICAL (v7 USDSOQ): the node verifies a v7 holding against its ACTUAL on-chain
    //    scriptPubKey OP_7<program> (interpreter.cpp CheckSig passes the v7 SPK as the
    //    scriptCode). The UTXO tracker can hand us the v1 form OP_1<program> for a USDSOQ
    //    coin — refresh() updates assetType from the chain but does NOT re-key the stored
    //    scriptPubKey — so we must derive the scriptCode from the input's ASSET TYPE, not
    //    the stored prefix. Signing a v7 input with the v1 scriptCode differs by exactly
    //    one byte (0x51 vs 0x57) → wrong sighash → NULLFAIL at block validation: the tx
    //    relays and sits in the mempool but can NEVER be mined (empty blocks). Verified
    //    against the live failing tx daf9fd85 (node NULLFAIL; sig verifies only under the
    //    v1 scriptCode — proving the app signed the v7 input with OP_1).
    final scriptCode = _scriptCodeForInput(inputs[inputIndex]);
    buf.add(_varint(scriptCode.length));
    buf.add(scriptCode);

    // 6. value of the output being spent (satoshis, int64 LE)
    buf.add(_int64LE(inputs[inputIndex].valueSat));

    // 7. nSequence
    buf.add(_uint32LE(0xFFFFFFFF));

    // 8. hashOutputs
    buf.add(hashOutputs);

    // 9. nLockTime
    buf.add(_uint32LE(0));

    // 10. sighash type
    buf.add(_uint32LE(1)); // SIGHASH_ALL

    // Double SHA-256
    final first = sha256.convert(buf.toBytes());
    final second = sha256.convert(first.bytes);
    return Uint8List.fromList(second.bytes);
  }

  /// Extract the output section from an unsigned transaction.
  Uint8List _extractOutputSection(Uint8List tx, int inputCount) {
    var offset = 4; // Skip version

    // Skip input count varint
    final (inCount, inCountLen) = _readVarint(tx, offset);
    offset += inCountLen;

    // Skip all inputs
    for (var i = 0; i < inCount; i++) {
      offset += 32; // txid
      offset += 4;  // vout
      final (scriptLen, scriptLenSize) = _readVarint(tx, offset);
      offset += scriptLenSize + scriptLen; // scriptSig
      offset += 4;  // sequence
    }

    // Everything from here to locktime is outputs
    final outputStart = offset;
    final outputEnd = tx.length - 4; // Exclude locktime
    return tx.sublist(outputStart, outputEnd);
  }

  /// Parse outputs from unsigned tx for rebuilding.
  List<_RawOutput> _parseOutputs(Uint8List tx, int inputCount) {
    var offset = 4; // skip version

    // Skip input count
    final (_, inCountLen) = _readVarint(tx, offset);
    offset += inCountLen;

    // Skip inputs
    for (var i = 0; i < inputCount; i++) {
      offset += 36; // txid + vout
      final (scriptLen, scriptLenSize) = _readVarint(tx, offset);
      offset += scriptLenSize + scriptLen + 4; // scriptSig + sequence
    }

    // Read output count
    final (outCount, outCountLen) = _readVarint(tx, offset);
    offset += outCountLen;

    final outputs = <_RawOutput>[];
    for (var i = 0; i < outCount; i++) {
      final valueSat = _readInt64LE(tx, offset);
      offset += 8;
      final (spkLen, spkLenSize) = _readVarint(tx, offset);
      offset += spkLenSize;
      final spk = tx.sublist(offset, offset + spkLen);
      offset += spkLen;
      // Phase 4: CTxOut is byte-less (no nVisibility/nAssetType) — output ends at the script.
      outputs.add(_RawOutput(
        valueSat: valueSat,
        scriptPubKey: spk,
      ));
    }

    return outputs;
  }

  /// Build the signed transaction in segwit (BIP141) serialization format.
  ///
  /// Format: version + marker(0x00) + flag(0x01) + inputs (empty scriptSig)
  ///         + outputs + witness data + locktime
  String _buildWitnessTxHex(
    List<Utxo> inputs,
    Uint8List unsignedTx,
    List<List<Uint8List>> witnessStacks,
  ) {
    final buf = BytesBuilder();
    final outputs = _parseOutputs(unsignedTx, inputs.length);

    // Version — v2 for BIP68/BIP112 (CSV) support
    buf.add(_uint32LE(2));

    // Segwit marker + flag
    buf.addByte(0x00); // marker
    buf.addByte(0x01); // flag

    // Inputs (scriptSig is EMPTY for witness inputs)
    buf.add(_varint(inputs.length));
    for (var i = 0; i < inputs.length; i++) {
      buf.add(_hexToReversed(inputs[i].txid));
      buf.add(_uint32LE(inputs[i].vout));
      buf.add(_varint(0)); // empty scriptSig
      buf.add(_uint32LE(0xFFFFFFFF));
    }

    // Outputs (Phase 4: byte-less CTxOut — value + scriptPubKey, no nVisibility/nAssetType)
    buf.add(_varint(outputs.length));
    for (final output in outputs) {
      buf.add(_int64LE(output.valueSat));
      buf.add(_varint(output.scriptPubKey.length));
      buf.add(output.scriptPubKey);
    }

    // Witness data — one stack per input
    for (final stack in witnessStacks) {
      buf.add(_varint(stack.length)); // number of items
      for (final item in stack) {
        buf.add(_varint(item.length)); // item length
        buf.add(item);
      }
    }

    // Lock time
    buf.add(_uint32LE(0));

    return hex.encode(buf.toBytes());
  }

  // ── Bech32m Decoding (BIP350 compliant) ──

  /// Valid Bech32m character set.
  static const _bech32Charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

  /// Expected HRP for each network — 'sq' on mainnet, 'ssq' on stagenet.
  /// Network-scoped so a stagenet address can never be paid from a mainnet
  /// wallet (or vice-versa): coins sent across networks are unrecoverable.
  static String _expectedHrp(SoqNetwork network) =>
      network == SoqNetwork.stagenet ? 'ssq' : 'sq';

  /// Validate a Soqucoin address without decoding.
  ///
  /// Returns `null` if valid, or an error message if invalid.
  /// Use this in the UI before calling [sendTransaction].
  static String? validateAddress(String address, SoqNetwork network) {
    if (address.isEmpty) return 'Address is empty';
    if (address.length < 14) return 'Address too short';
    if (address.length > 90) return 'Address too long'; // BIP173 limit

    // Must be all lowercase or all uppercase (not mixed)
    if (address != address.toLowerCase() && address != address.toUpperCase()) {
      return 'Mixed case not allowed in Bech32m';
    }
    final addr = address.toLowerCase();

    // Find separator
    final sepPos = addr.lastIndexOf('1');
    if (sepPos < 1 || sepPos + 7 > addr.length) {
      return 'Invalid address format';
    }

    // Validate HRP against the wallet's current network
    final hrp = addr.substring(0, sepPos);
    if (hrp != _expectedHrp(network)) {
      if (hrp == 'sq' && network == SoqNetwork.stagenet) {
        return 'This is a mainnet address — you are on stagenet';
      }
      if (hrp == 'ssq' && network == SoqNetwork.mainnet) {
        return 'This is a stagenet (test) address — you are on mainnet';
      }
      return 'Unknown address prefix: $hrp';
    }

    // Validate data characters
    final dataPart = addr.substring(sepPos + 1);
    for (final c in dataPart.codeUnits) {
      if (!_bech32Charset.contains(String.fromCharCode(c))) {
        return 'Invalid character in address: ${String.fromCharCode(c)}';
      }
    }

    // Verify Bech32m checksum
    final data = dataPart.split('').map((c) => _bech32Charset.indexOf(c)).toList();
    if (!_verifyBech32mChecksum(hrp, data)) {
      return 'Invalid checksum — address may be mistyped';
    }

    // Validate witness program length
    final payload = data.sublist(0, data.length - 6);
    if (payload.isEmpty) return 'Missing witness version';
    final program = _convertBitsStatic(payload.sublist(1), 5, 8, pad: false);
    if (program.length != 32) {
      return 'Invalid witness program length: ${program.length} (expected 32)';
    }

    // Reject witness versions this network does not spend. A well-formed
    // address at an unsupported version is NOT a valid Soqucoin destination:
    // paying it creates an anyone-can-spend output whose funds any observer
    // can sweep. Caught here, at validation time, so nothing reaches script
    // construction. The set is the network's: v5 and v7 pass on stagenet only.
    final witnessVersion = payload[0];
    if (!isSupportedWitnessVersion(witnessVersion, network)) {
      return 'Unsupported address type (witness v$witnessVersion). '
          'Sending here would lose your funds. Soqucoin addresses are witness v1.';
    }

    return null; // Valid
  }

  /// Bech32m polymod per BIP350.
  static int _bech32Polymod(List<int> values) {
    const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
    var chk = 1;
    for (final v in values) {
      final b = chk >> 25;
      chk = ((chk & 0x1ffffff) << 5) ^ v;
      for (var i = 0; i < 5; i++) {
        chk ^= ((b >> i) & 1) != 0 ? gen[i] : 0;
      }
    }
    return chk;
  }

  /// Expand HRP for checksum calculation per BIP173/350.
  static List<int> _bech32HrpExpand(String hrp) {
    final result = <int>[];
    for (final c in hrp.codeUnits) {
      result.add(c >> 5);
    }
    result.add(0);
    for (final c in hrp.codeUnits) {
      result.add(c & 31);
    }
    return result;
  }

  /// Verify Bech32m checksum (BIP350: constant = 0x2bc830a3).
  static bool _verifyBech32mChecksum(String hrp, List<int> data) {
    const bech32mConst = 0x2bc830a3;
    final values = _bech32HrpExpand(hrp) + data;
    return _bech32Polymod(values) == bech32mConst;
  }

  /// Static version of _convertBits for use in validateAddress.
  static List<int> _convertBitsStatic(List<int> data, int fromBits, int toBits,
      {bool pad = true}) {
    var acc = 0;
    var bits = 0;
    final result = <int>[];
    final maxv = (1 << toBits) - 1;
    for (final value in data) {
      acc = (acc << fromBits) | value;
      bits += fromBits;
      while (bits >= toBits) {
        bits -= toBits;
        result.add((acc >> bits) & maxv);
      }
    }
    if (pad && bits > 0) {
      result.add((acc << (toBits - bits)) & maxv);
    }
    return result;
  }

  _Bech32mDecoded _decodeBech32m(String address) {
    final addr = address.toLowerCase();

    // Validate before decoding — catches all malformed addresses and
    // enforces the network-HRP match on the tx-build path as well.
    final error = validateAddress(addr, _rpc.network);
    if (error != null) {
      throw ArgumentError('Invalid Soqucoin address: $error');
    }

    final pos = addr.lastIndexOf('1');
    final hrp = addr.substring(0, pos);
    final data = addr
        .substring(pos + 1)
        .split('')
        .map((c) => _bech32Charset.indexOf(c))
        .toList();

    // Remove checksum (last 6 chars) — already verified by validateAddress
    final payload = data.sublist(0, data.length - 6);

    // Convert from 5-bit to 8-bit (skip witness version byte)
    final witnessVersion = payload[0];
    final program =
        _convertBitsStatic(payload.sublist(1), 5, 8, pad: false);

    return _Bech32mDecoded(
      hrp: hrp,
      witnessVersion: witnessVersion,
      program: Uint8List.fromList(program),
    );
  }

  List<int> _convertBits(List<int> data, int fromBits, int toBits,
      {bool pad = true}) {
    var acc = 0;
    var bits = 0;
    final result = <int>[];
    final maxv = (1 << toBits) - 1;

    for (final value in data) {
      acc = (acc << fromBits) | value;
      bits += fromBits;
      while (bits >= toBits) {
        bits -= toBits;
        result.add((acc >> bits) & maxv);
      }
    }

    if (pad && bits > 0) {
      result.add((acc << (toBits - bits)) & maxv);
    }

    return result;
  }

  // ── Push data encoding ──

  Uint8List _pushData(Uint8List data) {
    final buf = BytesBuilder();
    final len = data.length;

    if (len < 76) {
      buf.addByte(len);
    } else if (len <= 0xFF) {
      buf.addByte(0x4c); // OP_PUSHDATA1
      buf.addByte(len);
    } else if (len <= 0xFFFF) {
      buf.addByte(0x4d); // OP_PUSHDATA2
      buf.addByte(len & 0xFF);
      buf.addByte((len >> 8) & 0xFF);
    } else {
      buf.addByte(0x4e); // OP_PUSHDATA4
      buf.add(_uint32LE(len));
    }

    buf.add(data);
    return buf.toBytes();
  }

  // ── Serialization Helpers ──

  Uint8List _uint32LE(int value) {
    final bytes = Uint8List(4);
    bytes[0] = value & 0xFF;
    bytes[1] = (value >> 8) & 0xFF;
    bytes[2] = (value >> 16) & 0xFF;
    bytes[3] = (value >> 24) & 0xFF;
    return bytes;
  }

  Uint8List _int64LE(int value) {
    final bytes = Uint8List(8);
    for (var i = 0; i < 8; i++) {
      bytes[i] = (value >> (i * 8)) & 0xFF;
    }
    return bytes;
  }

  int _readInt64LE(Uint8List data, int offset) {
    var value = 0;
    for (var i = 0; i < 8; i++) {
      value |= data[offset + i] << (i * 8);
    }
    return value;
  }

  Uint8List _varint(int value) {
    if (value < 0xFD) {
      return Uint8List.fromList([value]);
    } else if (value <= 0xFFFF) {
      return Uint8List.fromList([0xFD, value & 0xFF, (value >> 8) & 0xFF]);
    } else if (value <= 0xFFFFFFFF) {
      final bytes = Uint8List(5);
      bytes[0] = 0xFE;
      bytes[1] = value & 0xFF;
      bytes[2] = (value >> 8) & 0xFF;
      bytes[3] = (value >> 16) & 0xFF;
      bytes[4] = (value >> 24) & 0xFF;
      return bytes;
    } else {
      final bytes = Uint8List(9);
      bytes[0] = 0xFF;
      for (var i = 0; i < 8; i++) {
        bytes[i + 1] = (value >> (i * 8)) & 0xFF;
      }
      return bytes;
    }
  }

  (int, int) _readVarint(Uint8List data, int offset) {
    final first = data[offset];
    if (first < 0xFD) return (first, 1);
    if (first == 0xFD) {
      return (data[offset + 1] | (data[offset + 2] << 8), 3);
    }
    if (first == 0xFE) {
      return (
        data[offset + 1] |
            (data[offset + 2] << 8) |
            (data[offset + 3] << 16) |
            (data[offset + 4] << 24),
        5
      );
    }
    // 0xFF — 8-byte int
    var value = 0;
    for (var i = 0; i < 8; i++) {
      value |= data[offset + 1 + i] << (i * 8);
    }
    return (value, 9);
  }

  /// Convert hex txid string to reversed bytes (internal byte order).
  Uint8List _hexToReversed(String hexStr) {
    final bytes = hex.decode(hexStr);
    return Uint8List.fromList(bytes.reversed.toList());
  }
}


/// Internal output representation.
class _RawOutput {
  final int valueSat;
  final Uint8List scriptPubKey;
  final int visibility; // 0x00 = transparent, 0x01 = confidential
  final int assetType;  // 0x00 = SOQ, 0x01 = USDSOQ
  const _RawOutput({
    required this.valueSat,
    required this.scriptPubKey,
    this.visibility = 0x00,
    this.assetType = kAssetTypeSoq,
  });
}

/// Bech32m decode result.
class _Bech32mDecoded {
  final String hrp;
  final int witnessVersion;
  final Uint8List program;
  const _Bech32mDecoded({
    required this.hrp,
    required this.witnessVersion,
    required this.program,
  });
}

/// Thrown by a send when the broadcast before it, whose reply was lost,
/// turns out to be on the network and is not this send (another recipient
/// or amount). That earlier send is done; this one was not made.
class EarlierSendSettledException implements Exception {
  final PendingBroadcast earlier;

  const EarlierSendSettledException(this.earlier);

  @override
  String toString() =>
      'EarlierSendSettled: the send of ${earlier.amountSat / 100000000} SOQ '
      'tried before went through (${earlier.txid}); this one was not made';
}

/// Thrown by a send when a broadcast, its own or an earlier send's sent
/// again, got no answer that says what became of the bytes: no reply, an
/// HTTP status with no JSON body, or a code from a proxy or a node that did
/// not read them. The transaction [txid] may be on the network; its record
/// stays, and the next send settles it before anything else. The code and
/// the text are the answer's, so it reads as the [RpcException] it was.
class BroadcastReplyLostException extends RpcException {
  final String txid;

  BroadcastReplyLostException(this.txid, RpcException answer)
      : super(code: answer.code, message: answer.message);
}

/// Thrown by a send while the broadcast before it, whose reply was lost,
/// can be neither confirmed nor ruled out: the node refuses its bytes for
/// their inputs and has no word of the transaction. No new transaction is
/// built until the wallet's refresh finds it at the indexer or rules it
/// out.
class BroadcastUnsettledException implements Exception {
  final PendingBroadcast earlier;
  final String reason;

  const BroadcastUnsettledException(this.earlier, this.reason);

  @override
  String toString() =>
      'BroadcastUnsettled: the send of ${earlier.amountSat / 100000000} SOQ '
      'tried before (${earlier.txid}) is neither confirmed nor ruled out: '
      '$reason';
}

/// The fee a send pays, quoted from the coins it would take: the figure the
/// send screen shows and the bound the builder then holds the send to.
class FeeQuote {
  final int amountSat;
  final double feePerKb;
  final int inputCount;
  final int feeSat;

  const FeeQuote({
    required this.amountSat,
    required this.feePerKb,
    required this.inputCount,
    required this.feeSat,
  });

  double get feeSoq => feeSat / 100000000;
}

/// The most one SOQ send carries from the coins held, as
/// [TxBuilder.soqSendCeiling] reads it.
class SendCeiling {
  /// The largest amount one transaction sends, in koinu; zero when no coin
  /// covers the fee of spending it.
  final int mostSat;

  /// The largest amount the coins carry in one transaction of any weight,
  /// in koinu: the coins taken the largest first, less the fee of spending
  /// them, leaving out a coin worth less than the fee its input adds. An
  /// amount above it is more than the coins cover with the fee.
  final int mostAtAnyWeightSat;

  /// What the coins the wallet can spend now hold, in koinu, before any
  /// fee. What the wallet holds above it, with what the mempool moves
  /// counted, no send can take yet.
  final int heldSat;

  /// Whether [TxBuilder.maxTxLaneWeight] is what holds [mostSat] down: the
  /// wallet's coins would carry more in a heavier transaction.
  bool get heldToWeight => mostAtAnyWeightSat > mostSat;

  const SendCeiling({
    required this.mostSat,
    required this.mostAtAnyWeightSat,
    required this.heldSat,
  });
}

/// Thrown, before anything is signed, when the fee a send would pay is above
/// the figure its caller showed (or above [TxBuilder.defaultMaxFeeSat] when
/// it showed none).
class FeeAboveQuoteException implements Exception {
  final int feeSat;
  final int quotedSat;

  const FeeAboveQuoteException({required this.feeSat, required this.quotedSat});

  @override
  String toString() =>
      'FeeAboveQuote: the send would pay ${feeSat / 100000000} SOQ, '
      'above the ${quotedSat / 100000000} SOQ shown';
}

/// Thrown, before any request and before anything is signed, when a send's
/// amount is under the least a send carries ([TxBuilder.softDustSat]).
class AmountBelowMinimumException implements Exception {
  final int amountSat;
  final int minimumSat;

  const AmountBelowMinimumException(
      {required this.amountSat, required this.minimumSat});

  @override
  String toString() =>
      'AmountBelowMinimum: a send of $amountSat koinu, and the least a send '
      'carries is $minimumSat koinu';
}

/// Thrown, before anything is signed, when a coin's reported value is not the
/// value its parent transaction holds, or the parent cannot be read.
class InputValueMismatchException implements Exception {
  final String txid;
  final int vout;

  const InputValueMismatchException({required this.txid, required this.vout});

  @override
  String toString() =>
      'InputValueMismatch: the value reported for coin $txid:$vout is not '
      'the value its parent transaction holds';
}

/// Thrown, before a coin is reserved, a parent read or anything signed, when
/// the coins a send takes would make a transaction heavier than
/// [TxBuilder.maxTxLaneWeight].
class TooManyInputsException implements Exception {
  final int inputCount;
  final int maxInputs;

  const TooManyInputsException(
      {required this.inputCount, required this.maxInputs});

  @override
  String toString() =>
      'TooManyInputs: the send takes $inputCount coins, and one transaction '
      'spends $maxInputs at most';
}

/// Thrown when the wallet doesn't have enough UTXOs for a transaction.
class InsufficientFundsException implements Exception {
  final double available;
  final double requested;

  const InsufficientFundsException({
    required this.available,
    required this.requested,
  });

  @override
  String toString() =>
      'Insufficient funds: ${available.toStringAsFixed(4)} SOQ available, '
      '${requested.toStringAsFixed(4)} SOQ requested';
}
