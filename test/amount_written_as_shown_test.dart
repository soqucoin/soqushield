// An amount written with a separator other than the ASCII point and comma,
// with digits outside ASCII, or with a grouping separator before the decimal
// one, is sent as written or refused. It is never sent as another amount.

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


/// The text the amount field held when SEND was tapped.
String _held = '';

Future<List<double>> _send(WidgetTester tester,
    {String? typed, String? pasted}) async {
  final wallet = _RecordingWallet();
  await tester.pumpWidget(_scoped(wallet));
  await tester.pump();
  await tester.enterText(_recipientField, _own);
  if (typed != null) await _type(tester, typed);
  if (pasted != null) {
    await tester.enterText(_amountField, pasted);
    await tester.pump();
  }
  _held = _fieldText(tester);
  final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
  await tester.ensureVisible(send);
  await tester.pump();
  await tester.tap(send);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  return wallet.sentAmounts;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  const separators = {
    'U+066B arabic decimal separator': '٫',
    'U+FF0C fullwidth comma': '，',
    'U+FF0E fullwidth full stop': '．',
  };
  separators.forEach((name, sep) {
    testWidgets('a pasted 12${sep}5 ($name) is sent as 12.5 or not sent',
        (tester) async {
      final sent = await _send(tester, pasted: '12${sep}5');
      expect(sent, anyOf(isEmpty, [12.5]),
          reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
  });

  separators.forEach((name, sep) {
    testWidgets('a typed 12${sep}5 ($name) is sent as 12.5 or not sent',
        (tester) async {
      final sent = await _send(tester, typed: '12${sep}5');
      expect(sent, anyOf(isEmpty, [12.5]),
          reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
  });

  testWidgets('a typed １２.5 (fullwidth digits) is sent as 12.5 or not sent',
      (tester) async {
    final sent = await _send(tester, typed: '１２.5');
    expect(sent, anyOf(isEmpty, [12.5]), reason: 'the field held "$_held"');
    await _tearDownTree(tester);
  });

  testWidgets('a pasted １２.5 (fullwidth digits) is sent as 12.5 or '
      'not sent', (tester) async {
    final sent = await _send(tester, pasted: '１２.5');
    expect(sent, anyOf(isEmpty, [12.5]),
        reason: 'the field held "$_held"');
    await _tearDownTree(tester);
  });

  for (final written in ['1,250.5', '1.250,5']) {
    testWidgets('a typed $written is sent as 1250.5 or not sent',
        (tester) async {
      final sent = await _send(tester, typed: written);
      expect(sent, anyOf(isEmpty, [1250.5]),
          reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
  }

  testWidgets('a typed 1,250.5 is held as 1.250.5 and refused with a '
      'message', (tester) async {
    final sent = await _send(tester, typed: '1,250.5');
    expect(sent, isEmpty);
    expect(_held, '1.250.5');
    expect(
        find.text('Write the amount with one decimal separator and no '
            'grouping'),
        findsOneWidget);
    await _tearDownTree(tester);
  });

  testWidgets('control: a pasted 1 250,5 is sent as 1250.5', (tester) async {
    final sent = await _send(tester, pasted: '1 250,5');
    expect(sent, [1250.5]);
    await _tearDownTree(tester);
  });

  // One separator after a group of one to three digits that does not start
  // with 0, followed by exactly three digits, reads as a decimal or as a
  // grouped whole number. No send is made for it.
  for (final written in ['1,250', '1.250', '12.500']) {
    testWidgets('a typed $written is not sent', (tester) async {
      final sent = await _send(tester, typed: written);
      expect(sent, isEmpty, reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
    testWidgets('a pasted $written is not sent', (tester) async {
      final sent = await _send(tester, pasted: written);
      expect(sent, isEmpty, reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
  }

  const asWritten = {
    '1,25': 1.25,
    '1250': 1250.0,
    '0.500': 0.5,
    '1,2505': 1.2505,
  };
  asWritten.forEach((written, amount) {
    testWidgets('control: a typed $written is sent as $amount',
        (tester) async {
      final sent = await _send(tester, typed: written);
      expect(sent, [amount], reason: 'the field held "$_held"');
      await _tearDownTree(tester);
    });
  });
}
