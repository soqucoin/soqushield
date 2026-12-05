// A device that holds a wallet is not offered onboarding, and keeps its stored
// phrase, when Android cannot open the encrypted store at one launch.
//
// The wallet in these cases was stored by this build and carries the presence
// mark. A wallet stored by a build without the mark is held by its transaction
// history until its mark is written (wallet_before_the_mark_test.dart); one
// that never sent and never had a transaction found has no history, and is
// not held.
//
// The store in these cases follows the Android side of flutter_secure_storage
// 9.2.4, the locked version (FlutterSecureStorage.java, ensureInitialized and
// checkAndMigrateToEncrypted). Every instance of the app asks for
// encryptedSharedPreferences. The plugin keeps one file and reads it through
// the encryption when it opens. When it opens, the plugin first converts every
// entry written without the encryption, over the entry of the same name. When
// it does not open, the plugin logs the error and reads the file without the
// encryption for the life of the process: the entries written through it are
// not found, a read returns null and nothing is thrown. The double keeps the
// two views as two maps.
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
import 'package:soqushield/services/secure_storage_service.dart';

/// The two views of the Android plugin's one file, and the rule for which
/// one answers.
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

    // The first launch: the store opens and the user restores a wallet.
    store.launch(encryptedStoreOpens: true);
    final first = await _launchedApp();
    await first.read(walletProvider.notifier).restoreFromMnemonic(phrase);
    await _settle();
    first.dispose();
    expect(store.encrypted[phraseKey], phrase);
  });
  tearDown(() => HttpOverrides.global = previous);

  test('control: a launch with the store open sends the wallet-holder to the '
      'lock screen', () async {
    store.launch(encryptedStoreOpens: true);
    final c = ProviderContainer();
    addTearDown(c.dispose);
    expect(await c.read(authProvider.future), AuthStatus.locked);
  });

  test('a launch at which the encrypted store does not open does not offer '
      'onboarding to a wallet-holder', () async {
    store.launch(encryptedStoreOpens: false);
    final c = ProviderContainer();
    addTearDown(c.dispose);

    expect(await c.read(authProvider.future), isNot(AuthStatus.noAccount),
        reason: 'the device holds a wallet and the launch routes to the '
            'welcome screen, which offers a new wallet');
    expect(store.encrypted[phraseKey], phrase);
  });

  test('the stored phrase is still there at the next launch, after the user '
      'did what that launch offered', () async {
    store.launch(encryptedStoreOpens: false);
    final second = await _launchedApp();
    if (await second.read(authProvider.future) == AuthStatus.noAccount) {
      // Onboarding is on screen: the user creates a wallet.
      await second.read(walletProvider.notifier).createWallet('Second');
      await _settle();
    }
    second.dispose();

    store.launch(encryptedStoreOpens: true);
    expect(await SecureStorageService().readMnemonic(), phrase,
        reason: 'the wallet created at the launch without the store has '
            'replaced the stored phrase of the wallet the device held');
  });
}
