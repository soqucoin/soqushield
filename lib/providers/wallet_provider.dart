import 'package:convert/convert.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/pending_broadcast.dart';
import '../models/wallet_keys.dart';
import '../models/utxo.dart';
import '../models/wallet_record.dart';
import '../services/balance_service.dart';
import '../services/key_service.dart';
import '../services/rpc_service.dart';
import '../services/secure_storage_service.dart';
import '../services/utxo_service.dart';
import '../services/tx_builder.dart';
import '../services/tx_parser.dart';
import '../services/tx_history_service.dart';
import '../services/wallet_presence.dart';
import 'auth_provider.dart';
import 'session_provider.dart';

// ═══════════════════════════════════════════
//  Wallet Transaction Model (for Activity UI)
// ═══════════════════════════════════════════

/// `faucet` stays at index 2: stored history rows carry the enum index
/// (TxHistoryService), and stagenet installs upgrading from the full app
/// still hold faucet rows.
enum TxType { sent, received, faucet }

/// Lightweight transaction record for display in the Activity feed.
class WalletTransaction {
  final String txid;
  final TxType type;
  final double amount;
  final DateTime timestamp;
  final int confirmations;

  const WalletTransaction({
    required this.txid,
    required this.type,
    required this.amount,
    required this.timestamp,
    this.confirmations = 0,
  });
}

/// What the hold shows, and what [WalletState.error] carries, when the
/// launch could not open a wallet this device may hold
/// ([WalletState.storeHeld]). A later launch may open the store; a store
/// that never opens again ends only with a wipe, and a wipe keeps the
/// wallet only for a user who has its recovery phrase.
const String kWalletStoreUnreadable =
    'The wallet on this device could not be opened. Close the app and open '
    'it again. If it still does not open, use Settings > Wipe wallet. Then '
    'restore the wallet from its recovery phrase. Without the recovery '
    'phrase, a wipe loses the wallet.';

/// What the hold shows, and what a refused create, restore or import
/// carries, when the preferences that hold the mark cannot be read and the
/// store reads no wallet: the device may never have held one, and the app
/// cannot tell.
const String kWalletSettingsUnreadable =
    "This app's settings on this device could not be read. Close the app "
    'and open it again. If that does not help, clear the app\'s storage in '
    'the system settings. Without the recovery phrase, that loses any '
    'wallet on this device.';

/// What [WalletState.error] carries when the mark that a wallet is on this
/// device could not be written: no phrase is stored behind a missing mark.
const String kWalletNotMarked =
    'This device could not record the wallet. Restart the app and try again.';

/// What [WalletNotifier.createWallet] and [WalletNotifier.restoreFromMnemonic]
/// report in [WalletState.error] on a device that already holds a wallet:
/// nothing may store a phrase over the one the device has.
const String kWalletAlreadyOnDevice =
    'This device already holds a wallet. Unlock it, or wipe it from '
    'Settings before you create or restore another.';

/// Full wallet state — real keys, real balance, real address.
class WalletState {
  /// SOQ confirmed balance from UTXO set
  final double balance;

  /// Unconfirmed balance delta (negative = outgoing pending, positive = incoming)
  final double pendingBalance;

  /// Active wallet keys (address, public key, etc.)
  final WalletKeys? keys;

  /// Seed phrase (only present immediately after creation, before backup)
  final SeedPhrase? seedPhrase;

  /// Current network. Mainnet for a new install; an existing install keeps
  /// the network it stored (SecureStorageService.readNetwork), except once:
  /// the first boot after the update that followed block 1 moves an install
  /// that stored Stagenet to Mainnet and remembers that it did.
  final SoqNetwork network;

  /// True while the notice about that one-time move is due: the install was
  /// moved to Mainnet at boot and the member has not dismissed the notice.
  final bool mainnetSwitchNotice;

  /// Whether seed phrase backup has been confirmed
  final bool backupConfirmed;

  /// Whether wallet is initialized (has keys)
  final bool isInitialized;

  /// Loading state
  final bool isLoading;

  /// Error message
  final String? error;

  /// True when the launch found no wallet it could open on a device that
  /// may hold one: the mark says a wallet is here (or cannot be read) and
  /// the store reads none, or the store read failed. Set only by the load.
  /// Cleared by a load that opens a wallet, an open that succeeds, a create
  /// or restore that succeeds, or a wipe; a failed open keeps it. While it
  /// is true nothing creates, restores or imports a wallet.
  final bool storeHeld;

  /// Block height from node
  final int blockHeight;

  /// Transaction history for Activity feed
  final List<WalletTransaction> recentTransactions;

  const WalletState({
    this.balance = 0,
    this.pendingBalance = 0,
    this.keys,
    this.seedPhrase,
    this.network = SoqNetwork.mainnet,
    this.mainnetSwitchNotice = false,
    this.backupConfirmed = false,
    this.isInitialized = false,
    this.isLoading = false,
    this.error,
    this.storeHeld = false,
    this.blockHeight = 0,
    this.recentTransactions = const [],
  });

  /// Optimistic balance: confirmed + pending (what the user "really" has).
  /// Use this for display; use [balance] for transaction validation.
  double get displayBalance => balance + pendingBalance;

  /// Whether there is a pending (unconfirmed) transaction.
  bool get hasPendingTx => pendingBalance.abs() > 0.001;

  WalletState copyWith({
    double? balance,
    double? pendingBalance,
    WalletKeys? keys,
    SeedPhrase? seedPhrase,
    SoqNetwork? network,
    bool? mainnetSwitchNotice,
    bool? backupConfirmed,
    bool? isInitialized,
    bool? isLoading,
    String? error,
    bool? storeHeld,
    int? blockHeight,
    bool clearSeedPhrase = false,
    bool clearError = false,
    List<WalletTransaction>? recentTransactions,
  }) {
    return WalletState(
      balance: balance ?? this.balance,
      pendingBalance: pendingBalance ?? this.pendingBalance,
      keys: keys ?? this.keys,
      seedPhrase: clearSeedPhrase ? null : (seedPhrase ?? this.seedPhrase),
      network: network ?? this.network,
      mainnetSwitchNotice: mainnetSwitchNotice ?? this.mainnetSwitchNotice,
      backupConfirmed: backupConfirmed ?? this.backupConfirmed,
      isInitialized: isInitialized ?? this.isInitialized,
      isLoading: isLoading ?? this.isLoading,
      error: clearError ? null : (error ?? this.error),
      storeHeld: storeHeld ?? this.storeHeld,
      blockHeight: blockHeight ?? this.blockHeight,
      recentTransactions: recentTransactions ?? this.recentTransactions,
    );
  }

  /// Convenience: wallet address for display
  String get address => keys?.address ?? '';

  /// Convenience: has a wallet been created
  bool get hasWallet => keys != null;
}

/// Wallet state notifier — manages the full wallet lifecycle.
class WalletNotifier extends Notifier<WalletState> {
  late final KeyService _keyService;
  late final SecureStorageService _storageService;
  late final RpcService _rpcService;
  late final BalanceService _balanceService;

  /// Parsed-raw-tx cache for history reconstruction — public chain data,
  /// bounded by the 100-entry history cap.
  final Map<String, ParsedTx> _parsedTxCache = {};
  late final UtxoService _utxoService;
  late final TxBuilder _txBuilder;

  // Auto-refresh timer — polls balance every 30s like a real wallet
  Timer? _refreshTimer;
  static const _refreshInterval = Duration(seconds: 30);

  /// Bumped by a network switch. A refresh captures it when it starts and
  /// writes nothing once it has moved on, so a reply from the old network
  /// never lands in the new network's state.
  int _refreshGeneration = 0;

  /// True while the open wallet or its network is being replaced. The
  /// services already point at the target while [state] still names the
  /// previous wallet's address, so a refresh that began now would fetch for
  /// one wallet and write into the other's partition: it does not begin.
  bool _walletMoving = false;

  /// True while a send is under way: from before its coins are fetched to
  /// after its own write of the pending figure. [_sendEpoch] moves when a
  /// send begins and when it ends.
  ///
  /// ⛔ A SEND THAT TAKES ITSELF OFF THE HOME FIGURE DOES SO ONCE, FROM A
  /// PAIR ASKED FOR BEFORE IT BEGAN. A refresh runs beside a send, not under
  /// [_walletOp]. A balance asked for before a send ended may count the send
  /// already (its transaction is on the network before the builder returns)
  /// or not yet, and nothing in the answer says which. Written under the
  /// send's own write, it has the send taken off twice; written over it, it
  /// may put the send back. So:
  ///
  /// - While a send is under way, a refresh writes no balance pair. The
  ///   indexer's is held ([_heldPair]), and the tracker's is not computed.
  /// - A send that takes itself off ([_selfOffEpoch]) retires every pair
  ///   asked for before it ended, the held one among them. The refresh after
  ///   it writes the chain's.
  /// - A send that takes nothing off, because it failed or because the
  ///   indexer already holds its transaction, leaves the figures to the
  ///   refresh: the held pair is written as the send ends.
  bool _sendUnderWay = false;
  int _sendEpoch = 0;

  /// [_sendEpoch] as the last send that took itself off the pair in [state]
  /// ended. A pair asked for at an earlier epoch is never written.
  int _selfOffEpoch = 0;

  /// The indexer's pair a refresh was answered while a send was under way,
  /// with the epoch it was asked at and the generation of its refresh.
  ({int askedEpoch, int generation, double balance, double pending})?
      _heldPair;

  /// True once a node fallback left the tracker's pair unwritten for the
  /// send under way.
  bool _trackerPairSkipped = false;

  /// The tail of the queue that opening a wallet, switching the network
  /// and sending all run through, one at a time.
  ///
  /// ⛔ Each of these reads the open wallet's seed and writes under the open
  /// wallet's scope. Interleaved, a network switch that read wallet A's seed
  /// can store it over wallet B's once B is open, two opens can publish one
  /// wallet's keys over the other's partitions, and a send that is still
  /// deriving can put the closed wallet's signing key back in the cache
  /// after the open cleared it.
  Future<void> _walletOpTail = Future.value();

  Future<T> _walletOp<T>(Future<T> Function() body) {
    final previous = _walletOpTail;
    final done = Completer<void>();
    _walletOpTail = done.future;
    return previous.then((_) => body()).whenComplete(done.complete);
  }

  // SECURITY: Session-scoped keypair cache. Derived once from mnemonic on
  // first sign operation, then reused for the session. This avoids reading
  // the mnemonic from SecureStorage into a new immutable Dart String on
  // every transaction. The secretKey is zeroed on wipe/lock.
  Uint8List? _cachedPk;
  Uint8List? _cachedSk;

  /// The phrase [createWallet] holds for the display that follows it, until
  /// the phrase screen takes it ([takeCreatedPhrase]) or the app locks.
  SeedPhrase? _createdDisplay;

