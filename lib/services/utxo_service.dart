import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../models/pending_broadcast.dart';
import '../models/utxo.dart';
import '../models/transaction.dart';
import '../models/wallet_keys.dart';
import '../models/wallet_record.dart';
import 'rpc_service.dart';
import 'secure_storage_service.dart' show kSharedSecureStorage;

/// The partition a broadcast's record is kept under: one wallet on one
/// network.
typedef PendingScope = ({String walletId, SoqNetwork network});

/// Manages UTXO tracking for the wallet.
///
/// Since Soqucoin (Dogecoin-derived) doesn't expose `scantxoutset` or
/// `listunspent` via public RPC, UTXOs are tracked client-side:
///   1. When we receive a tx, we add the UTXO
///   2. When we spend a tx, we remove the consumed UTXOs and add change
///   3. Each UTXO is verified against the node via `gettxout` before spending
///
/// For initial wallet recovery (restore from seed), a future block explorer
/// integration will scan historical transactions.
class UtxoService {
  final RpcService _rpc;
  final FlutterSecureStorage _storage;

  /// Current network — determines storage partition.
  SoqNetwork _network;

  /// Which wallet's coins this instance is holding.
  ///
  /// Defaults to the wallet that predates the registry, whose partition is
  /// the un-prefixed key this service has always written. An instance that
  /// is never told otherwise therefore behaves exactly as it did before.
  String _walletId = WalletRecord.primaryId;

  /// The partition: one per wallet, and one per network inside that.
  ///
  /// ⛔ The coin set is what the transaction builder selects inputs from. A
  /// key that is not scoped to the open wallet hands one wallet another
  /// wallet's outpoints, which it cannot sign for and must never try to.
  String get _storageKey =>
      WalletRecord.scopeKey(_walletId, 'soq_utxo_set_${_network.name}');

  /// The wallet this instance is holding coins for.
  String get walletId => _walletId;

  /// Advanced every time the partition moves to another wallet or network.
  /// A [load] whose read began under an older value is answering for a
  /// partition that is no longer open, and publishes nothing.
  int _partition = 0;

  /// In-memory UTXO set.
  final List<Utxo> _utxos = [];

  /// SB-8: outpoints ("txid:vout") reserved for an in-flight send. TRANSIENT —
  /// never persisted, so a crash/restart clears all reservations (no risk of
  /// permanently stranding coins).
  final Set<String> _reserved = {};

  UtxoService(this._rpc, {FlutterSecureStorage? storage, SoqNetwork network = SoqNetwork.stagenet})
      : _storage = storage ?? kSharedSecureStorage,
        _network = network;

  /// Switch network partition. Clears in-memory UTXOs and reloads
  /// from the new network's storage key.
  Future<void> setNetwork(SoqNetwork network) async {
    if (network == _network) return;
    _network = network;
    _partition++;
    _utxos.clear();
    _pendingBroadcast = null;
    await load();
    debugPrint('UtxoService: Switched to ${network.name} '
        '(${_utxos.length} UTXOs loaded)');
  }

  /// Set network partition without reloading — use during boot when
  /// [load] is called separately immediately after.
  void setNetworkSync(SoqNetwork network) {
    if (network == _network) return;
    _network = network;
    _partition++;
    _pendingBroadcast = null;
  }

  /// Open [walletId]'s partition, dropping the coins held for the previous
  /// one and reading the new wallet's set.
  ///
  /// The in-memory set is cleared BEFORE the read, so a failed read leaves
  /// no coin from the previous wallet behind to be offered as spendable.
  Future<void> setWallet(String walletId) async {
    if (walletId == _walletId) return;
    _walletId = walletId;
    _partition++;
    _utxos.clear();
    _reserved.clear();
    _pendingBroadcast = null;
    await load();
    debugPrint('UtxoService: Opened wallet $walletId '
        '(${_utxos.length} UTXOs loaded)');
  }

  /// Point at [walletId] without reloading — use during boot when [load] is
  /// called separately immediately after.
  void setWalletSync(String walletId) {
    if (walletId == _walletId) return;
    _walletId = walletId;
    _partition++;
    _utxos.clear();
    _reserved.clear();
    _pendingBroadcast = null;
  }

