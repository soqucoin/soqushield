// The home holds, and offers nothing, when a wallet is on the device and
// its store did not open; and a phrase is stored only behind its mark.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/welcome_pilot_screen.dart';
import 'package:soqushield/screens/auth/store_hold_screen.dart';
import 'package:soqushield/services/wallet_presence.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('the home sends an unreadable store to the hold, outside the '
      'shell, and never opens the welcome screen', (t) async {
    router.go('/');
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(FakeAuthService()),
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

    final hold = find.byType(StoreHoldScreen).evaluate().isNotEmpty;
    final tabBar = find.text('More').evaluate().isNotEmpty;
    final welcome = find.byType(WelcomePilotScreen).evaluate().isNotEmpty;
    final message = find.text(kWalletStoreUnreadable).evaluate().isNotEmpty;
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));

    expect(welcome, isFalse,
        reason: 'the welcome screen offers to create a wallet');
    expect(hold && message, isTrue);
    expect(tabBar, isFalse, reason: 'the hold is drawn inside the shell');
  });

  test('the mark reads true, false, and is written before it is relied on',
      () async {
    expect(await WalletPresence.marked(), isFalse);
    expect(await WalletPresence.mark(), isTrue);
    expect(await WalletPresence.marked(), isTrue);
    await WalletPresence.clear();
    expect(await WalletPresence.marked(), isFalse);
  });
}
