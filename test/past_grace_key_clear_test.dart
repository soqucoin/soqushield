// A return past the grace clears the cached key on the two paths where the
// pause behind the app's own UI left it in place: a guard raised again while
// the app was away, and a send whose prompt the app was left behind.
//
// The session rule (lib/providers/session_provider.dart, onAppBackground,
// onAppForeground and resumeAfterTransaction). test/pending_prompt_lock_test.dart
// covers the single pending prompt.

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

class _RecordingAuth extends MockAuthNotifier {
  int locks = 0;
  _RecordingAuth() : super(AuthStatus.authenticated);
  @override
  Future<void> lock() async {
    locks++;
    state = const AsyncData(AuthStatus.locked);
  }
}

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
    await _microtasks();
    await session.setTimeoutMinutes(0);
    now = DateTime(2026, 12, 14, 12);
    session.clock = () => now;
  });
  tearDown(() => container.dispose());

  test('a guard raised again while the app is away still clears the key on '
      'a return past the grace', () {
    final first = session.raiseSystemUi();
    session.onAppBackground(); // left behind the first prompt
    final second = session.raiseSystemUi(); // a second prompt while away
    first.release();
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    second.release();

    expect(auth.locks, 1);
    expect(wallet.clears, 1,
        reason: 'neither the pause nor the return cleared the key');
  });

  test('a send left behind its prompt past the grace clears the key when it '
      'ends', () {
    session.pauseForTransaction();
    final prompt = session.raiseSystemUi();
    session.onAppBackground();
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    expect(auth.locks, 0, reason: 'a send is never interrupted by a lock');

    prompt.release();
    session.resumeAfterTransaction();
    expect(auth.locks, 1);
    expect(wallet.clears, 1,
        reason: 'the send ended locked with the key still cached');
  });

  test('a plain departure clears the key once', () {
    session.onAppBackground();
    now = now.add(const Duration(hours: 1));
    session.onAppForeground();
    expect(auth.locks, 1);
    expect(wallet.clears, 1);
  });
}
