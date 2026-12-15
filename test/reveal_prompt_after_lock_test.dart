// The phrase reveal's credential prompt answered after the wallet locked
// reveals nothing, and one that never answers leaves no guard up.
//
// A return past the grace locks the wallet with the reveal's prompt still
// pending (lib/providers/session_provider.dart, onAppForeground), and the
// lock routes to the lock screen (lib/main.dart), which disposes the phrase
// screen. The platform keeps the prompt (stickyAuth), so it can still answer
// yes after the lock. That answer neither shows the words nor touches the
// disposed screen, and a screen still on its way out under a locked wallet
// shows nothing either. The session is the real one.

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
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/weather_provider.dart';
import 'package:soqushield/router.dart';
import 'package:soqushield/screens/auth/lock_pilot_screen.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/weather_service.dart';

import 'lite_test_support.dart';

const _reveal = 'Tap to reveal recovery phrase';

/// The device credential as the Android plugin runs it (local_auth_android):
/// one request at a time, kept across a pause and shown again on the return
/// until the person answers it. A second request while one is in progress is
/// refused at once, which [AuthService.authenticate] reports as
/// [AuthOutcome.unavailable]; a stop drops the request without an answer.
class _Credential extends FakeAuthService {
  Completer<AuthOutcome>? _inProgress;
  int refused = 0;
  int stops = 0;

