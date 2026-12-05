// Shared fakes for the lite-build tests: an in-memory secure storage behind the
// plugin's method channel, a device-auth service that always succeeds, and
// provider mocks that arm no timers.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:hashlib/hashlib.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/models/fiat_currency.dart';
import 'package:soqushield/providers/display_prefs_provider.dart';
import 'package:soqushield/providers/price_provider.dart';
import 'package:soqushield/services/price_service.dart';

/// The backing map of the mocked secure storage. Reset by [installSecureStorageMock].
final Map<String, String> secureStore = {};

/// Every call the mocked secure storage received, as `method key`.
final List<String> secureStorageCalls = [];

/// A write to one of these keys waits on its completer before it lands, so a
/// test can switch the network or wipe the wallet while a write is in flight.
final Map<String, Completer<void>> secureStorageWriteHolds = {};

/// A read of one of these keys waits on its completer before it answers, so
/// a test can act while a read is in flight (a partition moving, a stored
/// preference still loading).
final Map<String, Completer<void>> secureStorageReadHolds = {};

/// The next read of one of these keys fails with a platform error (the key
/// is removed from the set as it fires), as a keystore read sometimes does.
final Set<String> secureStorageReadFailures = {};

/// A key here lets that many reads through, then fails the next one once:
/// for an operation whose SECOND read of a key is the one that fails.
final Map<String, int> secureStorageReadFailuresAfter = {};

/// The next write to one of these keys is refused with a platform error (the
/// key is removed from the set as it fires), so a test can fail a storage
/// write once, mid-operation.
final Set<String> secureStorageWriteFailures = {};

/// The next delete of one of these keys is refused with a platform error
/// (the key is removed from the set as it fires).
final Set<String> secureStorageDeleteFailures = {};

/// Route the flutter_secure_storage channel to [secureStore].
void installSecureStorageMock() {
  secureStore.clear();
  secureStorageCalls.clear();
  secureStorageWriteHolds.clear();
  secureStorageReadHolds.clear();
  secureStorageReadFailures.clear();
  secureStorageReadFailuresAfter.clear();
  secureStorageWriteFailures.clear();
  secureStorageDeleteFailures.clear();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
    (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
      secureStorageCalls.add('${call.method} ${args['key'] ?? ''}'.trim());
      switch (call.method) {
        case 'read':
          final readHold = secureStorageReadHolds[args['key'] as String];
          if (readHold != null) await readHold.future;
          if (secureStorageReadFailures.remove(args['key'] as String)) {
            throw PlatformException(code: 'test', message: 'read refused');
          }
          final after = secureStorageReadFailuresAfter[args['key'] as String];
          if (after != null) {
            if (after == 0) {
              secureStorageReadFailuresAfter.remove(args['key'] as String);
              throw PlatformException(code: 'test', message: 'read refused');
            }
            secureStorageReadFailuresAfter[args['key'] as String] = after - 1;
          }
          return secureStore[args['key'] as String];
        case 'write':
          if (secureStorageWriteFailures.remove(args['key'] as String)) {
            throw PlatformException(code: 'test', message: 'write refused');
          }
          final hold = secureStorageWriteHolds[args['key'] as String];
          if (hold != null) await hold.future;
          secureStore[args['key'] as String] = args['value'] as String;
          return null;
        case 'delete':
          if (secureStorageDeleteFailures.remove(args['key'] as String)) {
            throw PlatformException(code: 'test', message: 'delete refused');
          }
          secureStore.remove(args['key'] as String);
          return null;
        case 'deleteAll':
          secureStore.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(secureStore);
        case 'containsKey':
          return secureStore.containsKey(args['key'] as String);
      }
      return null;
    },
  );
}

