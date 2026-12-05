// A wallet stored by a build from before the presence mark is not offered
// onboarding, and keeps its stored phrase, when Android cannot open the
// encrypted store at a launch before the one that writes its mark.
//
// Builds up to 2.8.0 wrote no mark (lib/services/wallet_presence.dart). A
// wallet they stored has its phrase in the encrypted store, no mark, and, once
// the app has seen it send or receive, its history in the preferences file
// under `soqshield_tx_history_<network>`. That history is the state these
// cases start from. The mark is written at the first launch that reads the
// phrase.
//
// The other cases hold the edges of that rule: a history with no wallet
// behind it holds the launch until the wipe in Settings removes it; a new
// install with no history reaches onboarding; an added wallet's history counts
// and the network flag a wipe keeps does not; iOS does not read the history.
//
// The store double follows the Android side of flutter_secure_storage 9.2.4,
// as in test/encrypted_store_fallback_test.dart.
//
// Nothing here ran on a device.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/wallet_presence.dart';

/// The plugin's one file, read through the encryption when it opens and as
/// stored when it does not, with the copy the plugin makes when it opens.
class _AndroidStore {
  final Map<String, String> encrypted = {};
  final Map<String, String> older = {};
  bool _opens = true;
  bool _fellBack = false;

  /// A new launch of the app: whether the encrypted store opens in it.
  void launch({required bool encryptedStoreOpens}) {
    _opens = encryptedStoreOpens;
    _fellBack = false;
  }

  Map<String, String> get _inUse {
    if (_opens && !_fellBack) {
      encrypted.addAll(older);
      older.clear();
      return encrypted;
    }
    _fellBack = true;
    return older;
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args =
            (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
        final store = _inUse;
        switch (call.method) {
          case 'read':
            return store[args['key'] as String];
          case 'write':
            store[args['key'] as String] = args['value'] as String;
            return null;
          case 'delete':
            store.remove(args['key'] as String);
            return null;
          case 'deleteAll':
            store.clear();
            return null;
          case 'readAll':
            return Map<String, String>.from(store);
          case 'containsKey':
            return store.containsKey(args['key'] as String);
        }
        return null;
      },
    );
  }
}

class _RefusingHttpClient implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      throw const SocketException('no network in tests');
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RefusingOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RefusingHttpClient();
}

Future<void> _settle([int turns = 40]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

/// A launch's wallet provider, loaded.
Future<ProviderContainer> _launchedApp() async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  return c;
}