  bool get pending => _inProgress != null;

  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    if (_inProgress != null) {
      refused++;
      return Future.value(AuthOutcome.unavailable);
    }
    final request = Completer<AuthOutcome>();
    _inProgress = request;
    return request.future;
  }

  /// The person answers the request on screen.
  void answer(AuthOutcome outcome) {
    final request = _inProgress!;
    _inProgress = null;
    request.complete(outcome);
  }

  @override
  Future<void> cancelAuthentication() async {
    stops++;
    _inProgress = null;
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

/// A backed-up wallet whose phrase is read from storage, with its key-cache
/// clears counted.
class _CountingWallet extends MockWalletNotifier {
  int clears = 0;
  _CountingWallet()
      : super(WalletState(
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
        ));
  @override
  void clearKeyCache() => clears++;
  @override
  SecureStorageService openWalletStorage() => SecureStorageService();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Credential credential;
  late _RecordingAuth auth;
  late _CountingWallet wallet;
  late SessionNotifier session;
  late DateTime now;
  var haptics = 0;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    secureStore['soq_mnemonic_v2'] = List.filled(24, 'abandon').join(' ');
    credential = _Credential();
    auth = _RecordingAuth();
    wallet = _CountingWallet();
    now = DateTime(2026, 12, 15, 12);
    haptics = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') haptics++;
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  });

  /// Pumps [child] over this test's doubles and the real session, with the
  /// stored phrase loaded.
  Future<void> open(WidgetTester t, Widget child) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider.overrideWith(() => auth),
        authServiceProvider.overrideWithValue(credential),
        walletProvider.overrideWith(() => wallet),
        networkStatsProvider.overrideWith((ref) => const AsyncData(
            NetworkStats(blocks: 1234, peers: 8, reachable: true))),
        chainWeatherProvider.overrideWith((ref) =>
            Stream.value(ChainWeather.unreachable(DateTime(2026, 10, 6)))),
      ],
      child: child,
    ));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    session = ProviderScope.containerOf(
            t.element(find.byType(SeedBackupScreen)))
        .read(sessionProvider.notifier);
    // The background rule alone: no inactivity timer.
    await t.runAsync(() => session.setTimeoutMinutes(0));
    session.clock = () => now;
  }

  /// Opens the phrase screen under [show] and taps the reveal: the prompt is
  /// left up.
  Future<ValueNotifier<bool>> tapReveal(WidgetTester t) async {
    final show = ValueNotifier(true);
    await open(
        t,
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: show,
            builder: (context, on, child) =>
                on ? const SeedBackupScreen() : const SizedBox.shrink(),
          ),
        ));
    await t.tap(find.text(_reveal));
    await t.pump();
    expect(credential.prompts, 1, reason: 'the reveal asked for the credential');
    return show;
  }

  /// Opens the app on the phrase screen and taps the reveal: the prompt is
  /// left up.
  Future<void> tapRevealInApp(WidgetTester t) async {
    router.go('/seed-backup');
    await open(t, const SoquShieldApp());
    await t.tap(find.text(_reveal));
    await t.pump();
    expect(credential.prompts, 1, reason: 'the reveal asked for the credential');
  }

  /// The person leaves the app and comes back [away] later.
  void leaveFor(Duration away) {
    session.onAppBackground();
    now = now.add(away);
    session.onAppForeground();
  }

  Future<void> settle(WidgetTester t) async {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
  }

  Future<void> frames(WidgetTester t, int n) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Drops the tree so no prompt or timer outlives the test.
  Future<void> drop(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(minutes: 6));
  }

  testWidgets('control: a reveal prompt answered yes on an unlocked wallet '
      'shows the words', (t) async {
    await tapReveal(t);
    expect(find.textContaining('abandon'), findsNothing);

    credential.answer(AuthOutcome.success);
    await settle(t);
    expect(find.textContaining('abandon'), findsWidgets);
    expect(haptics, 1);
    await drop(t);
  });

  testWidgets('a reveal prompt answered yes after the lock left the phrase '
      'screen shows nothing, does nothing and throws nothing', (t) async {
    final show = await tapReveal(t);

    show.value = false; // the lock routes away: the phrase screen goes
    await t.pump();
    credential.answer(AuthOutcome.success);
    await settle(t);

    expect(t.takeException(), isNull);
    expect(find.textContaining('abandon'), findsNothing);
    expect(haptics, 0, reason: 'the gone screen answered the yes with a haptic tap');
    await drop(t);
  });

  testWidgets('a reveal prompt answered yes under a locked wallet shows no '
      'words', (t) async {
    await tapReveal(t);

    // The wallet locks with the phrase screen still mounted under it.
    await auth.lock();
    await t.pump();
    credential.answer(AuthOutcome.success);
    await settle(t);

    expect(find.textContaining('abandon'), findsNothing,
        reason: 'the words were revealed under a locked wallet');
    expect(haptics, 0);
    await drop(t);
  });

  testWidgets('in the app, a yes that comes as the lock routes the phrase '
      'screen away draws no words', (t) async {
    await tapRevealInApp(t);

    leaveFor(const Duration(hours: 1));
    expect(auth.locks, 1, reason: 'the return past the grace locks');
    // The yes arrives before a frame has been drawn after the lock.
    credential.answer(AuthOutcome.success);
    var wordsDrawn = false;
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
      wordsDrawn |= find.textContaining('abandon').evaluate().isNotEmpty;
    }

    expect(t.takeException(), isNull);
    expect(find.byType(SeedBackupScreen), findsNothing);
    expect(find.byType(LockPilotScreen), findsOneWidget);
    expect(wordsDrawn, isFalse,
        reason: 'the words were drawn while the phrase screen left');
    await drop(t);
  });

  testWidgets('control: a phrase screen gone with its reveal prompt answered '
      'no leaves no guard up', (t) async {
    final show = await tapReveal(t);

    show.value = false;
    await t.pump();
    credential.answer(AuthOutcome.failed);
    await settle(t);

    // A later departure, within the grace, behind no prompt of the app's.
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 1);
    expect(wallet.clears, 1);
    await drop(t);
  });

  testWidgets('a phrase screen gone with its reveal prompt never answered '
      'leaves no guard up', (t) async {
    final show = await tapReveal(t);

    // The lock routes away; the prompt never answers.
    show.value = false;
    await t.pump();

    // A later departure, within the grace, behind no prompt of the app's.
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 1,
        reason: 'the gone screen left its prompt guard up, so the departure '
            'read as the app\'s own UI');
    expect(wallet.clears, 1);
    await drop(t);
  });

  testWidgets('control, on the request rule of Android\'s plugin: the lock '
      'screen cannot drop a reveal request still pending after the lock, a '
      'yes to it shows no words, and the unlock that follows leaves no guard '
      'up', (t) async {
    await tapRevealInApp(t);

    leaveFor(const Duration(hours: 1));
    expect(auth.locks, 1, reason: 'the return past the grace locks');
    expect(wallet.clears, 1);

    // The lock screen comes in and asks after its settle: refused at once,
    // because the reveal's request is still the one in progress.
    await frames(t, 15);
    expect(find.byType(LockPilotScreen), findsOneWidget);
    expect(find.byType(SeedBackupScreen), findsNothing);
    expect(credential.refused, 1);
    expect(find.text('CHECK PAUSED'), findsOneWidget);

    // Try again is refused the same way. Nothing stops the pending request,
    // and the one control that would (the tap to unlock) never shows.
    await t.tap(find.text('TRY AGAIN'));
    await frames(t, 50); // 5 s, past the lock screen's 4 s slow mark
    expect(find.byKey(const Key('lock-retry')), findsNothing);
    expect(credential.refused, 2);
    expect(credential.stops, 0);
    expect(credential.pending, isTrue);

    // The person answers the reveal's request, shown again on the return.
    credential.answer(AuthOutcome.success);
    await frames(t, 3);
    expect(find.textContaining('abandon'), findsNothing);
    expect(auth.state.value, AuthStatus.locked);

    // Try again now starts the lock screen's own request; the person passes.
    await t.tap(find.text('TRY AGAIN'));
    await frames(t, 3);
    credential.answer(AuthOutcome.success);
    await frames(t, 10);
    expect(auth.state.value, AuthStatus.authenticated);

    // A later departure, within the grace, behind no prompt of the app's.
    leaveFor(const Duration(seconds: 10));
    expect(auth.locks, 2);
    expect(wallet.clears, 2);
    await drop(t);
  });
}
