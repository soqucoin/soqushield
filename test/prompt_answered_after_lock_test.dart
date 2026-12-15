// A send's credential prompt answered after the wallet locked sends nothing.
//
// A return past the grace locks the wallet with the send's prompt still
// pending (lib/providers/session_provider.dart, onAppForeground), and the
// lock routes to the lock screen (lib/main.dart), which disposes the send
// screen. The platform keeps the prompt (stickyAuth), so it can still answer
// yes after the lock. That answer neither touches the disposed screen nor
// sends; on a screen still mounted under a locked wallet it sends nothing
// either.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';

/// A credential prompt that stays pending until the test answers it.
class _PendingPrompt extends FakeAuthService {
  final answer = Completer<AuthOutcome>();
  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    return answer.future;
  }
}

/// A wallet that counts the sends that reach it.
class _CountingWallet extends MockWalletNotifier {
  _CountingWallet()
      : super(WalletState(
          balance: 100000,
          blockHeight: 100,
          keys: WalletKeys(
            publicKey: Uint8List(WalletKeys.pubKeySize),
            address: _address,
            derivationPath: "m/44'/21329'/0'/0/0",
            accountIndex: 0,
            createdAt: DateTime(2026, 1, 1),
          ),
          network: SoqNetwork.mainnet,
          backupConfirmed: true,
          isInitialized: true,
        ));

  int sends = 0;

  @override
  Future<double> refreshFeeRate() async => 0.002;

  @override
  FeeQuote? quoteFee(double amount) => FeeQuote(
        amountSat: (amount * 100000000).round(),
        feePerKb: 0.002,
        inputCount: 1,
        feeSat: 1234567,
      );

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required double amount,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    sends++;
    return 'a' * 64;
  }
}

/// Opens the send screen, fills it, and taps send: the prompt is left up.
Future<ProviderContainer> _tapSend(WidgetTester tester,
    _PendingPrompt prompt, _CountingWallet wallet) async {
  SharedPreferences.setMockInitialValues({});
  final scope = ProviderScope(
    overrides: [
      authProvider
          .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
      authServiceProvider.overrideWithValue(prompt),
      sessionProvider.overrideWith(MockSessionNotifier.new),
      quietDisplayPrefs,
      quietPrice,
      walletProvider.overrideWith(() => wallet),
    ],
    child: const MaterialApp(home: SendPilotScreen()),
  );
  await tester.pumpWidget(scope);
  await tester.pump();
  await tester.enterText(find.byType(TextField).at(1), _address);
  await tester.enterText(find.byType(TextField).at(0), '1');
  await tester.pump();
  final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
  await tester.ensureVisible(send);
  await tester.pump();
  await tester.tap(send);
  await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)));
  await tester.pump();
  return ProviderScope.containerOf(
      tester.element(find.byType(SendPilotScreen)));
}

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  testWidgets('control: a prompt answered yes on an unlocked wallet sends',
      (tester) async {
    final prompt = _PendingPrompt();
    final wallet = _CountingWallet();
    await _tapSend(tester, prompt, wallet);
    expect(prompt.prompts, 1, reason: 'the send asked for the credential');

    prompt.answer.complete(AuthOutcome.success);
    await _settle(tester);
    expect(wallet.sends, 1);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a prompt answered yes after the lock left the send screen '
      'sends nothing and throws nothing', (tester) async {
    final prompt = _PendingPrompt();
    final wallet = _CountingWallet();
    await _tapSend(tester, prompt, wallet);
    expect(prompt.prompts, 1);

    // The lock routes to the lock screen: the send screen is disposed.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    prompt.answer.complete(AuthOutcome.success);
    await _settle(tester);

    expect(tester.takeException(), isNull);
    expect(wallet.sends, 0);
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a prompt answered yes under a locked wallet sends nothing',
      (tester) async {
    final prompt = _PendingPrompt();
    final wallet = _CountingWallet();
    final container = await _tapSend(tester, prompt, wallet);
    expect(prompt.prompts, 1);

    // The wallet locks with the send screen still mounted under it.
    await container.read(authProvider.notifier).lock();
    prompt.answer.complete(AuthOutcome.success);
    await _settle(tester);

    expect(wallet.sends, 0);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a send screen gone with its prompt never answered leaves no '
      'guard up', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prompt = _PendingPrompt();
    final wallet = _CountingWallet();
    final show = ValueNotifier(true);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(prompt),
        quietDisplayPrefs,
        quietPrice,
        walletProvider.overrideWith(() => wallet),
      ],
      child: MaterialApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: show,
          builder: (context, on, child) =>
              on ? const SendPilotScreen() : const SizedBox.shrink(),
        ),
      ),
    ));
    await tester.pump();
    final container = ProviderScope.containerOf(
        tester.element(find.byType(SendPilotScreen)));
    final session = container.read(sessionProvider.notifier);
    await session.setTimeoutMinutes(0); // the background rule alone
    await tester.pump();

    await tester.enterText(find.byType(TextField).at(1), _address);
    await tester.enterText(find.byType(TextField).at(0), '1');
    await tester.pump();
    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    expect(prompt.prompts, 1);

    // The lock routes away; the prompt never answers.
    show.value = false;
    await tester.pump();

    // A later departure, within the grace, behind no prompt of the app's.
    session.onAppBackground();
    session.onAppForeground();
    expect(container.read(authProvider).value, AuthStatus.locked,
        reason: 'the gone screen left its prompt guard up, so the departure '
            'read as the app\'s own UI');
    expect(wallet.sends, 0);
  });
}
