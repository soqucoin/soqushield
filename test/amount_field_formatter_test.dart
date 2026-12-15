// The amount field's formatter: what it keeps, and where it leaves the
// caret when it drops something.


import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';

import 'lite_test_support.dart';

TextEditingValue _v(String text, int offset, [int? extent]) =>
    TextEditingValue(
      text: text,
      selection: TextSelection(
          baseOffset: offset, extentOffset: extent ?? offset),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const f = DecimalSeparatorFormatter();

  test('a comma becomes a point, with the caret after it', () {
    final out = f.formatEditUpdate(_v('12', 2), _v('12,', 3));
    expect(out.text, '12.');
    expect(out.selection.extentOffset, 3);
  });

  test('a second separator is kept as written, with the caret after it', () {
    for (final (old, typed, held) in [
      (_v('12.5', 4), _v('12.5.', 5), '12.5.'),
      (_v('12.5', 4), _v('12.5,', 5), '12.5,'),
      (_v('12.5', 1), _v('1,2.5', 2), '1,2.5'),
      (_v('', 0), _v('1,250.5', 7), '1,250.5'),
    ]) {
      final out = f.formatEditUpdate(old, typed);
      expect(out.text, held);
      expect(out.selection.extentOffset, typed.selection.extentOffset);
    }
  });

  test('deleting one of two separators leaves the other as the point', () {
    final out = f.formatEditUpdate(_v('1,250.5', 5), _v('1,2505', 5));
    expect(out.text, '1.2505');
  });

  test('two separators refuse the send; one does not', () {
    for (final held in ['1.250.5', '1,250.5', '1.250,5', '12.5,', '1..5']) {
      expect(amountRefusal(held),
          'Write the amount with one decimal separator and no grouping');
      expect(readAmount(held).koinu, isNull);
    }
    expect(amountRefusal('12.5'), isNull);
    expect(readAmount('12.5').koinu, 1250000000);
    expect(readAmount('').koinu, isNull);
  });

  test('one separator with three digits after a group of one to three '
      'refuses the send, with the two readings', () {
    for (final (held, whole, decimal) in [
      ('1.250', '1250', '1.25'),
      ('1,250', '1250', '1.25'),
      ('12.500', '12500', '12.5'),
      ('999.999', '999999', '999.9990'),
      ('1,205', '1205', '1.2050'),
      ('1.000', '1000', '1'),
    ]) {
      expect(amountRefusal(held),
          'Write the amount as $whole or as $decimal, without grouping');
      expect(readAmount(held).koinu, isNull);
      // The same digits, as a whole number and with three of them decimals.
      expect(readAmount(whole).koinu, int.parse(whole) * 100000000,
          reason: whole);
      expect(readAmount(decimal).koinu, int.parse(whole) * 100000,
          reason: decimal);
    }
    for (final (held, koinu) in [
      ('1.25', 125000000),
      ('1250', 125000000000),
      ('0.500', 50000000),
      ('.500', 50000000),
      ('1.2505', 125050000),
      ('1234.567', 123456700000),
      ('12.50', 1250000000),
    ]) {
      expect(amountRefusal(held), isNull, reason: held);
      expect(readAmount(held).koinu, koinu);
    }
  });

  test('a character dropped before the caret leaves the caret before the '
      'point', () {
    // A space typed before the point of 12.5: the text is restored and the
    // caret stays where it was, so the next digit lands before the point.
    final out = f.formatEditUpdate(_v('12.5', 2), _v('12 .5', 3));
    expect(out.text, '12.5');
    expect(out.selection.extentOffset, 2);
  });

  test('a pasted figure keeps its digits and the caret at its end', () {
    final out = f.formatEditUpdate(_v('', 0), _v('1 ,2\u00A05 ', 7));
    expect(out.text, '1.25');
    expect(out.selection.extentOffset, 4);
  });

  test('a selection follows the characters around it', () {
    final out = f.formatEditUpdate(_v('', 0), _v(' 12,5 ', 1, 5));
    expect(out.text, '12.5');
    expect(out.selection.baseOffset, 0);
    expect(out.selection.extentOffset, 4);
  });

  test('a character other than an ASCII digit, separator or whitespace is '
      'kept as written, and the send refuses the figure', () {
    for (final pasted in [
      '12\u066B5', // arabic decimal separator
      '12\uFF0C5', // fullwidth comma
      '12\uFF0E5', // fullwidth full stop
      '\uFF11\uFF12.5', // fullwidth digits
      '\u0661\u0662.5', // arabic-indic digits
      '12\u200B5', // zero-width space
      '12.5SOQ',
      '1a5',
      '-5',
      '1e5',
    ]) {
      final reason = pasted.codeUnits.map((c) => c.toRadixString(16)).join(' ');
      final out = f.formatEditUpdate(_v('', 0), _v(pasted, pasted.length));
      expect(out.text, pasted, reason: reason);
      expect(amountRefusal(out.text),
          'Write the amount with the digits 0 to 9 and one point or comma',
          reason: reason);
      expect(readAmount(out.text).koinu, isNull, reason: reason);
    }
  });

  test('a character typed after a figure is kept, so the figure is not '
      'changed by the keys after it', () {
    var held = _v('12', 2);
    for (final key in ['\u066B', '5']) {
      held = f.formatEditUpdate(
          held, _v(held.text + key, held.text.length + key.length));
    }
    expect(held.text, '12\u066B5');
    expect(readAmount(held.text).koinu, isNull);
  });

  test('whitespace is dropped', () {
    for (final space in [' ', '\u00A0', '\u202F', '\t']) {
      final out = f.formatEditUpdate(_v('', 0), _v('1${space}250,5', 7));
      expect(out.text, '1250.5');
      expect(out.selection.extentOffset, 6);
    }
  });

  testWidgets('the readout shows the amount with a point, as the send reads '
      'it', (tester) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final wallet = MockWalletNotifier(WalletState(
      balance: 100000,
      blockHeight: 100,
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
    final field = find.byType(TextField).at(0);
    for (final key in '12,5'.split('')) {
      final text = tester.widget<TextField>(field).controller!.text;
      await tester.enterText(field, text + key);
      await tester.pump();
    }

    expect(find.text('12.5'), findsWidgets,
        reason: 'the readout and the field hold the figure the send parses');
    expect(find.text('12,5'), findsNothing);
    expect(double.tryParse(tester.widget<TextField>(field).controller!.text),
        12.5);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });
}
