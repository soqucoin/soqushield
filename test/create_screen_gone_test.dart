// The create screen while a create runs.
//
// A create that stored its wallet writes the account record and the
// biometric choice and tells the session whether or not the screen is still
// up: the status is `authenticated`, so a return from the background locks
// the wallet. The screen goes when the platform names a route during the
// create: with no account the router sends it to the welcome screen, which
// replaces the create screen. A create that failed writes nothing.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/create_account_pilot_screen.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// The real account writes, on a device with a screen lock and a biometric
/// sensor. [lockCheck], when set, holds the screen-lock check open.
class _Device extends AuthService {
  Completer<bool>? lockCheck;
  @override
  Future<bool> isDeviceAuthAvailable() =>
      lockCheck?.future ?? Future.value(true);
  @override
  Future<bool> isBiometricAvailable() async => true;
}

/// Lets the providers' real work run until [done] holds, for ten seconds at
/// most.
Future<void> _until(WidgetTester t, bool Function() done) async {
  for (var i = 0; i < 400 && !done(); i++) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)));
    await t.pump();
  }
}

/// The app on the create screen of a device with no wallet, the name typed.
Future<ProviderContainer> _onCreateScreen(
    WidgetTester t, _Device device) async {
  router.go('/create-account');
  await t.pumpWidget(ProviderScope(
    overrides: [
      authServiceProvider.overrideWithValue(device),
      networkStatsProvider.overrideWith((ref) => const AsyncData(
          NetworkStats(blocks: 1234, peers: 8, reachable: true))),
      chainWeatherProvider.overrideWith((ref) =>
          Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      quietDisplayPrefs,
      quietPrice,
    ],
    child: const SoquShieldApp(),
  ));
  final container =
      ProviderScope.containerOf(t.element(find.byType(SoquShieldApp)));
  await _until(t, () => container.read(authProvider).hasValue);
  await t.pump(const Duration(milliseconds: 600));
  expect(container.read(authProvider).value, AuthStatus.noAccount,
      reason: 'a device with no wallet');
  expect(find.byType(CreateAccountPilotScreen), findsOneWidget);
  await t.enterText(find.byType(TextField), 'Main');
  return container;
}

/// Activate is tapped on the create screen, and the create is held open at
/// its read of the store, before it has made a key. [biometrics] false
/// switches the biometric unlock off first.
Future<({ProviderContainer container, Completer<void> hold})> _createInFlight(
    WidgetTester t,
    {bool biometrics = true}) async {
  final container = await _onCreateScreen(t, _Device());
  if (!biometrics) {
    await t.tap(find.text('Unlock with Face ID / Touch ID'));
    await t.pump();
  }
  final hold = Completer<void>();
  secureStorageReadHolds['soq_mnemonic_v2'] = hold;
  await t.tap(find.text('ACTIVATE'));
  await _until(t, () => container.read(walletProvider).isLoading);
  expect(container.read(walletProvider).isLoading, isTrue,
      reason: 'control: the create is running');
  return (container: container, hold: hold);
}

/// The platform names a route while the app runs, as the data of a new
/// intent does on Android. With no account it goes to the welcome screen,
/// and the create screen is gone.
Future<void> _platformReplacesScreen(WidgetTester t) async {
  await t.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/navigation',
    const JSONMethodCodec().encodeMethodCall(const MethodCall(
      'pushRouteInformation',
      <String, dynamic>{'location': '/wallets', 'state': null},
    )),
    (_) {},
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 600));
  expect(find.byType(CreateAccountPilotScreen, skipOffstage: false),
      findsNothing,
      reason: 'control: the create screen has gone');
}

