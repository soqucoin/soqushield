// Two onboarding writes in flight at once store one wallet, not two.
//
// Both screens let a second tap through before their busy flags are set,
// and either call alone used to find no wallet. They are queued with every
// other wallet operation, and the check for a wallet on the device runs
// inside the queue, so the second finds the first and writes nothing.

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/secure_storage_service.dart';

import 'lite_test_support.dart';

final _a = '${List.filled(23, 'abandon').join(' ')} art';
final _b = '${List.filled(23, 'zoo').join(' ')} vote';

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

Future<void> _settle([int turns = 40]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

/// A container on a device with no wallet, its provider loaded.
Future<ProviderContainer> _emptyDevice() async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpOverrides? previous;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();
  });

  tearDown(() => HttpOverrides.global = previous);

  test('two restores at once store the first phrase and refuse the second',
      () async {
    final c = await _emptyDevice();
    addTearDown(c.dispose);
    final n = c.read(walletProvider.notifier);

    await Future.wait([n.restoreFromMnemonic(_a), n.restoreFromMnemonic(_b)]);
    await _settle();

    expect(await SecureStorageService().readMnemonic(), _a);
    expect(c.read(walletProvider).error, kWalletAlreadyOnDevice);
  });

  test('a create during a restore stores nothing', () async {
    final c = await _emptyDevice();
    addTearDown(c.dispose);
    final n = c.read(walletProvider.notifier);

    await Future.wait([n.restoreFromMnemonic(_a), n.createWallet('Second')]);
    await _settle();

    expect(await SecureStorageService().readMnemonic(), _a);
    expect(c.read(walletProvider).error, kWalletAlreadyOnDevice);
  });

  test('a storage read that fails during the check is reported in the state',
      () async {
    final c = await _emptyDevice();
    addTearDown(c.dispose);
    secureStorageReadFailures.add('soq_mnemonic_v2');

    await c.read(walletProvider.notifier).restoreFromMnemonic(_a);

    expect(c.read(walletProvider).error, isNotNull);
    expect(c.read(walletProvider).isLoading, isFalse);
  });
}