  // ── The broadcast whose reply was lost ──
  //
  // ⛔ A send whose broadcast request got no answer may be on the network
  // all the same. Without a record of it, the next send built a NEW
  // transaction from the coins the indexer still listed and paid the
  // recipient a second time. The record is kept per wallet and network,
  // beside the coin set, and the builder settles it before any new send.
  //
  // ⛔ The record is read by a send and by the refresh, which is not
  // serialised with sends or switches and acts on what it read after
  // awaiting the indexer. Every operation on a record therefore runs in one
  // queue, so a read and the write or delete that depends on it are one
  // step; and a caller that acts later names the record (its txid) and the
  // partition it read it from ([pendingScope]), never "whatever is open".
  PendingBroadcast? _pendingBroadcast;

  Future<void> _journalTail = Future.value();

  /// Records (key and txid) the network answered for whose delete and
  /// tombstone both failed: the next read finishes the clear and hands back
  /// nothing, in place of an unanswered broadcast.
  final Set<String> _clearsUnwritten = {};

  Future<T> _journal<T>(Future<T> Function() op) {
    final result = _journalTail.then((_) => op());
    _journalTail = result.then((_) {}, onError: (_) {});
    return result;
  }

  String _pendingKeyFor(String walletId, SoqNetwork network) =>
      WalletRecord.scopeKey(walletId, 'soq_pending_broadcast_${network.name}');

  String _pendingKeyOf(PendingScope scope) =>
      _pendingKeyFor(scope.walletId, scope.network);

  /// The partition open now: what a caller that reads the record and acts
  /// on it after an await passes back to [clearPendingBroadcast].
  PendingScope get pendingScope => (walletId: _walletId, network: _network);

  bool _isOpen(PendingScope scope) =>
      scope.walletId == _walletId && scope.network == _network;

  /// The broadcast of the open wallet on the open network whose reply was
  /// lost, if any. Read from storage once per partition. A record that
  /// cannot be read or decoded throws [SendJournalException]: "no record"
  /// is not an answer the wallet may assume.
  Future<PendingBroadcast?> pendingBroadcast() => _journal(() async {
        if (_pendingBroadcast != null) return _pendingBroadcast;
        final scope = pendingScope;
        final partition = _partition;
        final String? raw;
        try {
          raw = await _storage.read(key: _pendingKeyOf(scope));
        } catch (e) {
          throw SendJournalException('the record of the last send could not '
              'be read: $e');
        }
        if (partition != _partition) return null;
        if (raw == null || raw.isEmpty) return null;
        final PendingBroadcast stored;
        try {
          stored = PendingBroadcast.fromJson(
              json.decode(raw) as Map<String, dynamic>);
        } catch (e) {
          throw SendJournalException('the record of the last send could not '
              'be decoded: $e');
        }
        if (stored.settled ||
            _clearsUnwritten.contains('${_pendingKeyOf(scope)} ${stored.txid}')) {
          // A tombstone, or a clear that could not be written: the network
          // answered for it. Try the delete again, and hand back nothing.
          await _clearLocked(stored.txid, scope);
          return null;
        }
        return _pendingBroadcast = stored;
      });

  /// Record [pending] before its request goes out, so a reply that never
  /// arrives leaves it for the next send to settle. The write comes first
  /// and must land: a record held in memory alone is lost with the process,
  /// and the send is refused rather than made without it.
  Future<void> setPendingBroadcast(PendingBroadcast pending) =>
      _journal(() async {
        final scope = pendingScope;
        try {
          await _storage.write(
              key: _pendingKeyOf(scope), value: json.encode(pending.toJson()));
        } catch (e) {
          throw SendJournalException('the record of this send could not be '
              'written: $e');
        }
        _clearsUnwritten.remove('${_pendingKeyOf(scope)} ${pending.txid}');
        if (_isOpen(scope)) _pendingBroadcast = pending;
      });

  /// Drop the record of [txid] kept under [scope]: the network answered for
  /// it, one way or the other. A record of another transaction, written
  /// since the caller read this one, is left alone. When the delete fails,
  /// the record is marked settled in place, so a later read does not take
  /// it for a broadcast still unanswered.
  Future<void> clearPendingBroadcast(String txid, PendingScope scope) =>
      _journal(() => _clearLocked(txid, scope));

