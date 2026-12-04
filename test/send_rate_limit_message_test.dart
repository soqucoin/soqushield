// A send the gateway refuses with 429 (too many requests from this address)
// is told apart on the send screen from a send that failed for no known
// reason: nothing was sent, and the same send works after a wait.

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
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  // -429: the Worker's JSON refusal. 429: a refusal with no JSON body.
  for (final code in [-429, 429]) {
    testWidgets('a send refused with $code has its own message', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authProvider
              .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
          authServiceProvider.overrideWithValue(FakeAuthService()),
          sessionProvider.overrideWith(MockSessionNotifier.new),
          quietDisplayPrefs,
          quietPrice,
          walletProvider.overrideWith(() => _RefusedWallet(code)),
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
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('TRANSACTION FAILED'), findsOneWidget);
      expect(
          find.text('Too many requests to the server from this network address. '
              'Nothing was sent. Wait a minute and try again.'),
          findsOneWidget);

      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump(const Duration(minutes: 1));
    });
  }
}

/// A wallet whose sends the gateway refuses with [code].
class _RefusedWallet extends MockWalletNotifier {
  _RefusedWallet(this.code)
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

  final int code;

  @override
  Future<double> refreshFeeRate() async => 0.002;

  @override
  FeeQuote? quoteFee(double amount) => FeeQuote(
        amountSat: (amount * 100000000).round(),
        feePerKb: 0.002,
        inputCount: 3,
        feeSat: 1234567,
      );

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required double amount,
    double? feePerKb,
    int? maxFeeSat,
  }) async =>
      throw RpcException(
          code: code,
          message: 'Rate limit exceeded — max 100 requests per minute');
}