  @override
  WalletState build() {
    _keyService = KeyService();
    _storageService = SecureStorageService();
    _rpcService = RpcService();
    _balanceService = BalanceService();
    _utxoService = UtxoService(_rpcService);
    _txBuilder = TxBuilder(_rpcService, _utxoService);

    // A disposed notifier must not keep polling: the next tick would read
    // `state` on it and throw. Retire the refresh in flight too, as a wipe
    // does, so a late reply writes nothing.
    ref.onDispose(() {
      _stopAutoRefresh();
      _refreshGeneration++;
    });

    // A lock ends the display that follows creation: the phrase screen
    // opened after it reads the stored phrase behind the credential. It ends
    // a switch still waiting on its credential too.
    ref.listen(authProvider, (_, next) {
      if (next.value == AuthStatus.locked) {
        _createdDisplay = null;
        _endPendingSwitches();
      }
    });

    // Check for existing wallet on startup
    Future.microtask(() => _loadExistingWallet());

    return const WalletState(isLoading: true);
  }

  /// Point the RPC client, the ElectrumX client and the history partition at
  /// [network], and drop the per-chain parse cache. Called at boot, on create,
  /// on restore and on a switch, so no service runs on its constructor default
  /// while the wallet is on another network. The UTXO partition is handled at
  /// each call site (synchronous at boot/create/restore, reloaded on a switch).
  void _applyNetwork(SoqNetwork network) {
    _parsedTxCache.clear(); // txids are per-chain
    _rpcService.setNetwork(network);
    _balanceService.setNetwork(network);
    TxHistoryService.setNetwork(network);
  }

  /// The one-time move to Mainnet, decided once per install and remembered:
  /// an install that stored Stagenet (or nothing, which reads as Stagenet)
  /// moves to Mainnet on its first boot after the update that followed
  /// block 1 and the stored network is rewritten; an install already on
  /// Mainnet is marked 'kept'. Once marked, the stored network is honoured
  /// as it is, so a member who switches back to Stagenet stays there.
  ///
  /// The move is three writes: the 'moving' marker, the network, then
  /// 'moved'. A failed write fails this boot, and the next boot recovers:
  /// with no marker nothing was changed and the move starts again; with
  /// 'moving' the move is completed (the network write is repeated, which
  /// is harmless) and the notice still shows.
  Future<SoqNetwork> _launchDefault(SoqNetwork stored) async {
    final decided = await _storageService.readMainnetSwitch();
    if (decided != null && decided != 'moving') return stored;
    if (decided == null && stored == SoqNetwork.mainnet) {
      await _storageService.markMainnetSwitch(moved: false);
      return stored;
    }
    if (decided == null) await _storageService.markMainnetSwitchMoving();
    await _storageService.writeNetwork(SoqNetwork.mainnet);
    await _storageService.markMainnetSwitch(moved: true);
    debugPrint('BOOT[2/5] Stored network ${stored.name} moved to mainnet once');
    return SoqNetwork.mainnet;
  }

  /// The member dismissed the notice about the one-time move; it stays
  /// dismissed across restarts.
  Future<void> dismissMainnetSwitchNotice() async {
    await _storageService.dismissMainnetSwitchNotice();
    state = state.copyWith(mainnetSwitchNotice: false);
  }

  /// Point the cached coin set and the history at [walletId]'s partition.
  ///
  /// ⛔ Call this BEFORE anything is read. The secrets, the coin set and the
  /// history all follow it. The coin set feeds input selection, so reading
  /// it under the wrong wallet offers outputs this wallet holds no key for;
  /// the history under the wrong wallet is another wallet's payment record;
  /// and the seed under the wrong wallet is another wallet entirely.
  ///
  /// Synchronous on both: the caller loads immediately afterwards.
  void _applyWallet(String walletId) {
    _storageService.setWallet(walletId);
    _utxoService.setWalletSync(walletId);
    TxHistoryService.setWallet(walletId);
  }

  /// Which wallet's partitions the services are pointed at. Resolves the
  /// pre-registry wallet to [WalletRecord.primaryId], whose partitions are
  /// the un-prefixed keys this app has always written.
  Future<String> _resolveActiveWallet() async {
    try {
      await _storageService.adoptExistingWallet();
      return await _storageService.activeWalletId() ?? WalletRecord.primaryId;
    } catch (e) {
      // A registry that cannot be read must not keep the wallet shut. The
      // pre-registry partitions are the ones a single-wallet device has.
      debugPrint('BOOT: registry unreadable, opening the primary wallet: $e');
      return WalletRecord.primaryId;
    }
  }

  /// Load existing wallet from secure storage.
  Future<void> _loadExistingWallet() async {
    try {
      debugPrint('BOOT[1/5] Checking secure storage for existing wallet...');

      // ⛔ THE OPEN WALLET IS RESOLVED FIRST, before a single secret is read.
      // Every accessor below — the mnemonic, the network, the account index,
      // the backup flag — reads whichever wallet the services are pointed
      // at. Reading them first and pointing afterwards would re-derive one
      // wallet's keys from another wallet's seed.
      _applyWallet(await _resolveActiveWallet());

      final hasWallet = await _storageService.hasWallet();
      if (!hasWallet) {
        // ⛔ "No wallet" from the store is not the last word: when the
        // encrypted store does not open, the Android plugin answers from an
        // empty plain file and throws nothing. The preferences outside the
        // store say whether a wallet is here (WalletPresence.indicated); if
        // so this launch holds, with no onboarding. A later launch may open
        // the store again.
        final marked = await WalletPresence.indicated();
        if (marked != false) {
          debugPrint('BOOT[1/5] A wallet is on this device (or the mark '
              'cannot be read) and the store did not open');
          state = WalletState(
            isLoading: false,
            storeHeld: true,
            error: marked == null
                ? kWalletSettingsUnreadable
                : kWalletStoreUnreadable,
          );
          return;
        }
        debugPrint('BOOT[1/5] No wallet found — showing onboarding');
        state = const WalletState(isLoading: false);
        return;
      }
      // A wallet found in the store carries the mark from here on. Before
      // this launch, a wallet stored by a build without the mark was held
      // by its history alone (WalletPresence.indicated), and one that had
      // no history was not held.
      await WalletPresence.mark();

      // Read stored mnemonic and re-derive keys
      final mnemonic = await _storageService.readMnemonic();
      if (mnemonic == null) {
        // The store showed a wallet a moment ago: hold, as above.
        state = const WalletState(
          isLoading: false,
          storeHeld: true,
          error: kWalletStoreUnreadable,
        );
        return;
      }

      // The stored network, after the one-time move to Mainnet that the
      // first boot after block 1 (13 October 2026) applies to an install
      // that stored Stagenet or nothing; a member's later switch back is kept.
      final network = await _launchDefault(await _storageService.readNetwork());
      final mainnetSwitchNotice =
          await _storageService.readMainnetSwitch() == 'moved' &&
              !await _storageService.isMainnetSwitchNoticeDismissed();
      final accountIndex = await _storageService.readAccountIndex();
      final backupConfirmed = await _storageService.isBackupConfirmed();

      final seed = SeedPhrase(
        words: mnemonic.split(' '),
        backupConfirmed: backupConfirmed,
      );

      final keys = await _keyService.deriveFromMnemonic(
        seed,
        network: network,
        accountIndex: accountIndex,
      );

      // ── Stored address differs from the derived one ──
      // Either the key derivation algorithm changed (Round 3 → FIPS 204) or
      // the network moved (the one-time move to Mainnet derives the sq1
      // address of the same seed). The stored network's UTXO partition may
      // hold outputs of the old address, unspendable by the new one: clear
      // that partition and store the new address. The other network's
      // partition is untouched; it is the right cache for a switch back.
      // Every service follows the STORED network before anything is loaded,
      // cleared or fetched, so a mainnet wallet never reads or clears the
      // stagenet partition or queries the stagenet indexer at boot.
      _applyNetwork(network);
      _utxoService.setNetworkSync(network);

      final storedAddress = await _storageService.readAddress();
      if (storedAddress != null && storedAddress != keys.address) {
        debugPrint('MIGRATION: Stored address differs (key algorithm or network change)');
        debugPrint('  Old address: $storedAddress');
        debugPrint('  New address: ${keys.address}');
        await _utxoService.clear();
        // Update stored address to new FIPS 204 address
        await _storageService.storeWallet(
          mnemonic: mnemonic,
          keys: keys,
          network: network,
        );
        debugPrint('MIGRATION: Stale UTXO cache cleared, address updated');
      }

      // The registry row follows the derived address and the network, so
      // the wallet list and the duplicate check read what is open now.
      try {
        await _storageService.recordOpenWallet(
            address: keys.address, network: network);
      } catch (e) {
        debugPrint('BOOT: registry row not updated: $e');
      }

      // Load UTXO set (empty after migration, populated on first refresh)
      await _utxoService.load();

      debugPrint('BOOT[3/5] Wallet loaded — address: ${keys.address}');
      debugPrint('BOOT[3/5] Cached UTXO balance: ${_utxoService.soqBalance} SOQ');

      // SOQ only: a set cached by the 2.1 build can still hold USDSOQ
      // outputs, and this wallet's balance is SOQ.
      state = WalletState(
        keys: keys,
        network: network,
        mainnetSwitchNotice: mainnetSwitchNotice,
        backupConfirmed: backupConfirmed,
        isInitialized: true,
        isLoading: false,
        balance: _utxoService.soqBalance,
        recentTransactions: await TxHistoryService.load(), // F14
      );

      // Verify UTXOs and refresh the balance in background
      debugPrint('BOOT[4/5] Starting ElectrumX balance refresh...');
      _refreshBalance();

      // Start auto-refresh polling — catches pool payouts, external deposits
      _startAutoRefresh();
    } catch (e) {
      debugPrint('Load wallet error: $e');
      // A load that fails is not "no wallet" either: the device holds,
      // as it does when the store reads none behind the mark.
      state = WalletState(
        isLoading: false,
        storeHeld: true,
        error: 'Failed to load wallet: $e',
      );
    }
  }

  /// ⛔ Whether this device may hold a wallet its store does not show now:
  /// the launch holds, or the preferences say a wallet is here
  /// ([WalletPresence.indicated], or cannot be read) and the store reads
  /// none or cannot be read. On Android a phrase or a
  /// wallet list written then goes into the plugin's file without the
  /// encryption, and the next launch that opens the encryption copies it
  /// over the wallet the device holds. Create, restore and import write nothing then.
  ///
  /// The refusal's text, or null when nothing may be hidden. A mark that
  /// cannot be read with a store that reads none gets
  /// [kWalletSettingsUnreadable]; every other refusal [kWalletStoreUnreadable].
  Future<String?> _hiddenWalletRefusal() async {
    final marked = await WalletPresence.indicated();
    if (!state.storeHeld && marked == false) return null;
    final bool storeReadsNone;
    try {
      storeReadsNone = !await _storageService.hasWallet();
    } catch (_) {
      return kWalletStoreUnreadable;
    }
    if (marked == null && storeReadsNone) return kWalletSettingsUnreadable;
    if (state.storeHeld || storeReadsNone) return kWalletStoreUnreadable;
    return null;
  }

