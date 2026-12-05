// The router's guard on a device with no account.
//
// With the auth status `noAccount` the onboarding screens open and every
// other location goes to the welcome screen: the splash, the welcome
// screen, and the two screens the welcome screen opens (create and
// restore). A route the platform names, such as the wallet list, does not
// open. The create flow still reaches the phrase screen and the risk
// disclosure, since the status is `authenticated` before those open, and a
// wipe from Settings ends on one welcome screen.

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
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/screens/auth/welcome_pilot_screen.dart';
import 'package:soqushield/screens/wallets/wallets_pilot_screen.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// The device credential is set up; the account record is what the secure
/// store holds, as in the app.
class _StoredAccount extends FakeAuthService {
  @override
  Future<bool> hasAccount() async =>
      (secureStore['soq_account_name'] ?? '').isNotEmpty;
  @override
  Future<void> createAccount(String name) async {
    secureStore['soq_account_name'] = name;
  }

  @override
  Future<void> clearAccount() async {
    secureStore.remove('soq_account_name');
  }
}

/// The app at [route] on a device with no wallet, with the real auth check
/// and the real wallet provider.
Future<ProviderContainer> _launchAt(WidgetTester t, String route) async {
  router.go(route);
  await t.pumpWidget(ProviderScope(
    overrides: [
      authServiceProvider.overrideWithValue(_StoredAccount()),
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
  return container;
}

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

/// Tap [finder] and let the providers' real work run.
Future<void> _tapAndWait(WidgetTester t, Finder finder) async {
  await t.tap(finder);
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 3)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 600));
}

/// The create flow from the create screen to the phrase screen.
Future<void> _create(WidgetTester t) async {
  await t.enterText(find.byType(TextField), 'Main');
  await _tapAndWait(t, find.text('ACTIVATE'));
}

Future<void> _drop(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(minutes: 6));
}

int _welcomeScreens() =>
    find.byType(WelcomePilotScreen, skipOffstage: false).evaluate().length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  test('with no account the onboarding screens open and every other '
      'location goes to the welcome screen', () {
    for (final open in [
      '/splash',
      '/welcome',
      '/create-account',
      '/seed-restore'
    ]) {
      expect(guardedRedirect(AuthStatus.noAccount, open), isNull,
          reason: open);
    }
    for (final other in [
      '/',
      '/wallets',
      '/settings',
      '/send',
      '/receive',
      '/lock',
      '/hold',
      '/seed-backup',
      '/risk-disclosure',
      '/guide/1',
    ]) {
      expect(guardedRedirect(AuthStatus.noAccount, other), '/welcome',
          reason: other);
    }
  });

  testWidgets('with no account the wallet list named by the platform does '
      'not open', (t) async {
    await _launchAt(t, '/welcome');
    expect(find.byType(WelcomePilotScreen), findsOneWidget);

    await _platformPushes(t, '/wallets');
    final list = find.byType(WalletsPilotScreen).evaluate().isNotEmpty;
    final welcome = find.byType(WelcomePilotScreen).evaluate().isNotEmpty;
    await _drop(t);

    expect(list, isFalse, reason: 'the wallet list opened with no account');
    expect(welcome, isTrue);
  });

  testWidgets('the create flow reaches the phrase screen and the risk '
      'disclosure', (t) async {
    final container = await _launchAt(t, '/create-account');
    await _create(t);
    final status = container.read(authProvider).value;
    final phrase = find.byType(SeedBackupScreen).evaluate().isNotEmpty;

    await t.tap(find.byIcon(Icons.arrow_back_rounded));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final disclosure =
        find.byType(RiskDisclosureScreen).evaluate().isNotEmpty;
    await _drop(t);

    expect(status, AuthStatus.authenticated);
    expect(phrase, isTrue, reason: 'the create did not reach the phrase');
    expect(disclosure, isTrue,
        reason: 'Back on the phrase did not reach the risk disclosure');
  });

  testWidgets('a wipe from Settings ends on one welcome screen', (t) async {
    final container = await _launchAt(t, '/create-account');
    await _create(t);
    expect(container.read(walletProvider).hasWallet, isTrue);
    router.go('/');
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    router.push('/settings');
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));

    await t.scrollUntilVisible(find.text('Wipe wallet'), 200,
        scrollable: find.byType(Scrollable).first);
    await t.tap(find.text('Wipe wallet'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await _tapAndWait(t, find.text('WIPE WALLET'));

    final status = container.read(authProvider).value;
    final welcomes = _welcomeScreens();
    final stack =
        router.routerDelegate.currentConfiguration.matches.length;
    await _drop(t);

    expect(status, AuthStatus.noAccount);
    expect((welcomes: welcomes, stack: stack), (welcomes: 1, stack: 1));
  });
}
