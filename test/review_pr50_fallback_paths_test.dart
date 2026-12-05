// Review of PR 50, round one: paths taken from the hold at a launch where the
// encrypted store does not open, on the store model of
// encrypted_store_fallback_test.dart (copied, unchanged). Not part of the
// change. Nothing here ran on a device.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_record.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/secure_storage_service.dart';

class _AndroidStore {
  final Map<String, String> encrypted = {};
  final Map<String, String> older = {};
  bool _opens = true;
  bool _fellBack = false;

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

Future<ProviderContainer> _launchedApp() async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  return c;
}

Future<void> _settle() async {
  for (var i = 0; i < 40; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final phrase = kat['mnemonic'] as String;
  const other = 'dawn used circle caution fine struggle sentence punch else '
      'smoke alone dinner another diamond pizza diary duck curve message '
      'frequent report slush loyal theory';

  late _AndroidStore store;
  late HttpOverrides? previous;

  setUp(() async {
    store = _AndroidStore()..install();
    SharedPreferences.setMockInitialValues({});
    previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();
    store.launch(encryptedStoreOpens: true);
    final first = await _launchedApp();
    await first.read(walletProvider.notifier).restoreFromMnemonic(phrase);
    await _settle();
    first.dispose();
    // A second good launch, so the wallet has its registry row.
    store.launch(encryptedStoreOpens: true);
    final second = await _launchedApp();
    await _settle();
    second.dispose();
  });
  tearDown(() => HttpOverrides.global = previous);

  test('Create called during the hold leaves the stored phrase in place at '
      'the next good launch', () async {
    store.launch(encryptedStoreOpens: false);
    final held = await _launchedApp();
    expect(held.read(walletProvider).error, kWalletStoreUnreadable);
    // No screen reached from the hold offers Create: Back from the phrase
    // never lands on /welcome (seed_backup_screen.dart, _back). Called
    // directly, it is refused:
    await held.read(walletProvider.notifier).createWallet('Second');
    await _settle();
    held.dispose();

    store.launch(encryptedStoreOpens: true);
    expect(await SecureStorageService().readMnemonic(), phrase);
  });

  test('Import a wallet from the hold keeps the held wallet in the wallet '
      'list, and open, at the next good launch', () async {
    store.launch(encryptedStoreOpens: false);
    final held = await _launchedApp();
    expect(held.read(walletProvider).error, kWalletStoreUnreadable);
    // Settings > Wallets on this device > Import a wallet:
    final added = await held
        .read(walletProvider.notifier)
        .importAdditionalWallet(name: 'Imported', mnemonic: other);
    expect(added, isNull, reason: 'the import was not refused in the hold');
    held.dispose();

    store.launch(encryptedStoreOpens: true);
    final after = await _launchedApp();
    addTearDown(after.dispose);
    final ids = (await after.read(walletProvider.notifier).listWallets())
        .map((w) => w.id)
        .toList();
    expect(ids, contains(WalletRecord.primaryId),
        reason: 'the wallet the device held is gone from the list');
    expect(after.read(walletProvider.notifier).openWalletId,
        WalletRecord.primaryId,
        reason: 'the launch opened the imported wallet instead');
  });
}
