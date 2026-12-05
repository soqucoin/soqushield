// Writes around the hold: a backup confirmed from the hold, a wallet switch
// whose rollback fails, and preferences that cannot be read on a device
// with no wallet. The two-file store model is the one in
// review_pr50_fallback_paths_test.dart: a launch whose encrypted store does
// not open reads and writes the plugin's older file, and the next launch
// that opens it copies the older file over the encrypted one.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';

import 'package:soqushield/models/wallet_record.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/auth/store_hold_screen.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/wallet_presence.dart';

import 'lite_test_support.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

class _AndroidStore {
  final Map<String, String> encrypted = {};
  final Map<String, String> older = {};
  bool _opens = true;

  void launch({required bool encryptedStoreOpens}) =>
      _opens = encryptedStoreOpens;

  Map<String, String> get _inUse {
    if (_opens) {
      encrypted.addAll(older);
      older.clear();
      return encrypted;
    }
    return older;
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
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
    });
  }
}

/// Preferences that cannot be read: every load of the file throws.
class _UnreadablePrefs extends InMemorySharedPreferencesStore {
  _UnreadablePrefs() : super.empty();
  @override
  Future<Map<String, Object>> getAll() async =>
      throw PlatformException(code: 'test', message: 'prefs unreadable');
  @override
  Future<Map<String, Object>> getAllWithPrefix(String prefix) async =>
      throw PlatformException(code: 'test', message: 'prefs unreadable');
  @override
  Future<Map<String, Object>> getAllWithParameters(
          GetAllParameters parameters) async =>
      throw PlatformException(code: 'test', message: 'prefs unreadable');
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

Future<ProviderContainer> _launch([List<Override> overrides = const []]) async {
  final c = ProviderContainer(overrides: overrides);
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

  late HttpOverrides? previous;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();
  });
  tearDown(() {
    HttpOverrides.global = previous;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test('from the hold, Settings > Recovery phrase > Continue does not mark '
      'the held wallet backed up', () async {
    final store = _AndroidStore()..install();
    store.launch(encryptedStoreOpens: true);
    final first = await _launch();
    await first.read(walletProvider.notifier).createWallet('Main');
    await _settle();
    first.dispose();
    store.launch(encryptedStoreOpens: true);
    final second = await _launch();
    await _settle();
    expect(second.read(walletProvider).backupConfirmed, isFalse);
    second.dispose();

    store.launch(encryptedStoreOpens: false);
    final held = await _launch();
    expect(held.read(walletProvider).storeHeld, isTrue);
    // The phrase screen shows no words; reveal, tick, Continue
    // (seed_backup_screen.dart:173):
    await held.read(walletProvider.notifier).confirmBackup();
    held.dispose();

    store.launch(encryptedStoreOpens: true);
    expect(await SecureStorageService().isBackupConfirmed(), isFalse,
        reason: 'a backup confirmed in the hold, over an empty phrase '
            'screen, marked the real wallet backed up');
  });

  group('on the plain store mock', () {
    setUp(installSecureStorageMock);

    test('a switch whose rollback fails keeps the hold, and Create does not '
        'write over a stored phrase', () async {
      final overrides = [
        authServiceProvider.overrideWithValue(FakeAuthService()),
        sessionProvider.overrideWith(MockSessionNotifier.new),
      ];
      final first = await _launch(overrides);
      await first.read(walletProvider.notifier).createWallet('A');
      final b = await first
          .read(walletProvider.notifier)
          .createAdditionalWallet(name: 'B');
      await _settle();
      first.dispose();
      expect(b, isNotNull);
      final bKey = WalletRecord.scopeKey(b!.id, 'soq_mnemonic_v2');
      final bPhrase = secureStore[bKey];
      expect(bPhrase, isNotNull);

      // A launch whose load throws after the store showed the wallet:
      // held, store readable.
      secureStorageReadFailures.add('soq_network_v2');
      final held = await _launch(overrides);
      addTearDown(held.dispose);
      expect(held.read(walletProvider).storeHeld, isTrue);

      // Settings > Wallets on this device > B > OPEN. The open fails after
      // the pointer moved, and the rollback's registry read fails.
      secureStorageReadFailures
          .add(WalletRecord.scopeKey(b.id, 'soq_network_v2'));
      secureStorageReadFailuresAfter['soq_wallets_v1'] = 2;
      await held.read(walletProvider.notifier).openWallet(b.id);
      expect(held.read(walletProvider).storeHeld, isTrue,
          reason: 'the failed rollback ended the hold');
      expect(held.read(walletProvider).keys, isNull);

      await held.read(walletProvider.notifier).createWallet('C');
      await _settle();
      expect(secureStore[bKey], bPhrase,
          reason: 'Create replaced the phrase of wallet B');
    });

    test('a fresh install whose preferences cannot be read is held with its '
        'own text; a wipe ends the hold and Create is refused with that '
        'text', () async {
      SharedPreferencesStorePlatform.instance = _UnreadablePrefs();
      final c = await _launch();
      addTearDown(c.dispose);
      final text = c.read(walletProvider).error;
      expect(c.read(walletProvider).storeHeld, isTrue);
      expect(text, allOf(isNotNull, isNot(kWalletStoreUnreadable)),
          reason: 'the store text speaks of a wallet the device may never '
              'have held');
      expect(text, kWalletSettingsUnreadable);

      // Settings > Wipe wallet. TxHistoryService.clear reads the
      // preferences and throws; the wipe still ends.
      await c.read(walletProvider.notifier).wipeWallet();
      expect(c.read(walletProvider).storeHeld, isFalse);

      await c.read(walletProvider.notifier).createWallet('First');
      expect(c.read(walletProvider).error, text);
      expect(c.read(walletProvider).keys, isNull);
      expect(await WalletPresence.marked(), isNull);
    });
  });

  testWidgets('the hold shows the settings text when the preferences could '
      'not be read', (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        walletProvider.overrideWith(() => MockWalletNotifier(const WalletState(
            isLoading: false,
            storeHeld: true,
            error: kWalletSettingsUnreadable))),
      ],
      child: const MaterialApp(home: StoreHoldScreen()),
    ));
    expect(find.text(kWalletSettingsUnreadable), findsOneWidget);
    expect(find.text(kWalletStoreUnreadable), findsNothing);
  });
}
