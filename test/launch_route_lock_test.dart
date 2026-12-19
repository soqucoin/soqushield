// Where a locked wallet opens when the platform names a route.
//
// A returning wallet is locked at launch, and the splash screen sends it to
// the lock screen. The router takes its first location from the platform's
// launch route when there is one (go_router, _effectiveInitialLocation), and
// afterwards takes any route the platform pushes. On Android the embedding
// fills both from the intent: the `route` extra or the intent's data at a
// cold start (FlutterFragmentActivity.getInitialRoute,
// FlutterActivityAndFragmentDelegate.maybeGetInitialRouteFromIntent), and the
// data of a new intent while the app runs (onNewIntent).
//
// The router is one global object, built on first use, so the launch case
// runs first in this file.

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
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/address_book/address_book_screen.dart';
import 'package:soqushield/screens/auth/lock_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

const _mainnetAddress =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';

WalletState _wallet() => WalletState(
      keys: WalletKeys(
        publicKey: Uint8List(WalletKeys.pubKeySize),
        address: _mainnetAddress,
        derivationPath: "m/44'/21329'/0'/0/0",
        accountIndex: 0,
        createdAt: DateTime(2026, 1, 1),
      ),
      network: SoqNetwork.mainnet,
      backupConfirmed: true,
      isInitialized: true,
    );

/// A device credential that is asked for and never answers, so the wallet
/// stays locked for the whole test.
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

/// The app with a wallet on the device and the lock state a launch gives it.
Widget _lockedApp(_PendingAuthService credential) => ProviderScope(
      overrides: [
        authProvider.overrideWith(() => MockAuthNotifier(AuthStatus.locked)),
        authServiceProvider.overrideWithValue(credential),
        walletProvider.overrideWith(() => MockWalletNotifier(_wallet())),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      ],
      child: const SoquShieldApp(),
    );

/// Drops the tree so the lock screen's pending prompt and the inactivity
/// timer do not outlive the test.
Future<void> _drop(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(minutes: 6));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('a launch that names a route opens a locked wallet on the lock '
      'screen', (t) async {
    t.platformDispatcher.defaultRouteNameTestValue = '/address-book';
    addTearDown(t.platformDispatcher.clearDefaultRouteNameTestValue);
    final credential = _PendingAuthService();

    await t.pumpWidget(_lockedApp(credential));
    await t.pump(const Duration(seconds: 3));
    await t.pump();

    final onScreen = [
      if (find.byType(LockPilotScreen).evaluate().isNotEmpty) 'the lock screen',
      if (find.byType(AddressBookScreen).evaluate().isNotEmpty)
        'the address book',
    ];
    await _drop(t);

    expect(onScreen, ['the lock screen'],
        reason: 'the wallet is locked, the credential was asked for '
            '${credential.prompts} times, and the launch shows $onScreen');
  });

  testWidgets('a route the platform pushes while the wallet is locked leaves '
      'the lock screen up', (t) async {
    final credential = _PendingAuthService();
    router.go('/lock'); // where a lock from the background leaves the app

    await t.pumpWidget(_lockedApp(credential));
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(LockPilotScreen), findsOneWidget);

    final tookTheLockDown = <String>[];
    for (final route in const [
      '/settings',
      '/address-book',
      '/send',
      '/seed-backup',
      '/seed-restore',
      '/create-account',
      // The router reads a location with no leading slash, or with a
      // trailing one, as the route it names. The guard holds for each form.
      'settings',
      'address-book',
      'send',
      'seed-backup',
      '/settings/',
      '/seed-backup/',
    ]) {
      await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/navigation',
        const JSONMethodCodec().encodeMethodCall(MethodCall(
          'pushRouteInformation',
          <String, dynamic>{'location': route, 'state': null},
        )),
        (_) {},
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 600));
      if (find.byType(LockPilotScreen).evaluate().isEmpty) {
        tookTheLockDown.add(route);
      }
      router.go('/lock');
      await t.pump();
      await t.pump(const Duration(milliseconds: 600));
    }
    await _drop(t);

    expect(tookTheLockDown, isEmpty,
        reason: 'the wallet is locked, the credential was never answered, '
            'and these pushed routes replaced the lock screen: '
            '$tookTheLockDown');
  });
}