  /// After a create or restore that failed: a mark written for a phrase
  /// that never landed would hold this device at every launch, so it is
  /// cleared when the store reads no wallet. A store that cannot be read
  /// keeps the mark.
  Future<void> _unmarkIfNoWallet() async {
    try {
      if (!await _storageService.hasWallet()) await WalletPresence.clear();
    } catch (e) {
      debugPrint('WalletPresence: mark kept, store unreadable: $e');
    }
  }

  /// ⛔ The onboarding writes, [createWallet] and [restoreFromMnemonic],
  /// store a phrase in the wallet slot that is open. On a device that holds
  /// a wallet they would store it OVER the phrase of that wallet, the only
  /// copy of its funds the device has. So they write nothing unless the
  /// device holds none, neither in this notifier's state nor in storage,
  /// and report [kWalletAlreadyOnDevice] instead. A second wallet goes
  /// through [createAdditionalWallet] or [importAdditionalWallet], which
  /// take a slot of their own.
  Future<bool> _deviceHoldsWallet() async =>
      state.hasWallet || await _storageService.hasWallet();

  /// Create a new wallet with a fresh mnemonic on the current network.
  ///
  /// For a device with no wallet: on one that may hold a wallet its store
  /// does not show, nothing is written and the state reports the text of
  /// [_hiddenWalletRefusal]; on one that holds a wallet, nothing is
  /// written and the state reports [kWalletAlreadyOnDevice].
  Future<void> createWallet(String accountName) =>
      // One at a time with every other wallet operation, and with a restore:
      // two onboarding writes in flight at once could each find no wallet
      // and then store over each other. The check runs inside the queue.
      _walletOp(() => _createLocked(accountName));

  Future<void> _createLocked(String accountName) async {
    final refusal = await _hiddenWalletRefusal();
    if (refusal != null) {
      state = state.copyWith(isLoading: false, error: refusal);
      return;
    }
    state = state.copyWith(isLoading: true, clearError: true);

    try {
      if (await _deviceHoldsWallet()) {
        state = state.copyWith(isLoading: false, error: kWalletAlreadyOnDevice);
        return;
      }

      // Generate mnemonic
      final seed = _keyService.generateMnemonic();

      // Derive Dilithium keys
      final keys = await _keyService.deriveFromMnemonic(
        seed,
        network: state.network,
      );

      // The mark first: a phrase stored without it is a phrase the next
      // store fallback would offer to replace.
      if (!await WalletPresence.mark()) {
        state = state.copyWith(isLoading: false, error: kWalletNotMarked);
        return;
      }
      // Store securely
      await _storageService.storeWallet(
        mnemonic: seed.mnemonic,
        keys: keys,
        network: state.network,
      );
      // A wallet created on this build is a decided install: the one-time
      // move to Mainnet never applies to it, whatever network it picks later.
      await _storageService.markMainnetSwitch(moved: false);

      _applyNetwork(state.network);
      _applyWallet(WalletRecord.primaryId);
      _utxoService.setNetworkSync(state.network);

      state = WalletState(
        keys: keys,
        seedPhrase: seed, // Keep seed phrase for backup screen
        network: state.network,
        backupConfirmed: false,
        isInitialized: true,
        isLoading: false,
      );
      _createdDisplay = seed;

      // Fetch the balance and start polling, as restore does
      _refreshBalance();
      _startAutoRefresh();

      // F12: Don't log full addresses (visible in debug/profile builds)
      debugPrint('Wallet created successfully');
    } catch (e) {
      debugPrint('Create wallet error: $e');
      await _unmarkIfNoWallet();
      state = state.copyWith(
        isLoading: false,
        error: 'Failed to create wallet: $e',
      );
    }
  }

  // ── More than one wallet ──

  /// Create a wallet ALONGSIDE the open one, with its own seed.
  ///
  /// ⛔ The open wallet is not touched and not closed. Its secrets, its
  /// cached coins and its history stay exactly where they are, and the
  /// active wallet does not move: opening the new one is a separate act,
  /// gated on the device credential.
  ///
  /// Each wallet carries an independent seed. No wallet here is derivable
  /// from another, so losing one set of words loses one wallet and tells an
  /// attacker nothing about the rest.
  Future<WalletRecord?> createAdditionalWallet({required String name}) async {
    final refusal = await _hiddenWalletRefusal();
    if (refusal != null) {
      state = state.copyWith(error: refusal);
      return null;
    }
    try {
      final seed = _keyService.generateMnemonic();
      final keys = await _keyService.deriveFromMnemonic(
        seed,
        network: state.network,
      );
      final record = await _storageService.addWallet(
        name: name,
        mnemonic: seed.mnemonic,
        keys: keys,
        network: state.network,
      );
      debugPrint('WALLETS: added ${record.id} on ${state.network.name}');
      return record;
    } catch (e) {
      debugPrint('WALLETS: create failed: $e');
      state = state.copyWith(error: 'Could not add the wallet: $e');
      return null;
    }
  }

  /// Import a wallet from words it already has, alongside the open one.
  ///
  /// Refuses words that are not a valid phrase, and refuses a phrase whose
  /// address is already on this device: a second entry for one wallet would
  /// show the same coins twice and give the owner two names for one thing.
  Future<WalletRecord?> importAdditionalWallet({
    required String name,
    required String mnemonic,
  }) async {
    final refusal = await _hiddenWalletRefusal();
    if (refusal != null) {
      state = state.copyWith(error: refusal);
      return null;
    }
    try {
      final words = mnemonic.trim().toLowerCase();
      if (!_keyService.validateMnemonic(words)) {
        throw Exception('Those words are not a valid recovery phrase');
      }
      final seed =
          SeedPhrase(words: words.split(RegExp(r'\s+')), backupConfirmed: true);
      final keys =
          await _keyService.deriveFromMnemonic(seed, network: state.network);
      // The phrase's address on EVERY network: a row records the address of
      // the network its wallet was last on, which need not be this one.
      final addressOn = <SoqNetwork, String>{state.network: keys.address};
      for (final n in SoqNetwork.values) {
        addressOn[n] ??=
            (await _keyService.deriveFromMnemonic(seed, network: n)).address;
      }
      // The duplicate check runs inside the registry queue, after the
      // pre-registry wallet is adopted: a wallet created or restored moments
      // ago has no row until then, and a check made before it would pass.
      final record = await _storageService.addWallet(
        name: name,
        mnemonic: words,
        keys: keys,
        network: state.network,
        // The owner typed these words in: they have them.
        backupConfirmed: true,
        isSameWallet: (row) => row.address == addressOn[row.network],
      );
      debugPrint('WALLETS: imported ${record.id} on ${state.network.name}');
      return record;
    } catch (e) {
      debugPrint('WALLETS: import failed: $e');
      state = state.copyWith(error: '$e'.replaceFirst('Exception: ', ''));
      return null;
    }
  }

  /// Every wallet on this device, for a list the owner can read.
  Future<List<WalletRecord>> listWallets() => _storageService.listWallets();

  /// The wallet that is open right now.
  String get openWalletId => _storageService.walletId;

  /// The guards over the credential prompts of switches still waiting on an
  /// answer, and the count of locks so far. This notifier lives for the
  /// whole run, so no screen's dispose lowers the guard of a prompt that
  /// never answers, as the send and settings screens lower theirs: a lock
  /// does.
  final _switchGuards = <SystemUiGuard>{};
  int _locksSeen = 0;

  /// A lock ends every switch not yet granted: the guard over its prompt
  /// comes down, and [openWallet] opens nothing whatever the prompt answers.
  void _endPendingSwitches() {
    _locksSeen++;
    for (final guard in _switchGuards) {
      guard.release();
    }
    _switchGuards.clear();
  }

  /// Open another wallet on this device.
  ///
  /// ⛔ THE DEVICE CREDENTIAL IS REQUIRED, and it is asked for BEFORE
  /// anything moves. Opening a wallet puts another person's balance, their
  /// address and their whole payment history on the screen of an unlocked
  /// phone, and it puts that wallet's coins one tap from being spent. A
  /// credential that is refused leaves every service pointed exactly where
  /// it was.
  ///
  /// The order below is the whole of the safety here:
  ///
  ///  1. the credential, before any state is touched;
  ///  2. the polls stop and the refresh generation advances, so nothing
  ///     fetched for the wallet being closed can write under the one being
  ///     opened;
  ///  3. ⛔ THE CACHED KEYPAIR IS ZEROED. `_cachedSk` is the ML-DSA-44
  ///     SECRET KEY of the wallet being closed. Leaving it in place would
  ///     let the next send sign the newly opened wallet's transaction with
  ///     the previous wallet's key — the one failure here that moves coins;
  ///  4. the pointer is written, then every service follows it;
  ///  5. the new wallet's own network, keys, coins and history are read.
  ///
  /// A lock ends a switch that is still waiting on its credential. The
  /// platform keeps the prompt pending while the app is away and shows it
  /// again on the return, so it can answer yes after the wallet has locked:
  /// that answer opens nothing, under the lock screen or after the unlock
  /// that follows.
  ///
  /// Returns true when the wallet was opened.
  Future<bool> openWallet(String id) async {
    if (id == _storageService.walletId) return true;
    final locksBefore = _locksSeen;

    final wallets = await _storageService.listWallets();
    if (!wallets.any((w) => w.id == id)) {
      state = state.copyWith(error: 'That wallet is not on this device');
      return false;
    }

    // 1. The credential. Nothing has moved yet, so a refusal costs nothing.
    final auth = ref.read(authServiceProvider);
    if (!await auth.isDeviceAuthAvailable()) {
      state = state.copyWith(
          error: 'Set a screen lock on this device to switch wallets');
      return false;
    }
    // A lock that landed during the checks above has ended this switch.
    // It found no guard to lower, so none is raised now and no credential
    // is asked for under the lock screen.
    if (_locksSeen != locksBefore) {
      debugPrint('WALLETS: switch ended by a lock');
      return false;
    }
    // The device-credential screen pauses the activity on Android; that
    // pause is the app's own prompt, not the owner leaving, and must neither
    // lock the app nor clear the key of the wallet still open. The guard is
    // held here rather than by [SessionNotifier.whileSystemUi], because a
    // lock ends this switch and its prompt may then never answer.
    final guard = ref.read(sessionProvider.notifier).raiseSystemUi();
    _switchGuards.add(guard);
    final bool granted;
    try {
      granted = await auth.authenticateWithBiometrics();
    } finally {
      guard.release();
      _switchGuards.remove(guard);
    }
    if (_locksSeen != locksBefore) {
      debugPrint('WALLETS: switch ended by a lock');
      return false;
    }
    if (!granted) {
      debugPrint('WALLETS: switch refused at the credential');
      return false;
    }

    return _walletOp(() => _openWalletLocked(id));
  }