  Future<void> _clearLocked(String txid, PendingScope scope) async {
    final key = _pendingKeyOf(scope);
    final held = _isOpen(scope) && _pendingBroadcast?.txid == txid;
    if (held) _pendingBroadcast = null;
    PendingBroadcast? stored;
    try {
      stored = await _readStoredPending(key);
    } catch (e) {
      // Unreadable: only the copy in memory, which every write of this
      // partition updates, can say the stored record is this one.
      debugPrint('UtxoService: pending broadcast not read before its clear: $e');
      if (!held) return;
    }
    if (stored != null && stored.txid != txid) return;
    final unwritten = '$key $txid';
    try {
      await _storage.delete(key: key);
      _clearsUnwritten.remove(unwritten);
      return;
    } catch (e) {
      debugPrint('UtxoService: pending broadcast not deleted: $e');
    }
    if (stored == null) {
      _clearsUnwritten.add(unwritten);
      return;
    }
    try {
      await _storage.write(
          key: key, value: json.encode(stored.asSettled().toJson()));
      _clearsUnwritten.remove(unwritten);
    } catch (e) {
      _clearsUnwritten.add(unwritten);
      debugPrint('UtxoService: pending broadcast not marked settled: $e');
    }
  }

  /// Mark the record of [txid] kept under [scope] found: the indexer has
  /// listed its transaction. Nothing is written when the stored record is
  /// another one, a tombstone, or already found. A failed write leaves the
  /// record unfound, which the next send settles by sending its bytes again.
  Future<void> markPendingFound(String txid, PendingScope scope) =>
      _journal(() async {
        final key = _pendingKeyOf(scope);
        try {
          final stored = await _readStoredPending(key);
          if (stored == null ||
              stored.txid != txid ||
              stored.settled ||
              stored.found) {
            return;
          }
          final found = stored.asFound();
          await _storage.write(key: key, value: json.encode(found.toJson()));
          if (_isOpen(scope)) _pendingBroadcast = found;
        } catch (e) {
          debugPrint('UtxoService: pending broadcast not marked found: $e');
        }
      });

  Future<PendingBroadcast?> _readStoredPending(String key) async {
    final raw = await _storage.read(key: key);
    if (raw == null || raw.isEmpty) return null;
    return PendingBroadcast.fromJson(json.decode(raw) as Map<String, dynamic>);
  }

  /// Whether the tracker holds an output of [txid]: a change coin synced
  /// from the indexer, which means the network has that transaction.
  bool holdsOutputOf(String txid) => _utxos.any((u) => u.txid == txid);

  /// All tracked UTXOs for the current wallet.
  List<Utxo> get utxos => List.unmodifiable(_utxos);

  /// Spendable UTXOs (unlocked + confirmed + not reserved for an in-flight send).
  List<Utxo> get spendable =>
      _utxos.where((u) =>
          !u.locked &&
          u.confirmations >= 1 &&
          !_reserved.contains('${u.txid}:${u.vout}')).toList();

  /// SB-8: reserve UTXOs (by outpoint) so a concurrent selection skips them.
  void reserveUtxos(Iterable<Utxo> utxos) {
    for (final u in utxos) {
      _reserved.add('${u.txid}:${u.vout}');
    }
  }

  /// SB-8: release a prior reservation — call on send completion OR failure.
  void releaseUtxos(Iterable<Utxo> utxos) {
    for (final u in utxos) {
      _reserved.remove('${u.txid}:${u.vout}');
    }
  }

  /// Spendable SOQ-only UTXOs.
  List<Utxo> get spendableSoq =>
      spendable.where((u) => u.isSoq).toList();

  /// Spendable USDSOQ-only UTXOs.
  List<Utxo> get spendableUsdsoq =>
      spendable.where((u) => u.isUsdsoq).toList();

  /// Total confirmed balance in SOQ (all assets combined).
  double get balance => Utxo.totalValue(spendable);

  /// Total confirmed balance in shors (all assets combined).
  int get balanceSat => Utxo.totalValueSat(spendable);

