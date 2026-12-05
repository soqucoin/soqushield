// The restore screen while a restore runs.
//
// Back is held while the restore runs, as the create screen holds it. A
// restore that stored its phrase writes the account record and tells the
// session whether or not the screen is still up: the status is
// `authenticated`, so the background and inactivity lock act on it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:soqushield/screens/auth/risk_disclosure_screen.dart';
import 'package:soqushield/screens/auth/seed_restore_screen.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// The device credential is set up; the account record is what the secure
/// store holds, as in the app.
class _StoredAccount extends FakeAuthService {
  int created = 0;
  @override
  Future<bool> hasAccount() async =>
      (secureStore['soq_account_name'] ?? '').isNotEmpty;
  @override
  Future<void> createAccount(String name) async {
    created++;
    secureStore['soq_account_name'] = name;
  }
}

/// An account record that cannot be read, or cannot be written.
class _FailingAccount extends _StoredAccount {
  _FailingAccount({required this.readFails});
  final bool readFails;
  @override
  Future<bool> hasAccount() async {
    if (readFails) throw StateError('keystore read failed');
    return super.hasAccount();
  }

  @override
  Future<void> createAccount(String name) async {
    created++;
    throw StateError('keystore write failed');
  }
}

/// The restore screen on a device with no wallet, the words pasted, and the
/// keystore write of the phrase held open once Restore is tapped.
Future<({ProviderContainer container, Completer<void> write})>
    _restoreInFlight(WidgetTester t, _StoredAccount service) async {
  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  t.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.getData') {
      return <String, dynamic>{'text': kat['mnemonic']};
    }
    return null;
  });
  addTearDown(() => t.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, null));

  router.go('/seed-restore');
  await t.pumpWidget(ProviderScope(
    overrides: [
      authServiceProvider.overrideWithValue(service),
      networkStatsProvider.overrideWith((ref) => const AsyncData(
          NetworkStats(blocks: 1234, peers: 8, reachable: true))),
      chainWeatherProvider.overrideWith((ref) =>
          Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      quietDisplayPrefs,
      quietPrice,
    ],
    child: const SoquShieldApp(),
  ));
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
  await t.pump(const Duration(milliseconds: 600));
  final container =
      ProviderScope.containerOf(t.element(find.byType(SoquShieldApp)));
  expect(container.read(authProvider).value, AuthStatus.noAccount,
      reason: 'a device with no wallet');
  expect(find.byType(SeedRestoreScreen), findsOneWidget);

  await t.tap(find.text('PASTE FROM CLIPBOARD'));
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
  await t.pump();
  await t.scrollUntilVisible(find.text('RESTORE WALLET'), 200,
      scrollable: find.byType(Scrollable).first);

  final write = Completer<void>();
  secureStorageWriteHolds['soq_mnemonic_v2'] = write;
  await t.tap(find.text('RESTORE WALLET'));
  await t.pump();
  expect(secureStore.containsKey('soq_mnemonic_v2'), isFalse,
      reason: 'the restore has not stored yet');
  return (container: container, write: write);
}

Future<void> _finish(WidgetTester t, Completer<void> write) async {
  write.complete();
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 3)));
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

  testWidgets('the restore screen offers no Back while a restore runs, and '
      'the restore ends on the risk disclosure', (t) async {
    final service = _StoredAccount();
    final run = await _restoreInFlight(t, service);

    final back = find.byIcon(Icons.arrow_back_rounded).evaluate().length;
    await _finish(t, run.write);
    final disclosure =
        find.byType(RiskDisclosureScreen).evaluate().isNotEmpty;
    final status = run.container.read(authProvider).value;
    await _drop(t);

    expect(back, 0, reason: 'Back is offered while the restore runs');
    expect(
        (disclosure: disclosure, accountWrites: service.created, status: status),
        (
          disclosure: true,
          accountWrites: 1,
          status: AuthStatus.authenticated
        ));
  });

  testWidgets('a restore whose screen has gone before it finishes writes the '
      'account record and leaves a session that locks', (t) async {
    final service = _StoredAccount();
    final run = await _restoreInFlight(t, service);

    // The screen goes while the phrase write is in flight.
    router.go('/welcome');
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(SeedRestoreScreen), findsNothing);

    await _finish(t, run.write);
    final loaded = run.container.read(walletProvider).hasWallet;
    final status = run.container.read(authProvider).value;
    // No touch after the restore: the inactivity timeout (5 minutes by
    // default) locks the wallet on its own.
    await t.pump(const Duration(minutes: 6));
    final afterIdle = run.container.read(authProvider).value;
    await _drop(t);

    expect(loaded, isTrue, reason: 'control: the wallet is loaded');
    expect(
        (accountWrites: service.created, status: status, afterIdle: afterIdle),
        (
          accountWrites: 1,
          status: AuthStatus.authenticated,
          afterIdle: AuthStatus.locked
        ));
  });

  for (final readFails in [true, false]) {
    final what = readFails ? 'cannot be read' : 'cannot be written';
    testWidgets('a restore whose account record $what still sets the status, '
        'and with its screen gone the wallet locks when idle', (t) async {
      final run = await _restoreInFlight(t, _FailingAccount(readFails: readFails));

      router.go('/welcome');
      await t.pump();
      await t.pump(const Duration(milliseconds: 600));
      expect(find.byType(SeedRestoreScreen), findsNothing);

      await _finish(t, run.write);
      final loaded = run.container.read(walletProvider).hasWallet;
      final status = run.container.read(authProvider).value;
      await t.pump(const Duration(minutes: 6));
      final afterIdle = run.container.read(authProvider).value;
      await _drop(t);

      expect(loaded, isTrue, reason: 'control: the wallet is loaded');
      expect((status: status, afterIdle: afterIdle),
          (status: AuthStatus.authenticated, afterIdle: AuthStatus.locked));
    });
  }
}