  Future<bool> _openWalletLocked(String id) async {
    // Another open, a network switch or a send may have run while this one
    // waited its turn: decide again against what is open now.
    if (id == _storageService.walletId) return true;

    final previousId = _storageService.walletId;
    final previousNetwork = state.network;
    var moved = false;

    state = state.copyWith(isLoading: true, clearError: true);
    try {
      // 2. Nothing in flight for the old wallet may land under the new one.
      _walletMoving = true;
      _stopAutoRefresh();
      _refreshGeneration++;
      _parsedTxCache.clear();

      // 3. The old wallet's signing key leaves memory.
      clearKeyCache();

      // 4. The pointer, then every service behind it.
      await _storageService.setActiveWallet(id);
      moved = true;
      _applyWallet(id);

      // 5. This wallet's own network before anything is read or fetched.
      final network = await _storageService.readNetwork();
      _applyNetwork(network);
      _utxoService.setNetworkSync(network);

      final mnemonic = await _storageService.readMnemonic();
      if (mnemonic == null) throw Exception('That wallet has no seed stored');
      final accountIndex = await _storageService.readAccountIndex();
      final backupConfirmed = await _storageService.isBackupConfirmed();
      final keys = await _keyService.deriveFromMnemonic(
        SeedPhrase(words: mnemonic.split(' '), backupConfirmed: backupConfirmed),
        network: network,
        accountIndex: accountIndex,
      );

      await _utxoService.load();
      final history = await TxHistoryService.load();

      state = WalletState(
        keys: keys,
        network: network,
        backupConfirmed: backupConfirmed,
        isInitialized: true,
        isLoading: false,
        balance: _utxoService.soqBalance,
        recentTransactions: history,
      );

      _walletMoving = false;
      _refreshBalance();
      _startAutoRefresh();
      debugPrint('WALLETS: opened $id on ${network.name}');
      return true;
    } catch (e) {
      debugPrint('WALLETS: open failed: $e');
      // ⛔ Back to the wallet [state] still shows, all of it: the pointer,
      // the scopes, the network and its coins. Polling on the old keys with
      // the services left on the target would write one wallet's data into
      // the other's partition, and a retry would find the target "open".
      try {
        if (moved) await _storageService.setActiveWallet(previousId);
        _applyWallet(previousId);
        _applyNetwork(previousNetwork);
        _utxoService.setNetworkSync(previousNetwork);
        await _utxoService.load();
      } catch (rollback) {
        // The previous wallet cannot be put back either. Fail closed: no
        // keys, no polling, nothing to sign with; the next boot reads the
        // pointer afresh.
        debugPrint('WALLETS: rollback failed: $rollback');
        _walletMoving = false;
        state = WalletState(
            isLoading: false,
            storeHeld: state.storeHeld,
            error: 'Could not open that wallet. Restart the app.');
        return false;
      }
      _walletMoving = false;
      state = state.copyWith(
          isLoading: false,
          balance: _utxoService.soqBalance,
          error: 'Could not open that wallet: $e');
      _startAutoRefresh();
      return false;
    }
  }

  /// Rename a wallet on this device.
  ///
  /// Names are the only part of a wallet the owner writes, and the only
  /// part they pick a wallet by. Nothing else about the wallet moves: no
  /// key is touched, no partition changes, and the wallet that is open
  /// stays open — a rename is not a switch.
  Future<WalletRecord?> renameWallet(String id, String name) async {
    try {
      final record = await _storageService.renameWallet(id, name);
      debugPrint('WALLETS: renamed ${record.id}');
      return record;
    } catch (e) {
      debugPrint('WALLETS: rename failed: $e');
      state = state.copyWith(
          error: 'Could not rename the wallet: '
              '${'$e'.replaceFirst('Exception: ', '')}');
      return null;
    }
  }

  /// A storage instance on the OPEN wallet's secrets, for a reader outside
  /// this notifier: the recovery phrase screen and the encrypted export.
  ///
  /// ⛔ A plain `SecureStorageService()` is scoped to the primary wallet.
  /// Reading the seed through one while another wallet is open shows, or
  /// exports, a wallet the owner is not looking at, and confirming those
  /// words would mark the open wallet backed up without its own.
  SecureStorageService openWalletStorage() =>
      SecureStorageService()..setWallet(_storageService.walletId);

  /// Restore wallet from existing mnemonic on the current network.
  ///
  /// For a device with no wallet: on one that may hold a wallet its store
  /// does not show, nothing is written and the state reports the text of
  /// [_hiddenWalletRefusal]; on one that holds a wallet, nothing is
  /// written and the state reports [kWalletAlreadyOnDevice].
  Future<void> restoreFromMnemonic(String mnemonic) =>
      // Queued with every other wallet operation, as createWallet is.
      _walletOp(() => _restoreLocked(mnemonic));

  Future<void> _restoreLocked(String mnemonic) async {
    // Before the caches of the wallet being replaced are cleared.
    final refusal = await _hiddenWalletRefusal();
    if (refusal != null) {
      state = state.copyWith(isLoading: false, error: refusal);
      return;
    }
    state = state.copyWith(isLoading: true, clearError: true);

    try {
      if (await _deviceHoldsWallet()) {
        state = state.copyWith(isLoading: false, error: kWalletAlreadyOnDevice);
        return;
      }

      final seed = SeedPhrase(
        words: mnemonic.split(' '),
        backupConfirmed: true, // User already has the phrase
      );

      // Validate
      if (!_keyService.validateMnemonic(mnemonic)) {
        throw Exception('Invalid mnemonic');
      }

      // Derive keys
      final keys = await _keyService.deriveFromMnemonic(
        seed,
        network: state.network,
      );

      // ⛔ Hold both polls and retire every refresh already in flight, BEFORE
      // the clear, as wipeWallet does. Cancelling a timer does not cancel a
      // reply already awaited, and a reply that passes its staleness check
      // writes its coins straight back in after the clear. A restore runs
      // only on a device with no wallet, so none is expected here; this keeps
      // the clear below final whatever ran before it.
      _stopAutoRefresh();
      _refreshGeneration++;

      // ⛔ Any coins, and any history, left in the caches by an earlier
      // wallet on this device. Both caches are keyed by network and not by
      // wallet, so without this the restored wallet could open holding a
      // balance it does not own: the cached set survives into the next boot,
      // and it is what coin selection spends from. wipeWallet clears them
      // too; this does not depend on it.
      //
      // Every network, on both. Rows on the network that is not open would be
      // read into the restored wallet's Activity feed when it switches over.
      await _utxoService.clearAll();
      await TxHistoryService.clearAllNetworks();

      // The mark first, as createWallet does.
      if (!await WalletPresence.mark()) {
        state = state.copyWith(isLoading: false, error: kWalletNotMarked);
        return;
      }
      // Store
      await _storageService.storeWallet(
        mnemonic: mnemonic,
        keys: keys,
        network: state.network,
      );
      await _storageService.confirmBackup();
      // A restored wallet is a decided install too (see createWallet).
      await _storageService.markMainnetSwitch(moved: false);

      _applyNetwork(state.network);
      _applyWallet(WalletRecord.primaryId);
      _utxoService.setNetworkSync(state.network);

      state = WalletState(
        keys: keys,
        network: state.network,
        backupConfirmed: true,
        isInitialized: true,
        isLoading: false,
      );

      // Fetch the balance and start polling
      _refreshBalance();
      _startAutoRefresh();

      debugPrint('Wallet restored successfully');
    } catch (e) {
      debugPrint('Restore error: $e');
      await _unmarkIfNoWallet();
      state = state.copyWith(
        isLoading: false,
        error: 'Restore failed: $e',
      );
      // The polls were stopped before the clear. A restore runs only on a
      // device with no wallet, so the state holds none after a failure, and
      // the timer re-armed here refreshes nothing until one is loaded (a tick
      // runs only with a wallet). A failure after the store leaves the
      // restored phrase stored, and the next launch loads it.
      // _startAutoRefresh cancels first, so a failure that happened before
      // the stop costs nothing here.
      if (state.isInitialized) _startAutoRefresh();
    }
  }

  /// The new wallet's phrase for the display that follows its creation, or
  /// null. It is handed out once: the first call after [createWallet] takes
  /// it, and a lock in between revokes it. Null too once the phrase in
  /// [state] is no longer that wallet's unconfirmed one.
  SeedPhrase? takeCreatedPhrase() {
    final seed = _createdDisplay;
    _createdDisplay = null;
    if (seed == null ||
        !identical(seed, state.seedPhrase) ||
        state.backupConfirmed) {
      return null;
    }
    return seed;
  }

  /// Mark seed phrase backup as confirmed.
  ///
  /// Not while the launch holds: the phrase screen then shows no words, and
  /// on Android the flag would go into the plugin's file without the
  /// encryption, and the next launch that opens it copies the flag over the
  /// held wallet's.
  Future<void> confirmBackup() async {
    if (state.storeHeld) return;
    await _storageService.confirmBackup();
    state = state.copyWith(
      backupConfirmed: true,
      clearSeedPhrase: true, // Clear seed from memory after backup
    );
  }

  /// Refresh balance from node.
  Future<void> refreshBalance() async => _refreshBalance();

  /// FN-18: refresh for the Activity screen that SURFACES failures, unlike the
  /// background [_refreshBalance] which swallows them for silent polling. Probes
  /// the backend first — a connectivity/backend outage (the dominant failure a
  /// store reviewer or offline user hits) throws here — so the UI can render a
  /// distinct error state with retry instead of a misleading empty history. On
  /// success it runs the normal best-effort refresh to repopulate balance +
  /// history.
  Future<void> syncActivity() async {
    if (state.address.isEmpty) return;
    // A wallet opened or a network switched while the probe is awaited has
    // retired this request: the refresh after it would start under the new
    // generation with the old wallet's address still in [state].
    final generation = _refreshGeneration;
    await _balanceService.getChainTip(); // throws on backend/connectivity failure
    if (generation != _refreshGeneration) return;
    await _refreshBalance();
  }