  /// SOQ-only balance.
  double get soqBalance => Utxo.totalValue(spendableSoq);

  /// SOQ-only balance in shors.
  int get soqBalanceSat => Utxo.totalValueSat(spendableSoq);

  /// USDSOQ balance.
  double get usdsoqBalance => Utxo.totalValue(spendableUsdsoq);

  /// Total unconfirmed balance (0-conf UTXOs).
  double get pendingBalance =>
      Utxo.totalValue(_utxos.where((u) => u.confirmations == 0).toList());

  /// Load UTXO set from secure storage.
  ///
  /// ⛔ A read still pending when the partition moves is dropped on arrival:
  /// publishing it would offer the previous wallet's outputs as this one's,
  /// and the healing save below would write them into this one's partition.
  Future<void> load() async {
    try {
      final partition = _partition;
      final raw = await _storage.read(key: _storageKey);
      if (partition != _partition) return;
      if (raw == null || raw.isEmpty) return;

      final list = json.decode(raw) as List<dynamic>;
      _utxos.clear();
      _utxos.addAll(list.map(
          (j) => Utxo.fromJson(j as Map<String, dynamic>)));
      debugPrint('UtxoService: Loaded ${_utxos.length} UTXOs');
      await _healAssetTags();
    } catch (e) {
      debugPrint('UtxoService: Load error: $e');
    }
  }

  /// Heal asset tags corrupted by the old gettxout field-name mismatch
  /// (bead y60): a definitive witness program in the stored scriptPubKey
  /// (v7 = USDSOQ, v1 = SOQ) overrides a contradicting persisted tag.
  Future<void> _healAssetTags() async {
    var healed = 0;
    for (var i = 0; i < _utxos.length; i++) {
      final u = _utxos[i];
      final definitive = _definitiveAssetFromScript(u.scriptPubKey);
      if (definitive != null && u.assetType != definitive) {
        debugPrint('UtxoService: Healing asset tag for ${u.outpoint}: '
            '${u.assetType.name} → ${definitive.name}');
        _utxos[i] = u.copyWith(assetType: definitive);
        healed++;
      }
    }
    if (healed > 0) {
      await save();
      debugPrint('UtxoService: Healed $healed corrupted asset tags');
    }
  }

  /// Test hook for the heal pass (normally runs inside [load]).
  @visibleForTesting
  Future<void> debugHealAssetTags() => _healAssetTags();

  /// Persist UTXO set to secure storage.
  Future<void> save() async {
    try {
      final raw = json.encode(_utxos.map((u) => u.toJson()).toList());
      await _storage.write(key: _storageKey, value: raw);
    } catch (e) {
      debugPrint('UtxoService: Save error: $e');
    }
  }

  /// Verify all tracked UTXOs against the node.
  /// Removes spent UTXOs and updates confirmations + asset type from chain.
  ///
  /// Q1 COMPLIANCE: assetType is set from the node's `gettxout` response,
  /// not from client-side cache. The blockchain is the source of truth for
  /// asset classification (SOQ vs USDSOQ). This makes the app self-healing —
  /// a fresh install or cache wipe recovers USDSOQ balances automatically.
  ///
  /// [cancelled] is read after every awaited node answer and before the save:
  /// a network switch or a wipe during the verification must leave the set
  /// as it found it. The pass walks a copy of the set, since a switch clears
  /// the live list under it.
  Future<void> refresh({bool Function()? cancelled}) async {
    final toRemove = <Utxo>[];
    var updated = false;
    bool stop() => cancelled?.call() ?? false;

    for (final utxo in List.of(_utxos)) {
      try {
        final result = await _rpc.getTxOut(utxo.txid, utxo.vout);
        if (stop()) return;
        if (result == null) {
          // UTXO no longer exists — it was spent
          toRemove.add(utxo);
        } else {
          // Update confirmations AND asset type from chain (source of truth).
          // gettxout emits all-lowercase `assettype` (unlike camelCase
          // getrawtransaction) — read both, OR'd with script-level v7
          // detection. With no chain evidence at all, PRESERVE the local
          // tag: defaulting to SOQ here re-tagged every USDSOQ UTXO and
          // stuck (bead y60).
          final confs = result['confirmations'] as int? ?? 0;
          final assetRaw =
              (result['assettype'] ?? result['assetType']) as int?;
          final spkHex = ((result['scriptPubKey']
                  as Map<String, dynamic>?)?['hex'] as String?) ??
              utxo.scriptPubKey;
          final chainAssetType = (assetRaw == null && spkHex.isEmpty)
              ? utxo.assetType
              : classifyAsset(assetRaw, spkHex);
          final idx = _utxos.indexOf(utxo);
          if (idx >= 0) {
            final needsUpdate = utxo.confirmations != confs ||
                                utxo.assetType != chainAssetType;
            if (needsUpdate) {
              _utxos[idx] = utxo.copyWith(
                confirmations: confs,
                assetType: chainAssetType,
              );
              updated = true;
              if (utxo.assetType != chainAssetType) {
                debugPrint('UtxoService: Asset type corrected for '
                    '${utxo.outpoint}: ${utxo.assetType.name} → '
                    '${chainAssetType.name}');
              }
            }
          }
        }
      } catch (e) {
        debugPrint('UtxoService: Refresh error for ${utxo.outpoint}: $e');
      }
    }

    if (stop()) return;
    for (final u in toRemove) {
      _utxos.remove(u);
    }

    if (toRemove.isNotEmpty || updated) {
      if (toRemove.isNotEmpty) {
        debugPrint('UtxoService: Pruned ${toRemove.length} spent UTXOs');
      }
      await save();
    }
  }

