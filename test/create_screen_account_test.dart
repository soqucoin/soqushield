// On a device that holds a wallet, a create the notifier refuses leaves the
// account record of that wallet as it was.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/auth/create_account_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';

import 'lite_test_support.dart';

/// The real account writes, with a device that has a screen lock and no
/// biometric sensor.
class _DeviceAuth extends AuthService {
  @override
  Future<bool> isDeviceAuthAvailable() async => true;
  @override
  Future<bool> isBiometricAvailable() async => false;
}

class _RefusingHttpClient implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      throw const SocketException('no network in tests');
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RefusingOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RefusingHttpClient();
}

void main() {
  testWidgets('a refused create leaves the account of the wallet on the '
      'device as it was', (t) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();
    addTearDown(() => HttpOverrides.global = previous);

    final phrase = (jsonDecode(
            File('test/derivation.kat.json').readAsStringSync())
        as Map<String, dynamic>)['mnemonic'] as String;
    final auth = _DeviceAuth();
    final c = ProviderContainer(
        overrides: [authServiceProvider.overrideWithValue(auth)]);
    addTearDown(c.dispose);

    // The device holds a wallet named Main.
    await t.runAsync(() async {
      c.read(walletProvider);
      for (var i = 0; i < 400 && c.read(walletProvider).isLoading; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await auth.createAccount('Main');
      await c.read(walletProvider.notifier).restoreFromMnemonic(phrase);
    });
    expect(c.read(walletProvider).hasWallet, isTrue);
    final createdBefore = await t.runAsync(
        () => const FlutterSecureStorage().read(key: 'soq_account_created'));

    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: CreateAccountPilotScreen()),
    ));
    await t.pump();
    await t.enterText(find.byType(TextField), 'Other');
    await t.ensureVisible(find.byIcon(Icons.bolt_rounded));
    await t.tap(find.byIcon(Icons.bolt_rounded));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)));
    await t.pump();

    expect(c.read(walletProvider).error, kWalletAlreadyOnDevice);
    final name = await t.runAsync(auth.getAccountName);
    final createdAfter = await t.runAsync(
        () => const FlutterSecureStorage().read(key: 'soq_account_created'));
    expect(await t.runAsync(SecureStorageService().readMnemonic), phrase);
    expect(name, 'Main',
        reason: 'the create was refused and the account name of the wallet '
            'on the device was replaced');
    expect(createdAfter, createdBefore,
        reason: 'the create was refused and the account date was replaced');

    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 2));
  });
}
