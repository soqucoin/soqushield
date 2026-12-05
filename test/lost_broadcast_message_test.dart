// What the send screen says about a send whose broadcast got no reply.
//
// A record the wallet cannot settle yet, or cannot read, says what the
// wallet is doing about it.

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:soqushield/models/pending_broadcast.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _koinu = 100000000;

Future<void> _tapSend(WidgetTester tester, MockWalletNotifier wallet) async {
  SharedPreferences.setMockInitialValues({});
  await tester.pumpWidget(ProviderScope(
    overrides: [
      authProvider
          .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
      authServiceProvider.overrideWithValue(FakeAuthService()),
      sessionProvider.overrideWith(MockSessionNotifier.new),
      quietDisplayPrefs,
      quietPrice,
      walletProvider.overrideWith(() => wallet),
    ],
    child: const MaterialApp(home: SendPilotScreen()),
  ));
  await tester.pump();
  await tester.enterText(find.byType(TextField).at(1), _address);
  await tester.enterText(find.byType(TextField).at(0), '1');
  await tester.pump();

  final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
  await tester.ensureVisible(send);
  await tester.pump();
  await tester.tap(send);
  await tester.runAsync(() => Future<void>.delayed(
      const Duration(milliseconds: 300)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _leave(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
  await tester.pump(const Duration(minutes: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  testWidgets('an earlier send not yet settled says when it is ruled out',
      (tester) async {
    await _tapSend(
        tester,
        _ThrowingWallet(BroadcastUnsettledException(
            PendingBroadcast(
              hex: 'aa',
              txid: 'b' * 64,
              toAddress: _address,
              amountSat: _koinu,
              createdAt: DateTime(2026, 12, 3),
            ),
            'Missing inputs')));

    expect(
        find.text('The send you tried before is neither confirmed nor ruled '
            'out yet, and no new send goes out until it is. It is ruled out '
            'once another transaction spending its coins is 288 blocks deep, '
            'about five hours. Check Activity.'),
        findsOneWidget);
    await _leave(tester);
  });

  testWidgets('a record of the last send that cannot be decoded says what '
      'stops the send', (tester) async {
    await _tapSend(
        tester,
        _ThrowingWallet(const SendJournalException(
            'the record of the last send could not be decoded: '
            'FormatException')));

    expect(
        find.text('The record of your last send could not be read, so the '
            'wallet cannot tell whether it went through, and no send goes '
            'out. Check Activity. Restoring the wallet from its recovery '
            'phrase clears the record.'),
        findsOneWidget);
    await _leave(tester);
  });
}

WalletState _state() => WalletState(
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
    );

/// A wallet whose sends throw [error].
class _ThrowingWallet extends MockWalletNotifier {
  _ThrowingWallet(this.error) : super(_state());

  final Object error;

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
  }) async =>
      throw error;
}