  /// Add a UTXO to the tracked set (e.g., after receiving a payment).
  Future<void> addUtxo(Utxo utxo) async {
    final idx = _utxos.indexWhere(
        (u) => u.txid == utxo.txid && u.vout == utxo.vout);
    if (idx >= 0) {
      // Already tracked — but update confirmations if newer data is available.
      // This ensures bridge-minted UTXOs (initially 0-conf) get promoted
      // when ElectrumX later returns the same UTXO with a block height.
      if (utxo.confirmations > _utxos[idx].confirmations) {
        _utxos[idx] = _utxos[idx].copyWith(confirmations: utxo.confirmations);
        await save();
      }
      return;
    }
    _utxos.add(utxo);
    await save();
  }

  /// Remove a UTXO from the tracked set (e.g., after spending).
  Future<void> removeUtxo(String txid, int vout) async {
    _utxos.removeWhere((u) => u.txid == txid && u.vout == vout);
    await save();
  }

  /// Record the result of a sent transaction:
  ///   - Remove consumed inputs from UTXO set
  ///   - Add any change outputs to UTXO set
  Future<void> recordSentTransaction(
    SoqTransaction tx,
    String myAddress,
  ) async {
    // Remove spent UTXOs (inputs)
    for (final input in tx.inputs) {
      _utxos.removeWhere(
          (u) => u.txid == input.txid && u.vout == input.vout);
    }

    // Add change outputs (any output back to our address)
    for (final output in tx.outputs) {
      if (output.addresses.contains(myAddress)) {
        final changeUtxo = Utxo(
          txid: tx.txid,
          vout: output.n,
          value: output.value,
          valueSat: output.valueSat,
          scriptPubKey: output.scriptPubKey,
          address: myAddress,
          confirmations: 0, // Just broadcast
          assetType: _assetTypeFromInt(output.assetType),
          visibility: _visibilityFromInt(output.visibility),
        );
        _utxos.add(changeUtxo);
      }
    }

    await save();
    debugPrint('UtxoService: Recorded tx ${tx.txid.substring(0, 12)}...');
  }

  /// Record a received transaction.
  /// Scans outputs for our address and adds matching UTXOs.
  Future<void> recordReceivedTransaction(
    SoqTransaction tx,
    String myAddress,
  ) async {
    for (final output in tx.outputs) {
      if (output.addresses.contains(myAddress)) {
        final utxo = Utxo(
          txid: tx.txid,
          vout: output.n,
          value: output.value,
          valueSat: output.valueSat,
          scriptPubKey: output.scriptPubKey,
          address: myAddress,
          confirmations: tx.confirmations,
          assetType: classifyAsset(output.assetType, output.scriptPubKey),
          visibility: _visibilityFromInt(output.visibility),
        );
        await addUtxo(utxo);
      }
    }
  }

