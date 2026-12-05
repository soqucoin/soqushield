// Review of PR 50, round one: what the hold leaves reachable, and when the
// hold is entered on a device that holds no wallet. Not part of the change.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/screens/auth/welcome_pilot_screen.dart';
import 'package:soqushield/screens/settings/settings_pilot_screen.dart';
import 'package:soqushield/services/wallet_presence.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

Future<ProviderContainer> _launch() async {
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

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('from the hold, Settings > Recovery phrase > back does not '
      'reach the welcome screen', (t) async {
    router.go('/');
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(FakeAuthService()),
        sessionProvider.overrideWith(MockSessionNotifier.new),
        walletProvider.overrideWith(() => MockWalletNotifier(
            const WalletState(
                isLoading: false,
                storeHeld: true,
                error: kWalletStoreUnreadable))),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
        quietDisplayPrefs,
        quietPrice,
      ],
      child: const SoquShieldApp(),
    ));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    expect(find.text(kWalletStoreUnreadable), findsOneWidget,
        reason: 'the hold is on screen');

    // The hold is drawn outside the shell: no tab bar, no drawer. Its one
    // way on is Settings.
    expect(find.text('More'), findsNothing,
        reason: 'the tab bar is drawn under the hold');
    await t.tap(find.text('SETTINGS'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.byType(SettingsPilotScreen), findsOneWidget,
        reason: 'Settings opened from the hold');
    await t.scrollUntilVisible(find.text('Recovery phrase'), 200,
        scrollable: find.byType(Scrollable).last);
    await t.tap(find.text('Recovery phrase'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.byType(SeedBackupScreen), findsOneWidget,
        reason: 'the recovery phrase screen opened');
    await t.tap(find.byIcon(Icons.arrow_back_rounded).last);
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));

    final welcome = find.byType(WelcomePilotScreen).evaluate().isNotEmpty;
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));
    expect(welcome, isFalse,
        reason: 'the welcome screen offers Create and Restore from the hold');
  });

  test('on iOS a mark with no wallet in the store (a backup restored to a '
      'new phone) does not hold the device', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({WalletPresence.key: true});
    for (var launch = 0; launch < 3; launch++) {
      final c = await _launch();
      final auth = await c.read(authProvider.future);
      final held = c.read(walletProvider).storeHeld;
      c.dispose();
      expect(held, isFalse, reason: 'launch $launch held an iOS device');
      expect(auth, isNot(AuthStatus.locked));
    }
  });

  test('on Android a mark with no wallet in the store holds the device, and '
      'the hold names Settings > Wipe wallet and the recovery phrase',
      () async {
    SharedPreferences.setMockInitialValues({WalletPresence.key: true});
    final c = await _launch();
    addTearDown(c.dispose);
    expect(await c.read(authProvider.future), AuthStatus.locked);
    expect(c.read(walletProvider).storeHeld, isTrue);
    expect(c.read(walletProvider).error, kWalletStoreUnreadable);
    expect(kWalletStoreUnreadable, contains('Settings > Wipe wallet'));
    expect(kWalletStoreUnreadable, contains('recovery phrase'));
  });

  test('a create whose phrase write fails leaves the device held at the next '
      'launch', () async {
    final first = await _launch();
    secureStorageWriteFailures.add('soq_mnemonic_v2');
    await first.read(walletProvider.notifier).createWallet('First');
    first.dispose();
    expect(secureStore.containsKey('soq_mnemonic_v2'), isFalse);

    final next = await _launch();
    addTearDown(next.dispose);
    expect(next.read(walletProvider).error, isNot(kWalletStoreUnreadable),
        reason: 'a first-time user whose create failed once is held, '
            'with no wallet anywhere');
  });

  test('an error set while holding replaces the hold error', () async {
    SharedPreferences.setMockInitialValues({WalletPresence.key: true});
    final c = await _launch();
    addTearDown(c.dispose);
    expect(c.read(walletProvider).error, kWalletStoreUnreadable);
    // Wallets on this device > Import, with words that are not a phrase.
    await c
        .read(walletProvider.notifier)
        .importAdditionalWallet(name: 'x', mnemonic: 'not a phrase');
    expect(c.read(walletProvider).storeHeld, isTrue,
        reason: 'the home screen checks this exact string and goes to '
            '/welcome on any other');
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            null);
  });
}
