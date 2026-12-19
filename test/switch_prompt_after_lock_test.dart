// A wallet switch whose credential prompt is still up when the wallet locks
// opens nothing, and its prompt leaves no guard up.
//
// openWallet asks for the device credential itself, so no caller can skip
// it, and the wallet notifier lives for the whole run: no screen's dispose
// can lower the guard over that prompt. A return past the grace locks the
// wallet with the prompt still pending (lib/providers/session_provider.dart,
// onAppForeground). The platform keeps the prompt (stickyAuth) and shows it
// again on the return, with the words of the unlock prompt, so it can still
// answer yes after the lock. The wallet notifier and the session are the
// real ones.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_record.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/auth_service.dart';

import 'lite_test_support.dart';

/// A credential prompt that stays pending until the test answers it.
class _PendingPrompt extends FakeAuthService {
  final answer = Completer<AuthOutcome>();
  Completer<void>? screenLockCheck; // held before the prompt when set
  @override
  Future<bool> isDeviceAuthAvailable() async {
    await screenLockCheck?.future;
    return true;
  }

  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    return answer.future;
  }
}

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

const _mnemonicA =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon art';
const _mnemonicB =
    'legal winner thank year wave sausage worth useful legal winner thank '
    'year wave sausage worth useful legal will';

Future<void> _settle([int turns = 30]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _PendingPrompt prompt;
  late _RecordingAuth auth;
  late SessionNotifier session;
  late WalletNotifier wallet;
  late WalletRecord second;
  late Future<bool> switching;
  late DateTime now;

  /// A signing key in the cache, as a send leaves it.
  void cacheKey() => wallet.cacheKeypairForTest(
      Uint8List.fromList(const [1, 2, 3]),
      Uint8List.fromList(List.filled(32, 7)));

  /// The person leaves the app and comes back [away] later.
  void leaveFor(Duration away) {
    session.onAppBackground();
    now = now.add(away);
    session.onAppForeground();
  }

  /// The wallets screen's OPEN on the second wallet: the prompt is left up.
  Future<void> tapOpen() async {
    switching = wallet.openWallet(second.id);
    await _settle(5);
    expect(prompt.prompts, 1, reason: 'the switch asked for the credential');
  }

  /// The return past the grace with the switch prompt still up.
  void lockUnderPrompt() {
    leaveFor(const Duration(hours: 1));
    expect(auth.locks, 1, reason: 'the return past the grace locked');
    expect(wallet.hasCachedKeypair, isFalse,
        reason: 'the return past the grace cleared the key');
  }

  // A device with two wallets, the first one open and unlocked, with a
  // signing key in the cache.
  setUp(() async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    secureStore['soq_mnemonic_v2'] = _mnemonicA;
    secureStore['soq_address_v2'] =
        'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = 'mainnet';
    prompt = _PendingPrompt();
    auth = _RecordingAuth();
    container = ProviderContainer(overrides: [
      authServiceProvider.overrideWithValue(prompt),
      authProvider.overrideWith(() => auth),
    ]);
    container.read(walletProvider);
    for (var i = 0; i < 400; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (!container.read(walletProvider).isLoading) break;
    }
    await _settle();
    wallet = container.read(walletProvider.notifier);
    final added = await wallet.importAdditionalWallet(
        name: 'Second', mnemonic: _mnemonicB);
    expect(added, isNotNull);
    second = added!;
    session = container.read(sessionProvider.notifier);
    await _settle(5);
    await session.setTimeoutMinutes(0); // the background rule alone
    now = DateTime(2026, 12, 15, 12);
    session.clock = () => now;

    cacheKey();
  });

  tearDown(() {
    container.dispose();
    HttpOverrides.global = null;
  });

  test('control: a pause behind the switch prompt, returned within the '
      'grace, neither locks nor clears the key, and a yes then opens the '
      'wallet', () async {
    await tapOpen();
    leaveFor(const Duration(seconds: 20));
    expect(auth.locks, 0);
    expect(wallet.hasCachedKeypair, isTrue);

    prompt.answer.complete(AuthOutcome.success);
    expect(await switching, isTrue);
    expect(wallet.openWalletId, second.id);
  });

  test('control: a switch prompt answered no after the lock opens nothing '
      'and leaves no guard up', () async {
    await tapOpen();
    lockUnderPrompt();
    prompt.answer.complete(AuthOutcome.failed);
    expect(await switching, isFalse);
    expect(wallet.openWalletId, WalletRecord.primaryId);

    auth.unlock(); // the person unlocks on the lock screen
    cacheKey(); // and sends: the key is cached again
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 2);
    expect(wallet.hasCachedKeypair, isFalse);
  });

  test('a switch prompt never answered after the lock leaves no guard up',
      () async {
    await tapOpen();
    lockUnderPrompt();

    auth.unlock(); // the person unlocks on the lock screen
    cacheKey(); // and sends: the key is cached again
    // A later departure, within the grace, behind no prompt of the app's.
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 2,
        reason: 'the pending switch prompt held its guard up, so the '
            'departure read as the app\'s own UI');
    expect(wallet.hasCachedKeypair, isFalse);
  });

  test('a switch prompt answered yes after the lock opens nothing', () async {
    await tapOpen();
    lockUnderPrompt();
    prompt.answer.complete(AuthOutcome.success);
    final opened = await switching;
    await _settle();

    expect(auth.state.value, AuthStatus.locked);
    expect(opened, isFalse);
    expect(wallet.openWalletId, WalletRecord.primaryId,
        reason: 'the open wallet changed under a locked wallet');
    expect(container.read(walletProvider).error, isNull);
  });

  test('a lock that lands before the switch has asked for its credential '
      'ends it too', () async {
    prompt.screenLockCheck = Completer<void>();
    switching = wallet.openWallet(second.id);
    await _settle(5);
    expect(prompt.prompts, 0);

    await auth.lock();
    prompt.screenLockCheck!.complete();
    prompt.answer.complete(AuthOutcome.success);
    final opened = await switching;
    await _settle();

    expect(opened, isFalse);
    expect(wallet.openWalletId, WalletRecord.primaryId,
        reason: 'the open wallet changed under a locked wallet');
  });

  test('a lock that lands before the switch has asked for its credential '
      'raises no prompt and leaves no guard up', () async {
    prompt.screenLockCheck = Completer<void>();
    switching = wallet.openWallet(second.id);
    await _settle(5);

    await auth.lock();
    prompt.screenLockCheck!.complete();
    await _settle(5);
    expect(prompt.prompts, 0,
        reason: 'a switch the lock ended asked for the credential');
    expect(await switching, isFalse);

    auth.unlock(); // the person unlocks on the lock screen
    cacheKey(); // and sends: the key is cached again
    // A later departure, within the grace, behind no prompt of the app's.
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 2,
        reason: 'the ended switch raised a guard, so the departure read as '
            'the app\'s own UI');
    expect(wallet.hasCachedKeypair, isFalse);
  });

  test('a switch prompt answered yes after the lock and the unlock that '
      'followed it opens nothing', () async {
    await tapOpen();
    lockUnderPrompt();
    auth.unlock(); // the person unlocks on the lock screen
    prompt.answer.complete(AuthOutcome.success);
    final opened = await switching;
    await _settle();

    expect(opened, isFalse);
    expect(wallet.openWalletId, WalletRecord.primaryId,
        reason: 'a switch the lock ended opened its wallet later, with the '
            'wallets screen gone');
  });
}