  /// Select UTXOs for spending the given amount (in shors), against a FIXED
  /// fee that does not depend on how many inputs are chosen.
  ///
  /// ⛔ Only correct when the fee really is fixed. An ML-DSA-44 input is
  /// about 976 virtual bytes, about 976,000 shors of fee at the least rate,
  /// so for a real send the fee is a FUNCTION of the input count and this
  /// overload will under-collect. Use [selectUtxosForVariableFee] there.
  ///
  /// Returns null if insufficient funds.
  List<Utxo>? selectUtxos(int targetSat, int feeSat,
      {AssetType assetType = AssetType.soq}) =>
      selectUtxosForVariableFee(targetSat, (_) => feeSat, assetType: assetType);

  /// Select UTXOs for [targetSat] when the fee GROWS with the input count.
  ///
  /// [feeForInputs] is handed the number of inputs selected so far and returns
  /// the fee, in shors, a transaction with that many inputs would pay. The
  /// scan re-tests the target after every coin, so selection stops at the
  /// first input count that genuinely covers amount + its own fee.
  ///
  /// ⛔ WHY THIS EXISTS. The old selection took a fee computed for a GUESSED
  /// two inputs, then the builder re-computed the real fee from the real input
  /// count and never re-selected. Each extra ML-DSA-44 input adds fee (about
  /// 976,000 shors at the least rate), so any send needing three or more
  /// inputs could come up short against its own fee and throw
  /// InsufficientFunds — while the wallet plainly held the money. A wallet funded by many small payouts could not
  /// spend at all: 1.0 SOQ across 100 coins of 0.01 refused a 0.2 SOQ send.
  /// The fee has to be inside the selection loop, not applied after it.
  ///
  /// Returns null if the spendable set cannot cover amount + fee at any size.
  List<Utxo>? selectUtxosForVariableFee(
    int targetSat,
    int Function(int inputCount) feeForInputs, {
    AssetType assetType = AssetType.soq,
  }) {
    final available = List<Utxo>.from(
      spendable.where((u) => u.assetType == assetType),
    )..sort((a, b) => b.valueSat.compareTo(a.valueSat)); // largest first

    final selected = <Utxo>[];
    var accumulated = 0;

    for (final utxo in available) {
      selected.add(utxo);
      accumulated += utxo.valueSat;
      // The fee this selection would actually pay, at this input count.
      if (accumulated >= targetSat + feeForInputs(selected.length)) {
        return selected;
      }
    }

    // Every spendable coin taken and still short of amount + fee. A coin worth
    // less than the fee its own input adds makes the gap WIDEN as coins are
    // added, so there is no larger selection that would have worked.
    return null;
  }

  /// Merge remote UTXOs with local state.
  ///
  /// ── Asset tags come from the remote source, which is authoritative ──
  /// The v2 REST bridge (`/api/v2/utxos`) classifies each UTXO by the
  /// scripthash it lives at — v1 = SOQ, v7-rekeyed = USDSOQ — which is the
  /// definition of the asset model, so [getUtxos]'s assetType is ground truth.
  ///
  /// This supersedes the old "F1 FIX: preserve local assetType" behaviour.
  /// Preserving the local tag turned a transient mislabel into a permanent one:
  /// if a freshly-minted USDSOQ (v7) UTXO was ever synced while it was tagged
  /// SOQ (the bridge's now-fixed n_asset_type lag), the preserve branch kept it
  /// SOQ forever, so coin selection found no USDSOQ inputs and every post-swap
  /// USDSOQ send failed with "insufficient funds" while the balance displayed
  /// correctly (bead usdsoq-send-post-swap-assettag). Reconciling toward remote
  /// self-heals any wallet already stuck in that state on its next sync.
  Future<void> syncFromRemote(List<Utxo> remoteUtxos) async {
    // Build a set of remote outpoints for fast lookup
    final remoteSet = <String>{};
    for (final u in remoteUtxos) {
      remoteSet.add('${u.txid}:${u.vout}');
    }

    // Remove local UTXOs that are no longer in the remote set (spent)
    _utxos.removeWhere((local) {
      final key = '${local.txid}:${local.vout}';
      if (!remoteSet.contains(key)) {
        debugPrint('UtxoService: Pruning spent UTXO ${local.outpoint} '
            '(${local.assetType.name})');
        return true;
      }
      return false;
    });

    // Add/update from remote
    for (final remote in remoteUtxos) {
      final idx = _utxos.indexWhere(
          (u) => u.txid == remote.txid && u.vout == remote.vout);
      if (idx >= 0) {
        // Already tracked — update confirmations, and reconcile the asset tag
        // (+ its matching scriptPubKey) toward the authoritative remote value.
        final local = _utxos[idx];
        if (local.assetType != remote.assetType) {
          debugPrint('UtxoService: Correcting asset tag for ${local.outpoint}: '
              '${local.assetType.name} → ${remote.assetType.name}');
        }
        _utxos[idx] = local.copyWith(
          confirmations: remote.confirmations,
          assetType: remote.assetType,
          scriptPubKey: remote.scriptPubKey,
        );
      } else {
        // New UTXO — add with remote's (authoritative) asset type.
        _utxos.add(remote);
      }
    }

    await save();
    debugPrint('UtxoService: Synced from ElectrumX — ${_utxos.length} UTXOs '
        '(${spendableUsdsoq.length} USDSOQ, ${spendableSoq.length} SOQ)');
  }

