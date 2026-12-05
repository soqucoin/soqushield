// The create and restore screens stay on the provider's error when nothing
// was stored: here, a presence mark that cannot be written.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:soqushield/main.dart' show SoquShieldApp;
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/network_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/create_account_pilot_screen.dart';
import 'package:soqushield/screens/auth/seed_restore_screen.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

/// A preferences store that refuses every write, so the presence mark is
/// never written.
class _RefusingPrefs extends InMemorySharedPreferencesStore {
  _RefusingPrefs() : super.empty();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

Future<void> _pumpAt(WidgetTester t, String route) async {
  router.go(route);
  await t.pumpWidget(ProviderScope(
    overrides: [
      authProvider.overrideWith(() => MockAuthNotifier(AuthStatus.noAccount)),
      authServiceProvider.overrideWithValue(FakeAuthService()),
      networkStatsProvider.overrideWith((ref) => const AsyncData(
          NetworkStats(blocks: 1234, peers: 8, reachable: true))),
      chainWeatherProvider.overrideWith((ref) =>
          Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      quietDisplayPrefs,
      quietPrice,
    ],
    child: const SoquShieldApp(),
  ));
  // The wallet provider's launch load, on real time.
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
  await t.pump(const Duration(milliseconds: 600));
}

/// Tap [label] and let the provider's real work run.
Future<void> _tapAndWait(WidgetTester t, String label) async {
  await t.tap(find.text(label));
  await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 3)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 600));
}

Future<void> _unmount(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(minutes: 6));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = _RefusingPrefs();
  });

  testWidgets('a mark that cannot be written leaves the create screen on the '
      'error', (t) async {
    await _pumpAt(t, '/create-account');
    expect(find.byType(CreateAccountPilotScreen), findsOneWidget);
    await t.enterText(find.byType(TextField), 'First');
    await _tapAndWait(t, 'ACTIVATE');

    final onCreate = find.byType(CreateAccountPilotScreen).evaluate().isNotEmpty;
    final shown = find.text(kWalletNotMarked).evaluate().isNotEmpty;
    await _unmount(t);
    expect(secureStore.containsKey('soq_mnemonic_v2'), isFalse);
    expect(onCreate, isTrue, reason: 'the create screen went on');
    expect(shown, isTrue, reason: 'the error was not shown');
  });

  testWidgets('a mark that cannot be written leaves the restore screen on '
      'the error', (t) async {
    final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
        as Map<String, dynamic>;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': kat['mnemonic']};
      }
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    await _pumpAt(t, '/seed-restore');
    expect(find.byType(SeedRestoreScreen), findsOneWidget);
    await _tapAndWait(t, 'PASTE FROM CLIPBOARD');
    await t.scrollUntilVisible(find.text('RESTORE WALLET'), 200,
        scrollable: find.byType(Scrollable).first);
    await _tapAndWait(t, 'RESTORE WALLET');

    final onRestore = find.byType(SeedRestoreScreen).evaluate().isNotEmpty;
    final shown = find.text(kWalletNotMarked).evaluate().isNotEmpty;
    await _unmount(t);
    expect(secureStore.containsKey('soq_mnemonic_v2'), isFalse);
    expect(onRestore, isTrue, reason: 'the restore screen went on');
    expect(shown, isTrue, reason: 'the error was not shown');
  });
}
