// A return to the app after longer than the grace clears the cached key and
// locks the wallet, whether or not one of the app's own prompts is still up.
//
// The session rule (lib/providers/session_provider.dart, onAppBackground and
// onAppForeground): a pause behind the app's own prompt or share sheet is
// matched to its resume without a lock when the resume comes within
// systemUiGrace; past the grace the resume clears the key and locks.
//
// Every credential check asks with stickyAuth (lib/services/auth_service.dart),
// so the platform keeps the request pending while the app is away and shows
// it again on the return. A share sheet left up stays up the same way. These
// cases hold the prompt pending across the pause, as the platform does.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';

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

/// An unlocked wallet whose locks are counted.
class _RecordingAuth extends MockAuthNotifier {
  int locks = 0;
  _RecordingAuth() : super(AuthStatus.authenticated);
  @override
  Future<void> lock() async {
    locks++;
    state = const AsyncData(AuthStatus.locked);
  }
}

/// A wallet whose key-cache clears are counted.
class _CountingWallet extends MockWalletNotifier {
  int clears = 0;
  _CountingWallet() : super(_wallet());
  @override
  void clearKeyCache() => clears++;
}

Future<void> _microtasks() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _RecordingAuth auth;
  late _CountingWallet wallet;
  late SessionNotifier session;
  late DateTime now;

  setUp(() async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    auth = _RecordingAuth();
    wallet = _CountingWallet();
    container = ProviderContainer(overrides: [
      authProvider.overrideWith(() => auth),
      walletProvider.overrideWith(() => wallet),
    ]);
    session = container.read(sessionProvider.notifier);
    await _microtasks(); // the stored config loads
    await session.setTimeoutMinutes(0); // the background rule alone
    now = DateTime(2026, 12, 2, 12);
    session.clock = () => now;
  });
  tearDown(() => container.dispose());

  test('control: a return within the grace behind a pending prompt locks '
      'nothing', () async {
    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);
    session.onAppBackground();
    now = now.add(const Duration(seconds: 20));
    session.onAppForeground();
    prompt.complete(true);
    await run;
    expect(auth.locks, 0);
    expect(wallet.clears, 0);
  });

  test('a return an hour later with the prompt still pending locks the wallet',
      () async {
    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);

    session.onAppBackground(); // the app is left with the prompt up
    now = now.add(const Duration(hours: 1));
    session.onAppForeground(); // the return; the platform shows the prompt again

    expect(auth.locks, 1,
        reason: 'the app was away for an hour, past the one-minute grace');

    prompt.complete(false); // the prompt is dismissed without the credential
    await run;
    expect(auth.state.value, AuthStatus.locked,
        reason: 'dismissing the prompt leaves the wallet open');
  });

  test('a return an hour later with the prompt still pending clears the '
      'cached key', () async {
    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);

    session.onAppBackground();
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    prompt.complete(false);
    await run;

    expect(wallet.clears, 1,
        reason: 'the pause behind the prompt skipped the clear, and the '
            'return past the grace did not make it');
  });

  test('a later departure and return still lock, the prompt once dismissed',
      () async {
    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);
    session.onAppBackground();
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    prompt.complete(false);
    await run;
    expect(auth.locks, 1);

    auth.unlock(); // the person unlocks on the lock screen
    session.onAppBackground();
    session.onAppForeground();
    expect(auth.locks, 2,
        reason: 'the dismissed prompt left no guard up, so the departure '
            'locks');
  });

  test('a departure behind a prompt after a plain departure still clears '
      'the key', () async {
    session.onAppBackground(); // no prompt up: the pause clears the key
    session.onAppForeground();
    expect(wallet.clears, 1);
    expect(auth.locks, 1);
    auth.unlock();

    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);
    session.onAppBackground(); // behind the prompt: no clear at the pause
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    prompt.complete(false);
    await run;

    expect(wallet.clears, 2,
        reason: 'the first departure\'s record of its clear was not kept '
            'for this one');
    expect(auth.locks, 2);
  });

  test('a wipe between a pause and the next departure keeps no record of '
      'the pause\'s clear', () async {
    session.onAppBackground(); // the pause clears the key; no resume follows
    expect(wallet.clears, 1);
    session.resetToDefaults(); // the wipe

    final prompt = Completer<bool>();
    final run = session.whileSystemUi(() => prompt.future);
    session.onAppBackground(); // behind the prompt: no clear at the pause
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    prompt.complete(false);
    await run;

    expect(wallet.clears, 2,
        reason: 'the record from before the wipe skipped the clear');
  });
}
