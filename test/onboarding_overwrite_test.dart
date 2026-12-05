// What onboarding does on a device that already holds a wallet.
//
// The create and restore screens call WalletNotifier.createWallet and
// restoreFromMnemonic, which store the new phrase under the open wallet's
// key. The splash screen shows onboarding only when no wallet is stored, but
// the phrase screen's Back sends a wallet whose backup is not confirmed to
// the welcome screen (seed_backup_screen.dart, _back). These tests hold a
// wallet on the device and check that its stored phrase is still there after
// each of the two calls, and that Back does not open the welcome screen.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/screens/auth/welcome_pilot_screen.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// A second valid 24-word phrase, not the one the device holds (the
/// derivation vectors use "abandon ... art").
final _otherPhrase = '${List.filled(23, 'zoo').join(' ')} vote';

/// Refuses every request the app opens outside a mock client.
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

/// A container whose device holds the wallet of [phrase], restored the way
/// the restore screen does it on a device with no wallet.
Future<ProviderContainer> _deviceWith(String phrase) async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  await c.read(walletProvider.notifier).restoreFromMnemonic(phrase);
  await _settle();
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final phrase = kat['mnemonic'] as String;

  group('the stored phrase of a wallet on the device', () {
    late HttpOverrides? previous;

    setUp(() {
      installSecureStorageMock();
      SharedPreferences.setMockInitialValues({});
      previous = HttpOverrides.current;
      HttpOverrides.global = _RefusingOverrides();
    });

    tearDown(() => HttpOverrides.global = previous);

    test('is still there after restoreFromMnemonic with another phrase',
        () async {
      final c = await _deviceWith(phrase);
      addTearDown(c.dispose);
      expect(await SecureStorageService().readMnemonic(), phrase);

      await c.read(walletProvider.notifier).restoreFromMnemonic(_otherPhrase);
      await _settle();

      expect(await SecureStorageService().readMnemonic(), phrase,
          reason: 'the device held a wallet and a restore replaced its '
              'stored phrase');
    });

    test('is still there after createWallet', () async {
      final c = await _deviceWith(phrase);
      addTearDown(c.dispose);
      expect(await SecureStorageService().readMnemonic(), phrase);

      await c.read(walletProvider.notifier).createWallet('Second');
      await _settle();

      expect(await SecureStorageService().readMnemonic(), phrase,
          reason: 'the device held a wallet and a create replaced its '
              'stored phrase');
    });
  });

  testWidgets('Back on the phrase screen of a wallet whose backup is not '
      'confirmed does not open the welcome screen', (t) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final wallet = WalletState(
      keys: WalletKeys(
        publicKey: Uint8List(WalletKeys.pubKeySize),
        address:
            'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
        derivationPath: "m/44'/21329'/0'/0/0",
        accountIndex: 0,
        createdAt: DateTime(2026, 1, 1),
      ),
      network: SoqNetwork.mainnet,
      backupConfirmed: false,
      isInitialized: true,
    );
    router.go('/seed-backup'); // where Settings pushes the phrase screen
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(FakeAuthService()),
        walletProvider.overrideWith(() => MockWalletNotifier(wallet)),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      ],
      child: const SoquShieldApp(),
    ));
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(SeedBackupScreen), findsOneWidget);

    await t.tap(find.byIcon(Icons.arrow_back_rounded));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final onboardingShown =
        find.byType(WelcomePilotScreen).evaluate().isNotEmpty;

    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));

    expect(onboardingShown, isFalse,
        reason: 'the device holds a wallet and Back opened the welcome '
            'screen, which offers to create or restore a wallet');
  });
}