  /// Wipe all tracked UTXOs.
  Future<void> clear() async {
    _utxos.clear();
    final scope = pendingScope;
    await _storage.delete(key: _storageKey);
    await _journal(() async {
      if (_isOpen(scope)) _pendingBroadcast = null;
      await _storage.delete(key: _pendingKeyOf(scope));
    });
  }

  /// Wipe every network's partition FOR THE OPEN WALLET through this
  /// instance. Its items were written with this instance's options, so a
  /// delete from here matches them on every platform; a `deleteAll` from
  /// another instance may not.
  ///
  /// Scoped to the open wallet on purpose: this runs when a restore replaces
  /// the wallet whose coins these are, and the other wallets on the device
  /// are not being replaced.
  Future<void> clearAll() async {
    _utxos.clear();
    final walletId = _walletId;
    for (final n in SoqNetwork.values) {
      await _storage.delete(
        key: WalletRecord.scopeKey(walletId, 'soq_utxo_set_${n.name}'),
      );
    }
    await _journal(() async {
      _pendingBroadcast = null;
      for (final n in SoqNetwork.values) {
        await _storage.delete(key: _pendingKeyFor(walletId, n));
      }
    });
  }

  /// Wipe every network's partition for each of [walletIds], through this
  /// instance for the same reason as [clearAll].
  ///
  /// For the device-wide wipe, which removes every wallet: the caller reads
  /// the ids from the registry BEFORE the registry is deleted, because a
  /// partition no id points at can no longer be found by name.
  Future<void> clearWallets(Iterable<String> walletIds) async {
    _utxos.clear();
    _reserved.clear();
    final ids = walletIds.toList();
    for (final id in ids) {
      for (final n in SoqNetwork.values) {
        await _storage.delete(
          key: WalletRecord.scopeKey(id, 'soq_utxo_set_${n.name}'),
        );
      }
    }
    await _journal(() async {
      _pendingBroadcast = null;
      for (final id in ids) {
        for (final n in SoqNetwork.values) {
          await _storage.delete(key: _pendingKeyFor(id, n));
        }
      }
    });
  }
}

// ── Helpers ──

AssetType _assetTypeFromInt(int raw) => raw == 1 ? AssetType.usdsoq : AssetType.soq;
UtxoVisibility _visibilityFromInt(int raw) => raw == 1 ? UtxoVisibility.confidential : UtxoVisibility.transparent;

/// A 34-byte witness program pins the asset: OP_7 = USDSOQ, OP_1 = SOQ.
/// Anything else (empty/unknown script) is not definitive evidence.
AssetType? _definitiveAssetFromScript(String hex) {
  if (hex.length != 68) return null;
  if (hex.startsWith('5720')) return AssetType.usdsoq;
  if (hex.startsWith('5120')) return AssetType.soq;
  return null;
}
