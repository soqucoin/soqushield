// The device credential before the recovery phrase of a stored wallet is
// shown.
//
// The phrase screen reads the words from storage and asks for the credential
// on the reveal tap only when the wallet state says the backup is confirmed
// (seed_backup_screen.dart, _onRevealTapped). That flag is false for a wallet
// whose backup was never confirmed, and it is false in the provider's first
// state, while the stored wallet is still loading (wallet_provider.dart,
// build and _loadExistingWallet). These tests hold a wallet in storage, tap
// the reveal panel in each of those states, and check that the words do not
// appear unless the credential was asked for. The last case does the same on
// a locked wallet, with the phrase route named by the platform as in
// launch_route_lock_test.dart.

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
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

final _phrase = '${List.filled(23, 'abandon').join(' ')} art';

final _keys = WalletKeys(
  publicKey: Uint8List(WalletKeys.pubKeySize),
  address: 'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
  derivationPath: "m/44'/21329'/0'/0/0",
  accountIndex: 0,
  createdAt: DateTime(2026, 1, 1),
);

WalletState _loaded({required bool backupConfirmed}) => WalletState(
  keys: _keys,
  network: SoqNetwork.mainnet,
  backupConfirmed: backupConfirmed,
  isInitialized: true,
);

/// A wallet notifier in a fixed state whose phrase is read from storage, as
/// the real notifier's is for the device's first wallet.
class _StoredWallet extends MockWalletNotifier {
  _StoredWallet(super.state);
  @override
  SecureStorageService openWalletStorage() => SecureStorageService();
}

/// A device credential that is asked for and never answers, so a locked
/// wallet stays locked for the whole test.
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

/// Puts the wallet of [_phrase] in storage as the device's first wallet.
Future<void> _storeWallet(
  WidgetTester t, {
  required bool backupConfirmed,
}) async {
  installSecureStorageMock();
  SharedPreferences.setMockInitialValues({});
  await t.runAsync(() async {
    final storage = SecureStorageService();
    await storage.storeWallet(
      mnemonic: _phrase,
      keys: _keys,
      network: SoqNetwork.mainnet,
    );
    if (backupConfirmed) await storage.confirmBackup();
  });
}

/// The phrase screen alone.
const _phraseScreen = MaterialApp(home: SeedBackupScreen());

/// Taps the reveal panel and returns whether the words are on screen after
/// it. With [panelExpected] false, a screen without the panel is not tapped
/// and shows no words.
Future<bool> _tapReveal(WidgetTester t, {bool panelExpected = true}) async {
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));

  expect(
    find.textContaining('abandon'),
    findsNothing,
    reason: 'the words are hidden before the tap',
  );
  final panel = find.text('Tap to reveal recovery phrase');
  if (panelExpected) expect(panel, findsOneWidget);
  if (panel.evaluate().isEmpty) return false;
  await t.tap(panel);
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  return find.textContaining('abandon').evaluate().isNotEmpty;
}

/// Drops the tree so no prompt or timer outlives the test.
Future<void> _drop(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(minutes: 6));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a wallet with a confirmed backup: the credential is asked for, '
      'then the words show', (t) async {
    await _storeWallet(t, backupConfirmed: true);
    final credential = FakeAuthService();
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(
            () => MockAuthNotifier(AuthStatus.authenticated),
          ),
          authServiceProvider.overrideWithValue(credential),
          walletProvider.overrideWith(
            () => _StoredWallet(_loaded(backupConfirmed: true)),
          ),
        ],
        child: _phraseScreen,
      ),
    );
    final shown = await _tapReveal(t);
    await _drop(t);

    expect(credential.prompts, 1);
    expect(shown, isTrue);
  });

  testWidgets('a stored wallet whose backup is not confirmed: no words '
      'without the credential', (t) async {
    await _storeWallet(t, backupConfirmed: false);
    final credential = FakeAuthService();
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(
            () => MockAuthNotifier(AuthStatus.authenticated),
          ),
          authServiceProvider.overrideWithValue(credential),
          walletProvider.overrideWith(
            () => _StoredWallet(_loaded(backupConfirmed: false)),
          ),
        ],
        child: _phraseScreen,
      ),
    );
    final shown = await _tapReveal(t);
    await _drop(t);

    expect(
      shown && credential.prompts == 0,
      isFalse,
      reason:
          'the words of a stored wallet are on screen and the '
          'credential was asked for ${credential.prompts} times',
    );
  });

  testWidgets('a wallet with a confirmed backup while its stored state is '
      'loading: no words without the credential', (t) async {
    await _storeWallet(t, backupConfirmed: true);
    // The provider is the real one. Its load reads the backup flag after the
    // phrase (_loadExistingWallet). That read is held and never answered, so
    // the wallet state is the provider's first one for the whole test.
    secureStorageReadHolds['soq_backup_confirmed_v2'] = Completer<void>();
    final credential = FakeAuthService();
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(
            () => MockAuthNotifier(AuthStatus.authenticated),
          ),
          authServiceProvider.overrideWithValue(credential),
        ],
        child: _phraseScreen,
      ),
    );
    final shown = await _tapReveal(t);
    final state = ProviderScope.containerOf(
      t.element(find.byType(SeedBackupScreen)),
    ).read(walletProvider);
    final reachedTheFlag = secureStorageCalls.contains(
      'read soq_backup_confirmed_v2',
    );
    await _drop(t);

    expect(
      reachedTheFlag,
      isTrue,
      reason: 'the load is held at the read of the backup flag',
    );
    expect(state.isLoading, isTrue);
    expect(
      shown && credential.prompts == 0,
      isFalse,
      reason:
          'the wallet state is still loading, the words of the stored '
          'wallet are on screen, and the credential was asked for '
          '${credential.prompts} times',
    );
  });

  testWidgets('a locked wallet whose backup is not confirmed, with the phrase '
      'route named by the platform: no words', (t) async {
    await _storeWallet(t, backupConfirmed: false);
    final credential = _PendingAuthService();
    router.go('/lock'); // where a lock from the background leaves the app
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(() => MockAuthNotifier(AuthStatus.locked)),
          authServiceProvider.overrideWithValue(credential),
          walletProvider.overrideWith(
            () => _StoredWallet(_loaded(backupConfirmed: false)),
          ),
          networkStatsProvider.overrideWith(
            (ref) => const AsyncData(
              NetworkStats(blocks: 1234, peers: 8, reachable: true),
            ),
          ),
          chainWeatherProvider.overrideWith(
            (ref) =>
                Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6))),
          ),
        ],
        child: const SoquShieldApp(),
      ),
    );
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(LockPilotScreen), findsOneWidget);

    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(
        const MethodCall('pushRouteInformation', <String, dynamic>{
          'location': '/seed-backup',
          'state': null,
        }),
      ),
      (_) {},
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final shown = await _tapReveal(t, panelExpected: false);
    await _drop(t);

    expect(
      shown,
      isFalse,
      reason:
          'the wallet is locked, the credential was never answered, '
          'and its recovery phrase is on screen',
    );
  });
}
