// A route the platform pushed before the auth check answered gives way to
// the lock screen when the lock lands.
//
// While the auth check has not answered, the router lets a route through.
// When the answer is `locked`, or the check has not answered within the
// grace, the screen the platform pushed must give way to the lock screen.
// The router does this by re-reading the auth status on each change
// (`refreshListenable` in lib/router.dart).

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
import 'package:soqushield/screens/settings/settings_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

Completer<AuthStatus> _answer = Completer<AuthStatus>();

class _Controlled extends AsyncNotifier<AuthStatus> implements AuthNotifier {
  @override
  Future<AuthStatus> build() => _answer.future;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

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

Widget _app() => ProviderScope(
      overrides: [
        authProvider.overrideWith(_Controlled.new),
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

List<String> _onScreen() => [
      if (find.byType(LockPilotScreen, skipOffstage: false).evaluate().isNotEmpty)
        'the lock screen',
      if (find.byType(AddressBookScreen, skipOffstage: false)
          .evaluate()
          .isNotEmpty)
        'the address book',
      if (find.byType(SettingsPilotScreen, skipOffstage: false)
          .evaluate()
          .isNotEmpty)
        'Settings',
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'a route pushed before the check answers gives way to the lock screen '
      'when the answer is locked', (t) async {
    _answer = Completer<AuthStatus>();
    router.go('/splash');
    await t.pumpWidget(_app());
    await t.pump(const Duration(milliseconds: 100));

    await _platformPushes(t, '/address-book');
    final before = _onScreen();

    _answer.complete(AuthStatus.locked);
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final after = _onScreen();
    await _drop(t);

    expect(before, contains('the address book'),
        reason: 'the route opens while the check has not answered');
    expect(after, ['the lock screen'],
        reason: 'the wallet is locked and these screens are still up: $after');
  });

  testWidgets(
      'a route pushed before the check answers gives way to the lock screen '
      'when the check has not answered within the grace', (t) async {
    _answer = Completer<AuthStatus>();
    router.go('/splash');
    await t.pumpWidget(_app());
    await t.pump(const Duration(milliseconds: 100));

    await _platformPushes(t, '/settings');
    final before = _onScreen();

    await t.pump(const Duration(seconds: 3));
    await t.pump(const Duration(milliseconds: 600));
    final after = _onScreen();
    await _drop(t);

    expect(before, contains('Settings'),
        reason: 'the route opens while the check has not answered');
    expect(after, ['the lock screen'],
        reason: 'the check never answered and these screens are still up '
            'after the grace: $after');
  });
}
