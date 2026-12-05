// The router's guard when the auth check is slow or fails.
//
// A locked wallet is redirected to the lock screen (launch_route_lock_test).
// A check that has not answered leaves the status unknown; after the
// router's grace (3 s from the app's start) the app treats that as locked,
// and a failed check is
// locked at once, so a route the platform pushes in either state lands on
// the lock screen and not on the screen it names.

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
import 'package:soqushield/screens/auth/lock_pilot_screen.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/screens/settings/settings_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// An auth check that never answers.
class _NeverAnswers extends AsyncNotifier<AuthStatus> implements AuthNotifier {
  @override
  Future<AuthStatus> build() => Completer<AuthStatus>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// An auth check that fails.
class _Fails extends AsyncNotifier<AuthStatus> implements AuthNotifier {
  @override
  Future<AuthStatus> build() async => throw StateError('keychain unavailable');
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A device credential that is asked for and never answers.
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

WalletState _wallet() => WalletState(
      keys: WalletKeys(
        publicKey: Uint8List(WalletKeys.pubKeySize),
        address:
            'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
        derivationPath: "m/44'/21329'/0'/0/0",
        accountIndex: 0,
        createdAt: DateTime(2026, 1, 1),
      ),
      network: SoqNetwork.mainnet,
      backupConfirmed: true,
      isInitialized: true,
    );

Widget _app(AuthNotifier Function() auth) => ProviderScope(
      overrides: [
        authProvider.overrideWith(auth),
        authServiceProvider.overrideWithValue(_PendingAuthService()),
        walletProvider.overrideWith(() => MockWalletNotifier(_wallet())),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      ],
      child: const SoquShieldApp(),
    );

Future<void> _platformPushes(WidgetTester t, String route) async {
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

  test('the guard redirects a locked wallet alone', () {
    expect(guardedRedirect(AuthStatus.locked, '/settings'), '/lock');
    expect(guardedRedirect(AuthStatus.locked, '/lock'), isNull);
    expect(guardedRedirect(AuthStatus.locked, '/splash'), isNull);
    expect(guardedRedirect(AuthStatus.authenticated, '/settings'), isNull);
    expect(guardedRedirect(AuthStatus.noAccount, '/welcome'), isNull);
    expect(guardedRedirect(null, '/settings'), isNull,
        reason: 'unknown for the moments a check takes; the app turns it '
            'into locked after the grace');
  });

  testWidgets('a route pushed after the grace, with the auth check still '
      'unanswered, lands on the lock screen', (t) async {
    router.go('/splash');
    await t.pumpWidget(_app(_NeverAnswers.new));
    await t.pump(const Duration(seconds: 3));
    await t.pump(const Duration(milliseconds: 600));

    await _platformPushes(t, '/seed-backup');
    final lock = find.byType(LockPilotScreen).evaluate().isNotEmpty;
    final phrase = find.byType(SeedBackupScreen).evaluate().isNotEmpty;
    await _drop(t);

    expect(lock, isTrue);
    expect(phrase, isFalse,
        reason: 'the auth check never answered and the phrase screen opened');
  });

  testWidgets('a route pushed after a failed auth check lands on the lock '
      'screen', (t) async {
    router.go('/splash');
    await t.pumpWidget(_app(_Fails.new));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));

    await _platformPushes(t, '/settings');
    final lock = find.byType(LockPilotScreen).evaluate().isNotEmpty;
    final settings = find.byType(SettingsPilotScreen).evaluate().isNotEmpty;
    await _drop(t);

    expect(lock, isTrue);
    expect(settings, isFalse,
        reason: 'the auth check failed and Settings opened');
  });
}
