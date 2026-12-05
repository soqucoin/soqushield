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
// The store double follows the Android side of flutter_secure_storage 9.2.4,
// as in test/encrypted_store_fallback_test.dart.
//
// Nothing here ran on a device.

import 'dart:convert';
import 'dart:io';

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
}