  Future<void> _refreshBalance() async {
    if (_walletMoving) return;
    final generation = _refreshGeneration;
    // True once a network switch has happened since this refresh started.
    bool stale() => generation != _refreshGeneration;
    // True once this refresh has written the indexer's two figures.
    var indexerAnswered = false;
    try {
      debugPrint('REFRESH: address="${state.address.isEmpty ? "(empty)" : state.address.substring(0, 20)}..."');
      // Primary: ElectrumX-backed balance via Cloudflare Worker
      // This is the authoritative source — indexes ALL addresses without
      // importaddress, catches external deposits, pool payouts, faucet sends.
      if (state.address.isNotEmpty) {
        try {
          // Get balance from ElectrumX (via REST bridge)
          debugPrint('REFRESH[1/3] Fetching balance from ElectrumX...');
          final askedEpoch = _sendEpoch;
          final balResult = await _balanceService.getBalance(state.address);
          if (stale()) return;
          debugPrint('REFRESH[1/3] ElectrumX balance: ${balResult.confirmedSoq} SOQ (${balResult.confirmedSat} sat)');
          debugPrint('REFRESH[1/3] Pending: ${balResult.unconfirmedSoq} SOQ');

          // The indexer's pair, which Home adds up. The confirmed figure
          // still counts a coin that a transaction in the mempool spends,
          // and the unconfirmed figure is what the mempool moves: for a
          // send, the change less that coin. A send that lands while the
          // rest of this refresh runs lowers the pending figure, and
          // nothing below puts it back: this answer is from before it.
          //
          // ⛔ Held while a send is under way, and dropped when a send that
          // took itself off ended after this pair was asked for
          // ([_sendUnderWay]): the pair may or may not count that send. The
          // indexer still answered, so the node fallback below does not
          // write the tracker's pair in its place.
          if (_sendUnderWay) {
            _heldPair = (
              askedEpoch: askedEpoch,
              generation: generation,
              balance: balResult.confirmedSoq,
              pending: balResult.unconfirmedSoq,
            );
            debugPrint('REFRESH[1/3] Balance held: a send is under way');
          } else if (askedEpoch >= _selfOffEpoch) {
            state = state.copyWith(
              balance: balResult.confirmedSoq,
              pendingBalance: balResult.unconfirmedSoq,
            );
          } else {
            debugPrint('REFRESH[1/3] Balance not written: a send took '
                'itself off since it was asked for');
          }
          indexerAnswered = true;

          // Get block height from ElectrumX
          final tip = await _balanceService.getChainTip();
          if (stale()) return;
          debugPrint('REFRESH[2/3] Chain tip: $tip');
          state = state.copyWith(blockHeight: tip);

          // Discover UTXOs from ElectrumX and sync to local tracker
          debugPrint('REFRESH[3/3] Fetching UTXOs...');
          final electrumUtxos = await _balanceService.getUtxos(state.address);
          if (stale()) return;
          debugPrint('REFRESH[3/3] Got ${electrumUtxos.length} UTXOs');
          for (final utxo in electrumUtxos) {
            await _utxoService.addUtxo(utxo);
            // Each add awaits secure storage; a switch during one must stop
            // the rest from landing in the new network's partition.
            if (stale()) return;
          }

          // Sync transaction history from ElectrumX → Activity feed
          await _syncTransactionHistory(tip, electrumUtxos, generation);
          if (stale()) return;

          await _settlePendingWithIndexer(generation, tip, electrumUtxos);
          if (stale()) return;

          debugPrint('REFRESH: Complete — balance=${state.balance} SOQ, height=${state.blockHeight}');
          return;
        } catch (e) {
          debugPrint('REFRESH: ElectrumX balance fetch failed, falling back to node: $e');
        }
      } else {
        debugPrint('REFRESH: Skipped — no address set');
      }

      // Fallback: the node itself. The height, then the cached outputs
      // verified against the node; the verification takes the generation
      // check, so its own save is retired by a switch or a wipe as the
      // provider's writes are. (No discovery here: `listunspent` needs a
      // wallet, and the public nodes run with the wallet disabled.)
      try {
        final blockCount = await _rpcService.getBlockCount();
        if (stale()) return;
        state = state.copyWith(blockHeight: blockCount);

        await _utxoService.refresh(cancelled: stale);
        if (stale()) return;
        // When the indexer's balance answered and a later step failed, its
        // pair stays: it counts a payment on its way in, which the tracker
        // learns only from the indexer's coin list.
        // ⛔ Nor while a send is under way ([_sendUnderWay]): between its
        // broadcast and its bookkeeping the check against the node drops
        // the coins it spent and the tracker does not hold its change yet.
        // A send that takes nothing off asks for a refresh as it ends.
        if (!indexerAnswered && _sendUnderWay) {
          _trackerPairSkipped = true;
        } else if (!indexerAnswered) {
          // The tracker's own pair. Its balance has the coins this wallet's
          // sends spent off already and counts no unconfirmed coin, so the
          // figure beside it is the coins not yet confirmed, a send's change
          // among them. The indexer's pending figure left there would take
          // the send off a second time.
          final unconfirmed = _utxoService.utxos
              .where((u) => u.isSoq && !u.locked && u.confirmations < 1)
              .toList();
          state = state.copyWith(
            balance: _utxoService.soqBalance,
            pendingBalance: Utxo.totalValue(unconfirmed),
          );
        }
      } catch (e) {
        debugPrint('Node fallback also failed: $e');
      }
    } catch (e) {
      debugPrint('Balance refresh error: $e');
    }
  }

  /// Start periodic balance polling — every 30s, fetches from server.
  /// This ensures pool payouts and external deposits appear automatically
  /// without user interaction.
  void _startAutoRefresh() {
    _refreshTimer?.cancel();
    // A load that finishes after dispose must not arm a timer onDispose
    // has already run past.
    if (!ref.mounted) return;
    _refreshTimer = Timer.periodic(_refreshInterval, (timer) {
      if (!ref.mounted) {
        timer.cancel();
        return;
      }
      if (state.isInitialized && state.hasWallet) {
        _refreshBalance();
      }
    });
  }

  /// Whether a polling timer is armed. For tests.
  @visibleForTesting
  bool get autoRefreshArmed =>
      (_refreshTimer?.isActive ?? false) ||
      (_fastRefreshTimer?.isActive ?? false);