/// The history an earlier build saved after a refresh that found a received
/// transaction, in that build's format (TxHistoryService.save).
const _historyKey = 'soqshield_tx_history_mainnet';
final _historyRow = jsonEncode([
  {
    'txid': 'aa' * 32,
    'type': 1,
    'amount': 12.5,
    'timestamp': 1764000000000,
    'confirmations': 6,
  }
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final phrase = kat['mnemonic'] as String;
  const phraseKey = 'soq_mnemonic_v2';

  late _AndroidStore store;
  late HttpOverrides? previous;

  setUp(() async {
    store = _AndroidStore()..install();
    SharedPreferences.setMockInitialValues({});
    previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();

    // The earlier build: the store opens, the user restores a wallet, the
    // account record is written as the restore screen does, and a refresh
    // finds a received transaction and saves the history.
    store.launch(encryptedStoreOpens: true);
    final first = await _launchedApp();
    await first.read(walletProvider.notifier).restoreFromMnemonic(phrase);
    await AuthService().createAccount('My Wallet');
    await _settle();
    first.dispose();
    expect(store.encrypted[phraseKey], phrase);
    expect(store.encrypted['soq_account_name'], 'My Wallet');

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_historyKey, _historyRow);
    // The earlier build wrote no mark: the mark did not exist.
    await prefs.remove(WalletPresence.key);
    expect(await WalletPresence.marked(), isFalse);
  });
  tearDown(() => HttpOverrides.global = previous);

  test('control: with the store open the wallet-holder is sent to the lock '
      'screen, and is marked from then on', () async {
    store.launch(encryptedStoreOpens: true);
    final c = await _launchedApp();
    addTearDown(c.dispose);
    expect(await c.read(authProvider.future), AuthStatus.locked);
    expect(await WalletPresence.marked(), isTrue);
  });

  test('a launch with the encrypted store not opening does not offer '
      'onboarding to the wallet-holder, and holds', () async {
    store.launch(encryptedStoreOpens: false);
    final c = await _launchedApp();
    addTearDown(c.dispose);

    expect(await c.read(authProvider.future), isNot(AuthStatus.noAccount),
        reason: 'the device holds a wallet and an account record, and the '
            'launch routes to the welcome screen');
    expect(c.read(walletProvider).storeHeld, isTrue,
        reason: 'the wallet state is that of a device with no wallet');
  });

  test('the stored phrase is still there at the next launch, after the user '
      'did what that launch offered', () async {
    store.launch(encryptedStoreOpens: false);
    final second = await _launchedApp();
    if (await second.read(authProvider.future) == AuthStatus.noAccount) {
      // The welcome screen is up: the user taps Create.
      await second.read(walletProvider.notifier).createWallet('Second');
      await _settle();
    } else {
      // Create from any screen still reachable is refused.
      await second.read(walletProvider.notifier).createWallet('Second');
      await _settle();
      expect(second.read(walletProvider).error, kWalletStoreUnreadable);
    }
    second.dispose();

    store.launch(encryptedStoreOpens: true);
    expect(await SecureStorageService().readMnemonic(), phrase,
        reason: 'the wallet created at the launch without the store has '
            'replaced the stored phrase of the wallet the device held');
  });

  test('after the held launch, the next launch that opens the store loads '
      'the wallet and writes the mark', () async {
    store.launch(encryptedStoreOpens: false);
    final held = await _launchedApp();
    expect(held.read(walletProvider).storeHeld, isTrue);
    expect(await WalletPresence.marked(), isFalse);
    held.dispose();

    store.launch(encryptedStoreOpens: true);
    final c = await _launchedApp();
    addTearDown(c.dispose);
    expect(c.read(walletProvider).storeHeld, isFalse);
    expect(c.read(walletProvider).hasWallet, isTrue);
    expect(await c.read(authProvider.future), AuthStatus.locked);
    expect(await WalletPresence.marked(), isTrue);
    expect(store.encrypted[phraseKey], phrase);
  });

  test('a history with no wallet behind it holds the launch, and the wipe '
      'in Settings removes it, so the next launch reaches onboarding',
      () async {
    // The wallet is gone from the store; the history stayed.
    store.encrypted.clear();
    store.older.clear();
    store.launch(encryptedStoreOpens: false);
    final held = await _launchedApp();
    expect(await held.read(authProvider.future), AuthStatus.locked);
    expect(held.read(walletProvider).storeHeld, isTrue);

    // The wipe, as Settings runs it.
    await held.read(walletProvider.notifier).wipeWallet();
    await AuthService().clearAccount();
    held.dispose();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.contains('tx_history')), isEmpty);

    store.launch(encryptedStoreOpens: false);
    final next = await _launchedApp();
    addTearDown(next.dispose);
    expect(await next.read(authProvider.future), AuthStatus.noAccount);
    expect(next.read(walletProvider).storeHeld, isFalse);
    await next.read(walletProvider.notifier).createWallet('New');
    await _settle();
    expect(next.read(walletProvider).error, isNull);
    expect(next.read(walletProvider).hasWallet, isTrue);
  });

  test('a new install, with no history and the store not opening, reaches '
      'onboarding', () async {
    store.encrypted.clear();
    store.older.clear();
    await (await SharedPreferences.getInstance()).clear();

    store.launch(encryptedStoreOpens: false);
    final c = await _launchedApp();
    addTearDown(c.dispose);
    expect(await c.read(authProvider.future), AuthStatus.noAccount);
    expect(c.read(walletProvider).storeHeld, isFalse);
  });

  test('an added wallet\'s history counts, and a key the wipe keeps does '
      'not', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    await prefs.setBool('soqshield_mainnet_seen_live', true);
    expect(await WalletPresence.indicated(), isFalse,
        reason: 'the network flag survives a wipe by design');
    await prefs.setString(
        'soq_w_abc123_soqshield_tx_history_stagenet', _historyRow);
    expect(await WalletPresence.indicated(), isTrue);
  });

  test('on iOS a history with no wallet in the keychain is not read as a '
      'wallet', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    store.encrypted.clear();
    store.older.clear();

    store.launch(encryptedStoreOpens: true);
    final c = await _launchedApp();
    addTearDown(c.dispose);
    expect(await WalletPresence.indicated(), isFalse);
    expect(await c.read(authProvider.future), AuthStatus.noAccount);
    expect(c.read(walletProvider).storeHeld, isFalse);
  });
}
