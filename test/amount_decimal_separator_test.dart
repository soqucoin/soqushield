// The amount a send is made for is the amount that was typed or pasted.
//
// The amount field asks for the decimal keyboard, whose separator key is a
// comma in a region that writes decimals with one. An amount written with a
// comma is taken as that amount or refused; it is never taken as the digits
// with the separator left out.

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
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _own = 'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';

WalletState _wallet() => WalletState(
      balance: 100000,
      blockHeight: 100,
      keys: WalletKeys(
        publicKey: Uint8List(WalletKeys.pubKeySize),
        address: _own,
        derivationPath: "m/44'/21329'/0'/0/0",
        accountIndex: 0,
        createdAt: DateTime(2026, 1, 1),
      ),
      network: SoqNetwork.mainnet,
      backupConfirmed: true,
      isInitialized: true,
      isLoading: false,
    );

/// A wallet that records the amount each send is made for.
class _RecordingWallet extends MockWalletNotifier {
  _RecordingWallet() : super(_wallet());
  final List<double> sentAmounts = [];

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    sentAmounts.add(amountSat / 100000000);
    return 'ab' * 32;
  }
}

Widget _scoped(_RecordingWallet wallet) => ProviderScope(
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
    );

Finder get _amountField => find.byType(TextField).at(0);
Finder get _recipientField => find.byType(TextField).at(1);

String _fieldText(WidgetTester tester) =>
    tester.widget<TextField>(_amountField).controller!.text;

/// The amount the field holds, read with either separator; null when the
/// field holds no number.
double? _amount(WidgetTester tester) =>
    double.tryParse(_fieldText(tester).replaceAll(',', '.'));

/// One key at a time: each key lands after what the field kept of the last.
Future<void> _type(WidgetTester tester, String keys) async {
  for (final key in keys.split('')) {
    await tester.enterText(_amountField, _fieldText(tester) + key);
    await tester.pump();
  }
}

Future<void> _tearDownTree(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
  await tester.pump(const Duration(minutes: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('control: 12.5 typed with a point is 12.5', (tester) async {
    await tester.pumpWidget(_scoped(_RecordingWallet()));
    await tester.pump();
    await _type(tester, '12.5');
    expect(_amount(tester), 12.5);
    await _tearDownTree(tester);
  });

  testWidgets('12,5 typed with a comma is 12.5 or is refused, never 125',
      (tester) async {
    await tester.pumpWidget(_scoped(_RecordingWallet()));
    await tester.pump();
    await _type(tester, '12,5');
    expect(_amount(tester), anyOf(isNull, 12.5),
        reason: 'the field holds "${_fieldText(tester)}"');
    await _tearDownTree(tester);
  });

  testWidgets('0,5 typed with a comma is 0.5 or is refused, never 5',
      (tester) async {
    await tester.pumpWidget(_scoped(_RecordingWallet()));
    await tester.pump();
    await _type(tester, '0,5');
    expect(_amount(tester), anyOf(isNull, 0.5),
        reason: 'the field holds "${_fieldText(tester)}"');
    await _tearDownTree(tester);
  });

  testWidgets('a pasted 1,25 is 1.25 or is refused, never 125',
      (tester) async {
    await tester.pumpWidget(_scoped(_RecordingWallet()));
    await tester.pump();
    await tester.enterText(_amountField, '1,25');
    await tester.pump();
    expect(_amount(tester), anyOf(isNull, 1.25),
        reason: 'the field holds "${_fieldText(tester)}"');
    await _tearDownTree(tester);
  });

  testWidgets('a send typed as 12,5 is made for 12.5 or not made',
      (tester) async {
    final wallet = _RecordingWallet();
    await tester.pumpWidget(_scoped(wallet));
    await tester.pump();
    await tester.enterText(_recipientField, _own);
    await _type(tester, '12,5');

    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(wallet.sentAmounts, anyOf(isEmpty, [12.5]),
        reason: 'the device credential was given for a send of '
            '${wallet.sentAmounts} SOQ');
    await _tearDownTree(tester);
  });
}