  /// Stop polling (called on wallet wipe and on dispose).
  void _stopAutoRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _fastRefreshTimer?.cancel();
    _fastRefreshTimer = null;
  }

  // Fast-refresh timer — aggressive polling after a send
  Timer? _fastRefreshTimer;

  /// After sending a TX, poll every 5s for 60s to quickly pick up
  /// on-chain confirmation and clear the "pending" indicator.
  void _startFastRefresh() {
    _fastRefreshTimer?.cancel();
    if (!ref.mounted) return;
    var ticks = 0;
    const maxTicks = 12; // 12 × 5s = 60s
    _fastRefreshTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (!ref.mounted) {
        timer.cancel();
        return;
      }
      ticks++;
      if (!state.hasPendingTx || ticks >= maxTicks) {
        debugPrint('FAST-REFRESH: Stopped (pending=${state.hasPendingTx}, ticks=$ticks)');
        timer.cancel();
        _fastRefreshTimer = null;

        // The pending figure stays. Until a refresh answers, it is the only
        // place a send still unconfirmed is taken off: the confirmed balance
        // counts the coins it spent. Every refresh that answers writes both
        // figures again.
        return;
      }
      debugPrint('FAST-REFRESH[$ticks/$maxTicks]: Polling...');
      _refreshBalance();
    });
  }

  /// The fee rate, in SOQ/kB, from the latest [refreshFeeRate] request that
  /// has answered: the rate every quote is priced at. The send screen holds
  /// a send to the quote it drew, so a rate kept after the draw changes the
  /// figure on screen before it changes any bound.
  double? _feePerKb;

  /// The number of the last [refreshFeeRate] request made, and of the one
  /// whose answer [_feePerKb] holds.
  int _feeRequestsMade = 0;
  int _feeRequestKept = 0;

  /// Ask the network for the fee rate the next send is priced at, and keep
  /// it unless a request made after this one has already answered. On no
  /// answer, and on an answer under it, the rate is the least rate a send is
  /// priced at ([TxBuilder.minFeeRateSatPerKb]): a gateway outage never
  /// raises a fee, and the rate kept is the rate the quote is priced at.
  /// Returns the rate kept.
  Future<double> refreshFeeRate() async {
    final request = ++_feeRequestsMade;
    double rate;
    try {
      rate = await _rpcService.estimateSmartFee(6);
    } catch (e) {
      debugPrint('FEE: estimateSmartFee failed, pricing at the floor: $e');
      rate = TxBuilder.minFeeRateSoqPerKb;
    }
    if (!rate.isFinite || rate < TxBuilder.minFeeRateSoqPerKb) {
      rate = TxBuilder.minFeeRateSoqPerKb;
    }
    if (request > _feeRequestKept) {
      _feeRequestKept = request;
      _feePerKb = rate;
    }
    return _feePerKb!;
  }

  /// The fee a send of [amountSat] shors pays right now, from the coins this
  /// wallet holds at the rate [refreshFeeRate] fetched: the figure the send
  /// screen shows, and the bound [sendTransaction] holds the send to. Null
  /// before a rate is fetched, or when the coins do not cover the send.
  FeeQuote? quoteFee({required int amountSat}) {
    final rate = _feePerKb;
    if (rate == null) return null;
    return _txBuilder.quoteSoqFee(amountSat: amountSat, feePerKb: rate);
  }

  /// The most one send carries right now, from the coins this wallet holds
  /// at the rate [refreshFeeRate] fetched, and whether the weight of one
  /// transaction is what holds it down: what the send screen says when
  /// [quoteFee] has no quote for an amount. Null before a rate is fetched.
  SendCeiling? sendCeiling() {
    final rate = _feePerKb;
    if (rate == null) return null;
    return _txBuilder.soqSendCeiling(feePerKb: rate);
  }

  /// Send a real PQ-signed SOQ transaction to the network. Transparent only.
  ///
  /// Sends [amountSat] shors to [toAddress], paying no more than [maxFeeSat]
  /// at [feePerKb]: the amount, the figure and the rate the screen showed,
  /// taken before the credential and handed through unchanged. The amount
  /// is a whole number of shors from the screen to the payee output. A
  /// caller that shows no figure is held to [TxBuilder.defaultMaxFeeSat].
  ///
  /// Returns the transaction ID on success.
  /// Throws [AmountBelowMinimumException], before the recovery phrase is
  /// read, when the amount is under [TxBuilder.softDustSat];
  /// [FeeAboveQuoteException], before anything is signed, when the
  /// fee would exceed that bound; [InsufficientFundsException] or
  /// [RpcException] on other failures.
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) =>
      // One at a time with opening a wallet and switching the network: the
      // key derived below must belong to the wallet whose coins are spent,
      // and must not land in the cache after a switch has cleared it.
      _walletOp(() => _sendLocked(
            toAddress: toAddress,
            amountSat: amountSat,
            feePerKb: feePerKb,
            maxFeeSat: maxFeeSat,
          ));

  Future<String> _sendLocked({
    required String toAddress,
    required int amountSat,
    required double? feePerKb,
    required int? maxFeeSat,
  }) async {
    if (!state.hasWallet) throw Exception('No wallet');
    // The send screen refuses before the credential on no chain tip; this is
    // the same rule at the provider, for any other caller.
    if (state.blockHeight == 0) throw StateError('No chain tip yet');
    // The least a send carries, as the send screen refuses it before the
    // credential: held here before the coins are fetched and before the
    // recovery phrase is read, so no key is derived for a send not made.
    if (amountSat < TxBuilder.softDustSat) {
      throw AmountBelowMinimumException(
          amountSat: amountSat, minimumSat: TxBuilder.softDustSat);
    }

    state = state.copyWith(isLoading: true, clearError: true);

    // ⛔ From here to the end of this send no refresh writes a balance pair
    // ([_sendUnderWay]): the pair in [state] is from before the send.
    _sendUnderWay = true;
    _sendEpoch++;
    _heldPair = null;
    _trackerPairSkipped = false;
    // Whether this send took itself off the pair in [state], by its own
    // write.
    var tookItselfOff = false;
    // Whether this send, having taken nothing off, asks for a refresh as it
    // ends.
    var readAgain = false;
    try {
      // 1. Fetch LIVE UTXOs from ElectrumX (not stale local cache)
      debugPrint('SEND[2/6] Fetching live UTXOs from ElectrumX...');
      final liveUtxos = await _balanceService.getUtxos(state.address);
      await _utxoService.syncFromRemote(liveUtxos);
      debugPrint('SEND[2/6] ${liveUtxos.length} UTXOs, '
          'total=${liveUtxos.fold<int>(0, (s, u) => s + u.valueSat)} sat');

      // 2. Get keypair — use session cache or derive from mnemonic
      debugPrint('SEND[3/6] Getting FIPS 204 keypair...');
      if (_cachedPk == null || _cachedSk == null) {
        final mnemonic = await _storageService.readMnemonic();
        if (mnemonic == null) throw Exception('Wallet data corrupted');
        final seed = SeedPhrase(words: mnemonic.split(' '));
        final accountIndex = await _storageService.readAccountIndex();
        final (pk, sk) = await _keyService.deriveNativeKeyPair(
          seed,
          network: state.network,
          accountIndex: accountIndex,
        );
        _cachedPk = pk;
        _cachedSk = sk;
        debugPrint('SEND[3/6] Keypair derived and cached (pk ${pk.length} bytes)');
      } else {
        debugPrint('SEND[3/6] Using cached keypair');
      }
      final publicKey = _cachedPk!;
      final secretKey = _cachedSk!;

      // The broadcast whose reply was lost, if one is on record. The
      // builder reads the same record first, and may hand back its id in
      // place of a new transaction ([settledEarlier] below).
      final earlier = await _utxoService.pendingBroadcast();

      // 3. Build, sign, and broadcast
      debugPrint('SEND[4/6] Building transaction...');
      final txid = await _txBuilder.sendTransaction(
        toAddress: toAddress,
        amountSat: amountSat,
        secretKey: secretKey,
        publicKey: publicKey,
        myAddress: state.address,
        // ⛔ The approval, unchanged: the rate the screen priced at, so the
        // gateway is not asked again, and the figure it showed, which the
        // fee may not exceed. Nothing here recomputes it: a coin pruned by
        // the sync above, or a rate that landed since, can only make the
        // builder refuse and the screen quote again.
        feePerKb: feePerKb,
        maxFeeSat: maxFeeSat,
        assetType: AssetType.soq,
        confidential: false,
      );

      // The history row and the balance are display figures, in SOQ: this
      // send's is its shors, divided once.
      final amount = amountSat / 100000000;

      // What the send takes off the home figure: the amount and the fee it
      // was bound to (see the optimistic balance below).
      final feeSoq = (maxFeeSat ?? TxBuilder.defaultMaxFeeSat) / 100000000;

      // A send settled from an earlier broadcast may already be in the
      // history (the refresh found it at the indexer and listed it), and so
      // may a send a history sync listed while the builder finished its
      // bookkeeping, since the sync runs outside this queue: then no row is
      // added. The one row is the send's own, at the time and count it was
      // listed with; a sync that could not read the raw transaction lists it
      // as a receipt of its change.
      //
      // ⛔ WHICH OF THE TWO IT IS comes from the record of the lost reply,
      // never from the row: a row says the indexer holds the transaction,
      // not that the pair in [state] counts it. A transaction first sent by
      // this send is counted by no pair asked for before it, and the send
      // comes off here, as it does below. An earlier broadcast the indexer
      // holds may or may not be counted by the pair in [state]: nothing is
      // computed, and the indexer is asked again as this send ends.
      final settledEarlier = earlier != null && earlier.txid == txid;
      final rows = state.recentTransactions;
      final listed = _withOwnSendRow(rows, txid, amount);
      if (listed != null) {
        if (!identical(listed, rows)) {
          state = state.copyWith(recentTransactions: listed);
          await TxHistoryService.save(listed);
        }
        if (settledEarlier) {
          readAgain = true;
          state = state.copyWith(isLoading: false);
        } else {
          tookItselfOff = true;
          state = state.copyWith(
            pendingBalance: state.pendingBalance - (amount + feeSoq),
            isLoading: false,
          );
        }
        _startFastRefresh();
        return txid;
      }

      // SB-F2: record the outgoing tx in the Activity feed. Append + persist
      // on broadcast success so it shows immediately and survives restart.
      final sentTx = WalletTransaction(
        txid: txid,
        type: TxType.sent,
        amount: amount,
        timestamp: DateTime.now(),
        confirmations: 0,
      );

      // Optimistic balance: take off the amount and the fee the send was
      // bound to, so the balance changes before on-chain confirmation. The
      // builder refused any send that would pay more. With the screen's
      // figure, the send pays less only when the coins changed since the
      // quote. With no figure, the builder's default bound is taken off,
      // and the send can pay less with no coin changed. The next refresh
      // replaces both figures with the chain's.
      //
      // The send comes off once, in the pending figure, as that refresh
      // will report it: until the send confirms, the indexer's confirmed
      // figure still counts the coins it spent, and its unconfirmed figure
      // is the change less those coins. Lowering the balance as well would
      // take the send off twice in the figure Home shows. The pending
      // figure moves by the send, so an earlier send still unconfirmed, or
      // a payment on its way in, stays counted.
      final updatedHistory = [sentTx, ...state.recentTransactions];
      tookItselfOff = true;
      state = state.copyWith(
        pendingBalance: state.pendingBalance - (amount + feeSoq),
        isLoading: false,
        recentTransactions: updatedHistory,
      );
      await TxHistoryService.save(updatedHistory);

      debugPrint('SEND[5/6] Tx sent: $txid');
      debugPrint('SEND[5/6] Optimistic balance: ${state.balance} (pending: ${state.pendingBalance})');

      // Fast-refresh: poll every 5s for 60s to quickly pick up confirmation
      // This clears the "pending" indicator as soon as the TX is mined.
      _startFastRefresh();

      return txid;
    } on EarlierSendSettledException catch (e) {
      // The send tried before this one, whose reply was lost, is on the
      // network, and it is not this send. It joins the history as the send
      // it was, in the place of a row a history sync listed under its id;
      // this one was not made, and the screen says so.
      debugPrint('SEND[ERROR] $e');
      final earlier = WalletTransaction(
        txid: e.earlier.txid,
        type: TxType.sent,
        amount: e.earlier.amountSat / 100000000,
        timestamp: e.earlier.createdAt,
        confirmations: 0,
      );
      final updatedHistory = _withOwnSendRow(
              state.recentTransactions, earlier.txid, earlier.amount) ??
          [earlier, ...state.recentTransactions];
      state = state.copyWith(
        isLoading: false,
        error: 'Transaction failed: $e',
        recentTransactions: updatedHistory,
      );
      await TxHistoryService.save(updatedHistory);
      _startFastRefresh();
      rethrow;
    } catch (e) {
      debugPrint('SEND[ERROR] $e');
      state = state.copyWith(
        isLoading: false,
        error: 'Transaction failed: $e',
      );
      rethrow;
    } finally {
      _sendUnderWay = false;
      _sendEpoch++;
      if (tookItselfOff) _selfOffEpoch = _sendEpoch;
      final held = _heldPair;
      _heldPair = null;
      final skipped = _trackerPairSkipped;
      _trackerPairSkipped = false;
      if (ref.mounted) {
        // A send that took nothing off leaves the figures to the refresh:
        // the pair one was answered meanwhile, and a new one where the
        // indexer holds the transaction or the tracker's pair was skipped.
        if (held != null &&
            held.generation == _refreshGeneration &&
            held.askedEpoch >= _selfOffEpoch) {
          state = state.copyWith(
            balance: held.balance,
            pendingBalance: held.pending,
          );
        }
        if (readAgain || (skipped && !tookItselfOff)) _refreshBalance();
      }
    }
    // NOTE: the secret key is the session-scoped _cachedSk. It is NOT zeroed
    // here — the cache is cleared in wipeWallet() and clearKeyCache() when the
    // session ends. Zeroing on every TX would defeat the purpose of caching.
  }

  /// [rows] with the row of [txid] as the row of a send this wallet made:
  /// type sent and [amount], at the time and confirmations it was listed
  /// with. A history sync that finds the send in the address history first
  /// lists the amount with the fee, or, when it cannot read the raw
  /// transaction, a receipt of the change coin. No row is added, dropped or
  /// moved. Null when no row has the id; [rows] itself when its row is
  /// already the send's own, so that a caller writes nothing.
  ///
  /// The caller holds [txid] as a send of this wallet: the id its send
  /// returned, or the id a broadcast's record holds.
  static List<WalletTransaction>? _withOwnSendRow(
      List<WalletTransaction> rows, String txid, double amount) {
    final at = rows.indexWhere((t) => t.txid == txid);
    if (at < 0) return null;
    final listed = rows[at];
    if (listed.type == TxType.sent && listed.amount == amount) return rows;
    return [...rows]..[at] = WalletTransaction(
        txid: txid,
        type: TxType.sent,
        amount: amount,
        timestamp: listed.timestamp,
        confirmations: listed.confirmations,
      );
  }

  /// Switch network — propagates to ALL services.
  ///
  /// Services switched:
  ///   - RpcService (JSON-RPC endpoint)
  ///   - BalanceService (ElectrumX REST endpoint)
  ///   - UtxoService (UTXO storage partition)
  ///   - TxHistoryService (tx history storage partition)
  ///
  /// Both networks' endpoints are real hostnames; an unreachable one shows
  /// a connection error, never fake data.
  ///
  /// Switches run one at a time and the last request wins: a request for the
  /// network already selected, or already being switched to, is a no-op; a
  /// request for another network waits for the switch in flight to commit and
  /// then runs, unless a later request has chosen differently by then.
  Future<void> setNetwork(SoqNetwork network) async {
    if (network == (_switchTarget ?? state.network)) {
      await _switchInFlight;
      return;
    }
    _switchTarget = network;
    final previous = _switchInFlight;
    final mine = Completer<void>();
    _switchInFlight = mine.future;
    try {
      if (previous != null) await previous.catchError((_) {});
      // Superseded while queued: a later request chose another network.
      if (_switchTarget == network) {
        await _walletOp(() => _switchTo(network));
      }
    } finally {
      if (identical(_switchInFlight, mine.future)) {
        _switchInFlight = null;
        _switchTarget = null;
      }
      mine.complete();
    }
  }

  /// The network a switch in flight is heading to, else null.
  SoqNetwork? _switchTarget;
  Future<void>? _switchInFlight;

  Future<void> _switchTo(SoqNetwork network) async {
    if (network == state.network) return;

    // Hold both polls while the services and the state change, and retire
    // every refresh already in flight: nothing started on the old network
    // may write after this point.
    _refreshTimer?.cancel();
    _fastRefreshTimer?.cancel();
    _fastRefreshTimer = null;
    _refreshGeneration++;
    _parsedTxCache.clear();
    final previous = state.network;
    _applyNetwork(network);
    _walletMoving = true;
    try {
      await _utxoService.setNetwork(network);

      debugPrint('Network: Switched all services to ${network.displayName}');

      if (state.isInitialized) {
        // Re-derive keys for the new network, at the stored account index
        final mnemonic = await _storageService.readMnemonic();
        if (mnemonic != null) {
          final seed = SeedPhrase(words: mnemonic.split(' '));
          final accountIndex = await _storageService.readAccountIndex();
          final keys = await _keyService.deriveFromMnemonic(
            seed,
            network: network,
            accountIndex: accountIndex,
          );
          await _storageService.storeWallet(
            mnemonic: mnemonic,
            keys: keys,
            network: network,
          );
          clearKeyCache(); // the cached keypair belongs to the old HRP
          // The new network's own history partition, nothing carried across.
          final history = await TxHistoryService.load();
          state = state.copyWith(
            keys: keys,
            network: network,
            balance: 0,
            pendingBalance: 0,
            blockHeight: 0,
            recentTransactions: history,
          );
          _walletMoving = false;
          _refreshBalance();
          _startAutoRefresh();
        }
      } else {
        state = state.copyWith(network: network);
      }
      _walletMoving = false;
    } catch (e) {
      _walletMoving = false;
      // A switch that fails (a storage write refused, a derivation error)
      // leaves nothing half-applied: the services return to the network the
      // state still names, and its poll resumes. The caller sees the error.
      _parsedTxCache.clear();
      _applyNetwork(previous);
      await _utxoService.setNetwork(previous);
      clearKeyCache();
      if (state.isInitialized) {
        _refreshBalance();
        _startAutoRefresh();
      }
      rethrow;
    }
  }

  /// Settle a broadcast whose reply was lost against the indexer, without a
  /// new send and without the send screen's balance gate. When the indexer
  /// has the transaction, it went through: the record is marked found, never
  /// deleted, so the retry the person may still make returns this txid in
  /// place of a new transaction, and the send joins the history once. When
  /// the indexer does not have it, the record goes only once its transaction
  /// can no longer confirm ([_ruledOut]). A balance that already fell by its
  /// amount is not touched; the refresh above read it from the chain.
  ///
  /// It runs beside sends and switches, not under [_walletOp]: it acts only
  /// on the record it read, in the partition it read it from, and writes
  /// nothing once a switch, an open, a wipe or a restore has retired
  /// [generation].
  Future<void> _settlePendingWithIndexer(
      int generation, int tip, List<Utxo> unspent) async {
    bool stale() => generation != _refreshGeneration;
    final scope = _utxoService.pendingScope;
    final PendingBroadcast? pending;
    try {
      pending = await _utxoService.pendingBroadcast();
    } catch (e) {
      debugPrint('REFRESH: pending broadcast not read: $e');
      return;
    }
    if (pending == null || stale()) return;
    final record = pending;
    if (!record.found) {
      final String raw;
      try {
        raw = await _balanceService.getRawTransaction(record.txid);
      } catch (_) {
        // Not there, or no answer: the record stays, unless another
        // transaction has spent one of its coins too deep to be undone.
        if (!stale() && await _ruledOut(record, tip, unspent) && !stale()) {
          await _utxoService.clearPendingBroadcast(record.txid, scope);
          debugPrint('REFRESH: the broadcast of ${record.txid} is ruled out: '
              'another transaction spent its coins');
        }
        return;
      }
      if (stale()) return;
      // Bytes that are not this transaction say nothing of it.
      if (_parseAs(raw, record.txid) == null) return;
      await _utxoService.markPendingFound(record.txid, scope);
      if (stale()) return;
    }
    // A history sync may have listed the id before this, and not as the
    // send it is: that row becomes the send's own, and none is added.
    final rows = state.recentTransactions;
    final listed =
        _withOwnSendRow(rows, record.txid, record.amountSat / 100000000);
    if (listed != null) {
      if (!identical(listed, rows)) {
        state = state.copyWith(recentTransactions: listed);
        await TxHistoryService.save(listed);
      }
      return;
    }
    final updatedHistory = [
      WalletTransaction(
        txid: record.txid,
        type: TxType.sent,
        amount: record.amountSat / 100000000,
        timestamp: record.createdAt,
        confirmations: 0,
      ),
      ...state.recentTransactions,
    ];
    state = state.copyWith(recentTransactions: updatedHistory);
    await TxHistoryService.save(updatedHistory);
    debugPrint('REFRESH: the broadcast of ${pending.txid} settled at the '
        'indexer');
  }

  /// The depth at which a transaction that spends one of a record's coins
  /// rules the record out. The node refuses to reorganise the chain 288
  /// blocks deep or more (nMaxReorgDepth, on mainnet and stagenet), so a
  /// conflict that deep is final and the record's transaction can never
  /// confirm. A shallower depth would drop a record a reorganisation could
  /// still confirm, and the send after it would pay twice.
  static const ruledOutDepth = 288;

  /// Raw transactions [_ruledOut] fetches in one refresh at most; the rest
  /// wait for the next.
  static const _ruledOutFetches = 10;

  /// Where [_ruledOut]'s fetches resume for the record it last scanned, so
  /// entries the indexer cannot serve do not hold back the ones after them.
  ({String txid, int next})? _ruledOutScan;

  /// [raw] parsed, when its bytes are the transaction [txid]; else null.
  static ParsedTx? _parseAs(String raw, String txid) {
    try {
      final tx = TxParser.parse(raw);
      return tx.txid == txid ? tx : null;
    } catch (_) {
      return null;
    }
  }

  /// Whether [record] can no longer confirm: a coin it spends is gone from
  /// the indexer's unspent list [unspent], and another transaction in the
  /// address history spends that coin at [ruledOutDepth] confirmations or
  /// more. A history entry counts only when its bytes hash to its id. A
  /// record whose bytes do not parse, or a history that cannot be read, is
  /// never ruled out. Entries already parsed are all checked; up to
  /// [_ruledOutFetches] others are fetched, from where the last refresh
  /// left off.
  Future<bool> _ruledOut(
      PendingBroadcast record, int tip, List<Utxo> unspent) async {
    final ParsedTx tx;
    try {
      tx = TxParser.parse(record.hex);
    } catch (_) {
      return false;
    }
    final listed = {for (final u in unspent) '${u.txid}:${u.vout}'};
    final gone = {
      for (final i in tx.inputs) '${i.prevTxid}:${i.prevVout}',
    }..removeAll(listed);
    if (gone.isEmpty) return false;

    final List<TxHistoryEntry> history;
    try {
      history = await _balanceService.getHistory(state.address);
    } catch (_) {
      return false;
    }
    // A spend of a coin is no lower in the chain than the coin's parent; a
    // parent the history does not place sets no floor.
    final heightOf = {for (final e in history) e.txid: e.height};
    int? floor;
    for (final coin in gone) {
      final h = heightOf[coin.split(':').first] ?? 0;
      floor = floor == null || h < floor ? h : floor;
    }
    final candidates = history
        .where((e) =>
            e.txid != record.txid &&
            e.height > 0 &&
            e.height >= floor! &&
            tip - e.height + 1 >= ruledOutDepth)
        .toList()
      ..sort((a, b) => a.height.compareTo(b.height));

    bool spendsGone(ParsedTx other) =>
        other.inputs.any((i) => gone.contains('${i.prevTxid}:${i.prevVout}'));

    final unread = <TxHistoryEntry>[];
    for (final entry in candidates) {
      final other = _parsedTxCache[entry.txid];
      if (other == null) {
        unread.add(entry);
      } else if (other.txid == entry.txid && spendsGone(other)) {
        return true;
      }
    }
    if (unread.isEmpty) return false;

    final scan = _ruledOutScan;
    var next = scan != null && scan.txid == record.txid ? scan.next : 0;
    for (var n = 0; n < _ruledOutFetches && n < unread.length; n++) {
      final entry = unread[next % unread.length];
      next++;
      final String raw;
      try {
        raw = await _balanceService.getRawTransaction(entry.txid);
      } catch (_) {
        continue;
      }
      final other = _parseAs(raw, entry.txid);
      if (other == null) continue;
      _parsedTxCache[entry.txid] = other;
      if (spendsGone(other)) return true;
    }
    _ruledOutScan = (txid: record.txid, next: next);
    return false;
  }

  /// ⛔ One history sync at a time. The 30-second poll, the 5-second burst
  /// after a send and a pull to refresh all come through here, and the sync
  /// awaits the indexer for every unknown transaction. Two syncs in flight
  /// each decided what was new at their start, each found the same deposit
  /// unknown, and each listed it: every receive showed twice. A caller that
  /// finds one running waits for it and then for one more pass, on the tip
  /// and coins of the last caller to join: the running one may have read the
  /// history before a deposit the caller's balance already counts. Every
  /// caller that joins before that pass starts shares it, so at most one
  /// pass waits, and a refresh awaited for a spinner ends when it does. A
  /// sync retired by a wallet or network switch is no longer the running
  /// one: it writes nothing past its generation, and the replacement
  /// wallet's history does not wait on its fetches.
  Future<void>? _historySync;
  int _historySyncGeneration = -1;

  /// The one pass waiting behind [_historySync], and the view it runs on.
  Future<void>? _historyFollowUp;
  int _historyFollowUpGeneration = -1;
  int _followUpTip = 0;
  List<Utxo> _followUpUtxos = const [];

  /// Sync transaction history from ElectrumX into the Activity feed.
  ///
  /// Compares chain-reported txids against locally-tracked transactions
  /// and discovers new incoming TXs (pool payouts, external deposits) that
  /// weren't initiated from SoquShield.
  Future<void> _syncTransactionHistory(
    int tipHeight,
    List<Utxo> currentUtxos,
    int generation,
  ) {
    final running = _historySync;
    if (running != null && _historySyncGeneration == generation) {
      _followUpTip = tipHeight;
      _followUpUtxos = currentUtxos;
      final waiting = _historyFollowUp;
      if (waiting != null && _historyFollowUpGeneration == generation) {
        return waiting;
      }
      late final Future<void> followUp;
      followUp = running.then((_) async {
        if (identical(_historyFollowUp, followUp)) _historyFollowUp = null;
        if (generation != _refreshGeneration) return;
        // Through the slot again, so the pass is serialised like any other.
        await _syncTransactionHistory(
            _followUpTip, _followUpUtxos, generation);
      });
      _historyFollowUp = followUp;
      _historyFollowUpGeneration = generation;
      return followUp;
    }
    late final Future<void> sync;
    sync = _runHistorySync(tipHeight, currentUtxos, generation)
        .whenComplete(() {
      if (identical(_historySync, sync)) _historySync = null;
    });
    _historySync = sync;
    _historySyncGeneration = generation;
    return sync;
  }

  Future<void> _runHistorySync(
    int tipHeight,
    List<Utxo> currentUtxos,
    int generation,
  ) async {
    try {
      if (state.address.isEmpty) return;

      final chainHistory = await _balanceService.getHistory(state.address);
      if (generation != _refreshGeneration) return;
      if (chainHistory.isEmpty) return;

      // Build a set of txids we already know about
      final knownTxids = state.recentTransactions.map((t) => t.txid).toSet();

      // Build a map of txid → total value from current UTXOs
      // (UTXOs belonging to our address in a given TX = received amount),
      // summed in satoshis and divided once, so the amount is the nearest
      // double to the exact total.
      final utxoSatByTxid = <String, int>{};
      for (final utxo in currentUtxos) {
        utxoSatByTxid.update(
          utxo.txid,
          (v) => v + utxo.valueSat,
          ifAbsent: () => utxo.valueSat,
        );
      }

      // Discover new transactions — BOTH directions (bead m4f P2). Sends are
      // recorded locally at broadcast (SB-F2), but after a seed restore that
      // local record is gone, so unknown txids are reconstructed from raw
      // transactions: outputs paying our script = received; inputs spending
      // our own earlier outputs = sent. Single-address wallet, so "ours" is
      // one script compare. SOQ only — USDSOQ outputs ride other witness
      // versions and stay out of this feed.
      final ourSpkHex = hex.encode(_txBuilder.scriptPubKeyForAddress(state.address));
      var rawFetches = 0;
      // Bounded per cycle so a 100-entry restore can't hammer the REST bridge
      // (120 rpm rate limit) — the 30s poll converges over a few cycles.
      const maxRawFetchesPerSync = 40;

      Future<ParsedTx?> parsedTx(String txid) async {
        final cached = _parsedTxCache[txid];
        if (cached != null) return cached;
        if (rawFetches >= maxRawFetchesPerSync) return null;
        rawFetches++;
        try {
          final raw = await _balanceService.getRawTransaction(txid);
          return _parsedTxCache[txid] = TxParser.parse(raw);
        } catch (e) {
          debugPrint('HISTORY: raw fetch/parse failed for $txid: $e');
          return null;
        }
      }

      // Block-time estimate at the 60s target spacing. The REST bridge has no
      // header endpoint, so this is approximate by design (variance in block
      // times) — but derived from height, not fabricated at render time.
      DateTime estimateBlockTime(int confs) => DateTime.now()
          .subtract(Duration(minutes: confs > 0 ? confs : 0));

      // A transaction the indexer lists twice (its mempool entry beside its
      // confirmed one, as it confirms) is one transaction, at the height
      // that confirms it.
      final listed = <String, TxHistoryEntry>{};
      for (final entry in chainHistory) {
        final before = listed[entry.txid];
        if (before == null || entry.height > before.height) {
          listed[entry.txid] = entry;
        }
      }
      int confirmationsOf(TxHistoryEntry entry) =>
          entry.height > 0 ? tipHeight - entry.height + 1 : 0;

      final newTxs = <WalletTransaction>[];
      for (final entry in listed.values) {
        if (knownTxids.contains(entry.txid)) continue;
        final confs = confirmationsOf(entry);

        final tx = await parsedTx(entry.txid);
        if (tx == null) {
          // Budget exhausted or fetch failed — fall back to the old
          // UTXO-derived receive detection so fresh deposits still land.
          final sat = utxoSatByTxid[entry.txid];
          if (sat != null && sat > 0) {
            newTxs.add(WalletTransaction(
              txid: entry.txid,
              type: TxType.received,
              amount: sat / 100000000.0,
              timestamp: estimateBlockTime(confs),
              confirmations: confs,
            ));
          }
          continue;
        }

        var receivedSat = 0;
        for (final out in tx.outputs) {
          if (hex.encode(out.scriptPubKey) == ourSpkHex) {
            receivedSat += out.valueSat;
          }
        }

        // Inputs we spent: prevouts of a single-address wallet's sends are its
        // own earlier outputs, and those source txs are in this same history.
        var spentSat = 0;
        for (final txIn in tx.inputs) {
          final prev = await parsedTx(txIn.prevTxid);
          if (prev != null && txIn.prevVout < prev.outputs.length) {
            final o = prev.outputs[txIn.prevVout];
            if (hex.encode(o.scriptPubKey) == ourSpkHex) {
              spentSat += o.valueSat;
            }
          }
        }

        if (spentSat > 0) {
          // Net outflow (recipient amount + fee; change already netted out).
          final net = (spentSat - receivedSat) / 100000000.0;
          if (net > 0) {
            newTxs.add(WalletTransaction(
              txid: entry.txid,
              type: TxType.sent,
              amount: net,
              timestamp: estimateBlockTime(confs),
              confirmations: confs,
            ));
          }
        } else if (receivedSat > 0) {
          newTxs.add(WalletTransaction(
            txid: entry.txid,
            type: TxType.received,
            amount: receivedSat / 100000000.0,
            timestamp: estimateBlockTime(confs),
            confirmations: confs,
          ));
        }
      }

      // The raw fetches above awaited; a switch since then means these rows
      // belong to the old network and must not reach the new partition.
      if (generation != _refreshGeneration) return;

      // A row the indexer lists takes its confirmations from the height it
      // lists it at: 0 at height 0 or below (in the mempool, or back in it
      // after a reorganisation), the count from the tip above that. A row
      // the indexer does not list keeps its count. Nothing else of a row
      // changes.
      var recounted = 0;
      final current = state.recentTransactions.map((t) {
        final entry = listed[t.txid];
        if (entry == null) return t;
        final confs = confirmationsOf(entry);
        if (confs == t.confirmations) return t;
        recounted++;
        return WalletTransaction(
          txid: t.txid,
          type: t.type,
          amount: t.amount,
          timestamp: t.timestamp,
          confirmations: confs,
        );
      }).toList();

      // Idempotent by id, against the state as it is NOW: a row that landed
      // while the fetches above awaited (a send recorded at broadcast, an
      // earlier sync) is not listed again.
      final present = current.map((t) => t.txid).toSet();
      final fresh = newTxs.where((t) => present.add(t.txid)).toList();
      if (fresh.isNotEmpty || recounted > 0) {
        debugPrint('HISTORY: Discovered ${fresh.length} new TX(s), '
            '$recounted recounted');
        final merged = [...fresh, ...current]
          ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
        // Cap at 100 entries
        final capped = merged.length > 100 ? merged.sublist(0, 100) : merged;
        state = state.copyWith(recentTransactions: capped);
        // The save fixes its partition at the call, so the rows land under
        // this network's key whatever a switch does while it awaits.
        await TxHistoryService.save(capped);
      }
    } catch (e) {
      debugPrint('HISTORY: Sync failed (non-fatal): $e');
    }
  }

  /// SECURITY: Zero and clear the session-scoped keypair cache.
  /// Called on wipe, lock, and app background to ensure secret key
  /// material doesn't persist in Dart heap when the wallet isn't active.
  /// Whether a signing keypair is held in memory right now.
  ///
  /// Exists so a test can pin the one failure here that moves coins: a
  /// switch that leaves the closed wallet's ML-DSA-44 secret key in place
  /// would let the next send sign the newly opened wallet's transaction
  /// with the previous wallet's key. The cache is otherwise only filled by
  /// a real send, which a unit test cannot reach.
  @visibleForTesting
  bool get hasCachedKeypair => _cachedSk != null;

  /// Put a keypair in the cache, as a send would. Tests only.
  @visibleForTesting
  void cacheKeypairForTest(Uint8List publicKey, Uint8List secretKey) {
    _cachedPk = publicKey;
    _cachedSk = secretKey;
  }

  void clearKeyCache() {
    if (_cachedSk != null) {
      _cachedSk!.fillRange(0, _cachedSk!.length, 0);
      _cachedSk = null;
    }
    _cachedPk = null;
  }

  /// Every wallet id the registry names, the primary wallet always among
  /// them. An unreadable registry still yields the primary wallet.
  Future<List<String>> _registeredWalletIds() async => {
        WalletRecord.primaryId,
        for (final w in await _storageService.listWallets()) w.id,
      }.toList();

  /// Wipe wallet from device. IRREVERSIBLE.
  Future<void> wipeWallet() async {
    _stopAutoRefresh();
    // Retire the refresh in flight: stopping the timers does not cancel a
    // reply already awaited, and it must write nothing after the deletes.
    _refreshGeneration++;
    clearKeyCache(); // Zero secret key from memory FIRST
    // Every network's UTXO partition, through the instance that wrote them:
    // on iOS the two storage instances use different keychain accessibility,
    // and the plugin's deleteAll matches only its own. Every wallet's, read
    // from the registry before the wipe below removes it.
    await _utxoService.clearAll();
    await _utxoService.clearWallets(await _registeredWalletIds());
    await _storageService.wipeWallet(); // SS-10: deleteAll() also clears the XMSS vault seed
    await WalletPresence.clear();
    // A preferences file that cannot be read must not leave the state, and
    // a hold, in place after the secrets are gone.
    try {
      await TxHistoryService.clear(); // F14
    } catch (e) {
      debugPrint('[wipeWallet] history not cleared: $e');
    }
    await _wipeResidualPrefsData(); // SS-10: clear residual SharedPreferences data
    // ⛔ Every service back on the primary slot, after the deletes above
    // that name the open wallet. This notifier outlives the wipe: the create
    // or restore that follows stores its phrase in the slot that is open,
    // and a device with no wallet list opens the primary slot at launch.
    // Left on an added wallet's id, that phrase would be stored where no
    // launch reads it.
    _applyWallet(WalletRecord.primaryId);
    state = const WalletState();
  }

  /// SS-10: remove residual per-user data from SharedPreferences so a resold
  /// device carries nothing over to the next owner, across every network
  /// partition. The secure-storage namespace (mnemonic + XMSS vault seed) is
  /// wiped separately via SecureStorageService.wipeWallet(); this covers the
  /// plaintext SharedPreferences surface, including the keys earlier builds
  /// wrote for features this build no longer carries:
  ///   - `soqshield_tx_history_<network>` (the other network's history;
  ///     TxHistoryService.clear() covers only the current one)
  ///   - `soqshield_lightning_*` (pre-Opt2 legacy channel state)
  ///   - `soqshield_channels_<network>` (self-custody channels)
  ///   - `soq_sns_cache_<network>` (SNS name-resolution cache)
  ///   - `soqushield_quests_*` (quest/badge progress)
  ///   - `soq_w_<id>_soqshield_tx_history_<network>` (every other wallet's
  ///     history, on every network)
  Future<void> _wipeResidualPrefsData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stale = prefs
          .getKeys()
          .where((k) =>
              TxHistoryService.isHistoryKey(k) ||
              k.startsWith('soqshield_lightning_') ||
              k.startsWith('soqshield_channels_') ||
              k.startsWith('soq_sns_cache_') ||
              k.startsWith('soqushield_quests_'))
          .toList();
      for (final k in stale) {
        await prefs.remove(k);
      }
    } catch (e) {
      debugPrint('[wipeWallet] residual cleanup skipped: $e');
    }
  }
}

final walletProvider = NotifierProvider<WalletNotifier, WalletState>(
    WalletNotifier.new);
