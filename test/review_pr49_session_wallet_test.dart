// A wallet created on this run of the app is stored at creation and keeps
// its phrase in memory until the backup is confirmed. These cases check that
// the stored wallet's phrase is not shown without the credential once the
// owner has left the phrase screen or the app has locked.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/lock_pilot_screen.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

class _PendingAuthService extends FakeAuthService {
  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    return Completer<AuthOutcome>().future;
  }

  @override
  Future<bool> authenticateWithBiometrics() async =>
      (await authenticate()) == AuthOutcome.success;
}

Future<bool> _reveal(WidgetTester t, String firstWord,
    {bool panelExpected = true}) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  final panel = find.text('Tap to reveal recovery phrase');
  if (panelExpected) expect(panel, findsOneWidget);
  if (panel.evaluate().isEmpty) return false;
  await t.tap(panel);
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  return find.text(firstWord).evaluate().isNotEmpty;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(ProviderContainer, FakeAuthService)> createdWallet(
      WidgetTester t) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final credential = FakeAuthService();
    final c = ProviderContainer(overrides: [
      authProvider
          .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
      authServiceProvider.overrideWithValue(credential),
    ]);
    await t.runAsync(() async {
      c.read(walletProvider);
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (!c.read(walletProvider).isLoading) break;
      }
      await c.read(authProvider.future);
      await c.read(walletProvider.notifier).createWallet('Test');
    });
    return (c, credential);
  }

  testWidgets('A: created wallet is stored, owner leaves via a lock and an '
      'unlock, reopens the phrase screen: no words without the credential',
      (t) async {
    final (c, credential) = await createdWallet(t);
    final s = c.read(walletProvider);
    expect(s.seedPhrase, isNotNull);
    expect(s.backupConfirmed, isFalse);
    expect(secureStore['soq_mnemonic_v2'], s.seedPhrase!.mnemonic,
        reason: 'the wallet is in storage from the moment it is created');

    // The phrase screen is left: the app goes to the background and comes
    // back, the session locks it, and the owner unlocks to the home screen.
    await t.runAsync(() async {
      c.read(sessionProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      c.read(sessionProvider.notifier).onAppBackground();
      c.read(sessionProvider.notifier).onAppForeground();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    expect(c.read(authProvider).value, AuthStatus.locked,
        reason: 'the departure locked the app');
    c.read(authProvider.notifier).unlock();
    expect(c.read(walletProvider).seedPhrase, isNotNull,
        reason: 'the lock does not clear the phrase in memory');

    // Later, the home reminder or Settings opens the phrase screen.
    final first = s.seedPhrase!.words.first;
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SeedBackupScreen()),
    ));
    final shown = await _reveal(t, first);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => c.read(walletProvider.notifier).wipeWallet());
    c.dispose();

    expect(shown && credential.prompts == 0, isFalse,
        reason: 'the stored wallet\'s words are on screen and the credential '
            'was asked for ${credential.prompts} times');
  });

  testWidgets('C (control): after the backup is confirmed the reveal asks '
      'for the credential', (t) async {
    final (c, credential) = await createdWallet(t);
    final first = c.read(walletProvider).seedPhrase!.words.first;
    await t.runAsync(() => c.read(walletProvider.notifier).confirmBackup());
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SeedBackupScreen()),
    ));
    final shown = await _reveal(t, first);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => c.read(walletProvider.notifier).wipeWallet());
    c.dispose();
    expect(credential.prompts, 1);
    expect(shown, isTrue);
  });

  testWidgets('B: a locked wallet created this session (phrase in memory), '
      'phrase route named by the platform: no words', (t) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final words = [...List.filled(23, 'zoo'), 'wrong'];
    final keys = WalletKeys(
      publicKey: Uint8List(WalletKeys.pubKeySize),
      address: 'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
      derivationPath: "m/44'/21329'/0'/0/0",
      accountIndex: 0,
      createdAt: DateTime(2026, 1, 1),
    );
    final credential = _PendingAuthService();
    router.go('/lock');
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider.overrideWith(() => MockAuthNotifier(AuthStatus.locked)),
        authServiceProvider.overrideWithValue(credential),
        walletProvider.overrideWith(() => MockWalletNotifier(WalletState(
              keys: keys,
              seedPhrase: SeedPhrase(words: words),
              network: SoqNetwork.mainnet,
              backupConfirmed: false,
              isInitialized: true,
            ))),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      ],
      child: const SoquShieldApp(),
    ));
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(LockPilotScreen), findsOneWidget);
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(const MethodCall(
          'pushRouteInformation',
          <String, dynamic>{'location': '/seed-backup', 'state': null})),
      (_) {},
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final before = credential.prompts; // the lock screen's own prompt
    final shown = await _reveal(t, 'zoo', panelExpected: false) ||
        find.textContaining('zoo').evaluate().isNotEmpty;
    final revealPrompts = credential.prompts - before;
    final prompts = credential.prompts;
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));
    expect(shown, isFalse,
        reason: 'locked, no credential answered (reveal asked '
            '$revealPrompts times, $prompts prompts in all), and the phrase '
            'is on screen');
  });
}