/// Lets the held create run to its end, and the screen's own steps after it.
Future<void> _finish(WidgetTester t,
    ({ProviderContainer container, Completer<void> hold}) run) async {
  run.hold.complete();
  await _until(t, () => !run.container.read(walletProvider).isLoading);
  await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 600));
}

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

  testWidgets('a create whose screen has gone before it finishes writes the '
      'account record and leaves a session that locks', (t) async {
    final run = await _createInFlight(t);
    await _platformReplacesScreen(t);

    await _finish(t, run);
    final loaded = run.container.read(walletProvider).hasWallet;
    final status = run.container.read(authProvider).value;
    // The person leaves the app and comes back.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final afterReturn = run.container.read(authProvider).value;
    await _drop(t);

    expect(loaded, isTrue, reason: 'control: the wallet is loaded');
    expect(
        (
          record: secureStore['soq_account_name'],
          biometric: secureStore['soq_biometric_enabled'],
          status: status,
          afterReturn: afterReturn
        ),
        (
          record: 'Main',
          biometric: 'true',
          status: AuthStatus.authenticated,
          afterReturn: AuthStatus.locked
        ));
  });

  for (final gone in [false, true]) {
    final where = gone ? 'its screen gone' : 'its screen up';

    testWidgets('a create with the biometric unlock switched off stores it '
        'off, $where', (t) async {
      final run = await _createInFlight(t, biometrics: false);
      if (gone) await _platformReplacesScreen(t);

      await _finish(t, run);
      final status = run.container.read(authProvider).value;
      final phrase = find.byType(SeedBackupScreen).evaluate().isNotEmpty;
      await _drop(t);

      expect(
          (
            record: secureStore['soq_account_name'],
            biometric: secureStore['soq_biometric_enabled'],
            status: status
          ),
          (
            record: 'Main',
            biometric: 'false',
            status: AuthStatus.authenticated
          ));
      if (!gone) expect(phrase, isTrue, reason: 'the phrase screen follows');
    });

    testWidgets('a create whose account record cannot be written still sets '
        'the status, $where', (t) async {
      final run = await _createInFlight(t);
      secureStorageWriteFailures.add('soq_account_name');
      if (gone) await _platformReplacesScreen(t);

      await _finish(t, run);
      final loaded = run.container.read(walletProvider).hasWallet;
      final status = run.container.read(authProvider).value;
      final phrase = find.byType(SeedBackupScreen).evaluate().isNotEmpty;
      await _drop(t);

      expect(loaded, isTrue, reason: 'control: the wallet is loaded');
      expect(
          (
            writeTried:
                !secureStorageWriteFailures.contains('soq_account_name'),
            record: secureStore['soq_account_name'],
            status: status
          ),
          (writeTried: true, record: null, status: AuthStatus.authenticated));
      if (!gone) expect(phrase, isTrue, reason: 'the phrase screen follows');
    });
  }

  testWidgets('a create that failed before its store, its screen gone, '
      'writes no account record and leaves the status as it was', (t) async {
    final run = await _createInFlight(t, biometrics: false);
    secureStorageWriteFailures.add('soq_mnemonic_v2');
    await _platformReplacesScreen(t);

    await _finish(t, run);
    final wallet = run.container.read(walletProvider);
    final status = run.container.read(authProvider).value;
    await _drop(t);

    expect((failed: wallet.error != null, loaded: wallet.hasWallet),
        (failed: true, loaded: false),
        reason: 'control: the create failed and stored nothing');
    expect(
        (
          record: secureStore['soq_account_name'],
          biometric: secureStore['soq_biometric_enabled'],
          status: status
        ),
        (record: null, biometric: null, status: AuthStatus.noAccount));
  });

  testWidgets('a create whose screen has gone during the screen-lock check '
      'stops there and leaves the gone screen alone', (t) async {
    final device = _Device()..lockCheck = Completer<bool>();
    final container = await _onCreateScreen(t, device);
    await t.tap(find.text('ACTIVATE'));
    await t.pump();
    await _platformReplacesScreen(t);

    // A setState on the gone screen is an uncaught error, which fails this
    // test.
    device.lockCheck!.complete(true);
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    final wallet = container.read(walletProvider);
    await _drop(t);

    expect((creating: wallet.isLoading, loaded: wallet.hasWallet),
        (creating: false, loaded: false));
  });
}