/// Device auth that reports an enrolled screen lock and succeeds every time.
/// [prompts] counts the credential requests, so a test can assert a path
/// refused before asking for one.
class FakeAuthService extends AuthService {
  int prompts = 0;
  @override
  Future<bool> hasAccount() async => true;
  @override
  Future<void> createAccount(String name) async {}
  @override
  Future<String?> getAccountName() async => 'Test';
  @override
  Future<bool> isBiometricAvailable() async => false;
  @override
  Future<bool> isDeviceAuthAvailable() async => true;
  @override
  Future<void> cancelAuthentication() async {}
  @override
  Future<bool> isBiometricEnabled() async => false;
  @override
  Future<void> setBiometricEnabled(bool enabled) async {}
  /// The screens ask through [authenticate], which reports HOW the attempt
  /// ended, so that is what a fake must answer.
  @override
  Future<AuthOutcome> authenticate() async {
    prompts++;
    return AuthOutcome.success;
  }

  @override
  Future<bool> authenticateWithBiometrics() async =>
      (await authenticate()) == AuthOutcome.success;
  @override
  Future<void> clearAccount() async {}
}

class MockAuthNotifier extends AsyncNotifier<AuthStatus> implements AuthNotifier {
  final AuthStatus _status;
  MockAuthNotifier(this._status);
  @override
  Future<AuthStatus> build() async => _status;
  @override
  void unlock() => state = const AsyncData(AuthStatus.authenticated);
  @override
  Future<void> onAccountCreated() async =>
      state = const AsyncData(AuthStatus.authenticated);
  @override
  Future<void> lock() async => state = const AsyncData(AuthStatus.locked);
  @override
  Future<void> refresh() async => state = AsyncData(_status);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A session that never locks and arms no inactivity timer.
class MockSessionNotifier extends Notifier<SessionConfig> implements SessionNotifier {
  @override
  SessionConfig build() => const SessionConfig();
  @override
  bool get isInLockout => false;
  @override
  bool get isLockedOut => false;
  @override
  Duration get remainingLockout => Duration.zero;
  @override
  void recordActivity() {}
  @override
  void pauseForTransaction() {}
  @override
  void resumeAfterTransaction() {}
  @override
  void onAppBackground() {}
  @override
  void onAppForeground() {}
  @override
  Future<void> recordFailedAttempt() async {}
  @override
  Future<void> resetFailedAttempts() async {}
  @override
  Future<void> setTimeoutMinutes(int minutes) async =>
      state = state.copyWith(timeoutMinutes: minutes);
  @override
  Future<void> setLockOnBackground(bool enabled) async =>
      state = state.copyWith(lockOnBackground: enabled);
  @override
  Future<T> whileSystemUi<T>(Future<T> Function() action) => action();
  @override
  SystemUiGuard raiseSystemUi() => SystemUiGuard.noop();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class MockWalletNotifier extends Notifier<WalletState> implements WalletNotifier {
  final WalletState _state;
  MockWalletNotifier(this._state);

  /// A state built with an unconfirmed phrase stands for a wallet just
  /// created: the first phrase display takes the phrase, and a lock before
  /// it revokes it, as [WalletNotifier.takeCreatedPhrase] does.
  bool _createdTaken = false;
  @override
  SeedPhrase? takeCreatedPhrase() {
    if (_createdTaken || state.backupConfirmed) return null;
    _createdTaken = true;
    return state.seedPhrase;
  }

  @override
  WalletState build() {
    ref.listen(authProvider, (_, next) {
      if (next.value == AuthStatus.locked) _createdTaken = true;
    });
    return _state;
  }
  @override
  Future<void> refreshBalance() async {}
  @override
  Future<void> syncActivity() async {}
  @override
  Future<void> confirmBackup() async {}
  @override
  void clearKeyCache() {}
  @override
  Future<void> setNetwork(network) async => state = state.copyWith(network: network);
  /// The rate and the quote the send screen takes before it sends: the
  /// relay floor, and the 0.005 SOQ figure the screen has always shown in
  /// these tests, so the gate tests keep their arithmetic.
  @override
  Future<double> refreshFeeRate() async =>
      TxBuilder.minRelayFeeSatPerKb / 100000000;
  @override
  FeeQuote? quoteFee(double amount) => FeeQuote(
        amountSat: (amount * 100000000).round(),
        feePerKb: TxBuilder.minRelayFeeSatPerKb / 100000000,
        inputCount: 2,
        feeSat: 500000,
      );
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Display preferences held fixed, touching no storage and no platform
/// channel. The real notifier reads secure storage and then tells the native
/// side about the capture rule, which a widget test must not do.
final quietDisplayPrefs = displayPrefsProvider
    .overrideWith(() => FixedDisplayPrefs(const DisplayPrefs(loaded: true)));

class FixedDisplayPrefs extends Notifier<DisplayPrefs>
    implements DisplayPrefsNotifier {
  FixedDisplayPrefs(this._prefs);
  final DisplayPrefs _prefs;
  @override
  DisplayPrefs build() => _prefs;
  @override
  Future<void> setHideBalances(bool hide) async =>
      state = state.copyWith(hideBalances: hide);
  @override
  Future<void> toggleHideBalances() => setHideBalances(!state.hideBalances);
  @override
  Future<void> setShowFiat(bool show) async =>
      state = state.copyWith(showFiat: show);
  @override
  Future<void> setCurrency(FiatCurrency currency) async =>
      state = state.copyWith(currency: currency);
  @override
  Future<bool> setAllowScreenCapture(bool allow) async {
    state = state.copyWith(allowScreenCapture: allow);
    return true;
  }

  @override
  Future<void> resetToDefaults() async =>
      state = const DisplayPrefs(loaded: true);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// No rate at all: the screens read exactly as they do with the money line
/// off. Every widget test that is not ABOUT the money figure uses this, so a
/// stray poll cannot leave a pending timer behind.
final quietPrice = soqPriceProvider.overrideWith(
    (ref) => Stream.value(SoqPrice.unavailable(DateTime.now())));

/// The parent transactions a test gateway serves to `getrawtransaction`.
///
/// The builder signs a coin only after reading its value from the coin's
/// parent transaction, checked against the coin's txid. A test coin is
/// therefore an output of a parent made here: [pay] serializes a version 2
/// transaction paying the value to the script at output 0 and returns its
/// txid, the hash of those bytes.
class TestParents {
  final Map<String, String> _raw = {};
  int _seed = 0;

  /// A new parent paying [valueSat] to [spkHex] at output 0; its txid.
  String pay(int valueSat, String spkHex) {
    final n = ++_seed;
    final spk = hex.decode(spkHex);
    Uint8List le(int v, int bytes) => Uint8List.sublistView(
        ByteData(8)..setInt64(0, v, Endian.little), 0, bytes);
    final b = BytesBuilder()
      ..add(le(2, 4))
      ..add([1])
      ..add(le(n, 8))
      ..add(Uint8List(24))
      ..add(le(0, 4))
      ..add([0])
      ..add(le(0xFFFFFFFF, 4))
      ..add([1])
      ..add(le(valueSat, 8))
      ..add([spk.length, ...spk])
      ..add(le(0, 4));
    final raw = b.toBytes();
    final txid = hex.encode(
        sha256.convert(sha256.convert(raw).bytes).bytes.reversed.toList());
    _raw[txid] = hex.encode(raw);
    return txid;
  }

  /// The JSON-RPC answer to `getrawtransaction` with [params].
  Map<String, dynamic> answer(List<dynamic> params) {
    final raw = _raw[params.first as String];
    return raw == null
        ? {
            'result': null,
            'error': {
              'code': -5,
              'message': 'No such mempool or blockchain transaction'
            }
          }
        : {'result': raw, 'error': null};
  }
}

/// A test gateway's answer to [req], a JSON-RPC call or a batch of calls, as
/// the public routes serve them: [one] answers a call, given its body, and a
/// batch is answered call by call, each answer carrying its call's id.
Future<http.Response> answerRpc(http.Request req,
    Future<http.Response> Function(Map<String, dynamic> call) one) async {
  final body = json.decode(req.body);
  if (body is! List) return one(body as Map<String, dynamic>);
  return http.Response(
      json.encode([
        for (final call in body.cast<Map<String, dynamic>>())
          {
            ...json.decode((await one(call)).body) as Map<String, dynamic>,
            'id': call['id'],
          }
      ]),
      200);
}

/// A test gateway that answers JSON-RPC calls and batches with [one].
http.Client rpcMock(
        Future<http.Response> Function(Map<String, dynamic> call) one) =>
    MockClient((req) => answerRpc(req, one));
