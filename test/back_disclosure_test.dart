// Back on the phrase screen of a new wallet, opened by the create screen's
// go, leads to the risk disclosure, as Continue does.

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
import 'package:soqushield/screens/auth/risk_disclosure_screen.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

void main() {
  testWidgets('Back on the phrase screen of a new wallet shows the risk disclosure', (t) async {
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
    router.go('/seed-backup'); // as _createAccount in create_account_pilot_screen.dart does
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
    final disclosureShown =
        find.byType(RiskDisclosureScreen).evaluate().isNotEmpty;

    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));

    expect(disclosureShown, isTrue,
        reason: 'Back took a new wallet into the app without the risk '
            'disclosure');
  });
}
