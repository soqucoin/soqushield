// The amount a send carries is the amount written in the field, to the koinu.
//
// The send screen reads the field's text to a whole number of koinu and
// hands that number to the wallet, which hands it to the fee quote and to
// the transaction builder: it is the value of the payee output. A binary
// fraction stops holding every koinu at 33,554,432 SOQ (2^25), so nothing on
// that path may hold the amount as one. A figure no transaction can carry as
// written (more than eight decimal places, zero, more than the supply
// ceiling) is refused before the device credential, and the SENT screen
// writes its figure from the koinu sent.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _own = 'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _koinu = 100000000;

/// The supply ceiling the send screen holds an amount to, in koinu.
const _ceilingSat = 20000000000 * _koinu;

const _tooManyDecimals =
    'Write the amount with no more than eight decimal places';

/// The koinu a send of the amount field's [text] carries, or null when the
/// send screen refuses the text.
int? _koinuOf(String text) {
  if (amountRefusal(text) != null) return null;
  final amount = parseAmount(text) ?? 0;
  if (amount <= 0 || amount > 20000000000.0) return null;
  return toKoinu(amount);
}

/// [text], digits around one separator at most and no more than eight of
/// them after it, in koinu: the digits, with the decimals filled to eight,
/// read as one whole number. Exact at any size, and no part of the screen's
/// own reading.
BigInt _exactKoinu(String text) {
  final parts = text.split(RegExp('[.,]'));
  final decimals = parts.length > 1 ? parts[1] : '';
  return BigInt.parse('0${parts[0]}${decimals.padRight(8, '0')}');
}

/// [koinu] written as SOQ with all eight decimals.
String _eightDecimals(int koinu) =>
    '${koinu ~/ _koinu}.${(koinu % _koinu).toString().padLeft(8, '0')}';

/// A figure of random digits: a whole part of up to eleven digits, leading
/// zeros among them, and up to eight decimals, with or without a digit on
/// either side of the point. One shaped like a grouped thousand (1.250) is
/// refused for that, in amount_field_formatter_test.dart, and is left out.
String _randomFigure(Random rnd) {
  String digits(int n) => [for (var i = 0; i < n; i++) rnd.nextInt(10)].join();
  while (true) {
    final whole = digits(rnd.nextInt(12));
    final decimals = digits(rnd.nextInt(9));
    final text = decimals.isEmpty && rnd.nextBool() ? whole : '$whole.$decimals';
    if (!RegExp(r'^[1-9][0-9]{0,2}\.[0-9]{3}$').hasMatch(text)) return text;
  }
}

WalletState _wallet() => WalletState(
      balance: 50000000,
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

/// A wallet that keeps the koinu each fee quote and each send is made for.
class _RecordingWallet extends MockWalletNotifier {
  _RecordingWallet() : super(_wallet());
  final quoted = <int>[];
  final sent = <int>[];

  @override
  FeeQuote? quoteFee(double amount) {
    quoted.add(toKoinu(amount));
    return super.quoteFee(amount);
  }

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required double amount,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    sent.add(toKoinu(amount));
    return 'ab' * 32;
  }
}

/// A credential prompt that stays up until the test answers it.
class _PendingPrompt extends FakeAuthService {
  final answer = Completer<AuthOutcome>();
  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    return answer.future;
  }
}

Widget _scoped(_RecordingWallet wallet, {AuthService? auth}) => ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(auth ?? FakeAuthService()),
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

/// Opens the send screen over a new wallet, types [typed] one key at a time
/// and taps Send. Returns the wallet.
Future<_RecordingWallet> _send(WidgetTester tester, String typed,
    {AuthService? auth}) async {
  final wallet = _RecordingWallet();
  await tester.pumpWidget(_scoped(wallet, auth: auth));
  await tester.pump();
  await tester.enterText(_recipientField, _own);
  for (final key in typed.split('')) {
    await tester.enterText(_amountField, _fieldText(tester) + key);
    await tester.pump();
  }
  final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
  await tester.ensureVisible(send);
  await tester.pump();
  await tester.tap(send);
  await _settle(tester);
  return wallet;
}

/// The credential, the signing phase, the send and the SENT screen's
/// scale-in.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _tearDownTree(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
  await tester.pump(const Duration(minutes: 1));
}

/// The transaction builder over a gateway that keeps what it is asked to
/// broadcast, with one confirmed coin of 50,000,000 SOQ.
class _Builder {
  final _parents = TestParents();
  String? broadcast;

  late final RpcService _rpc = RpcService(
    client: rpcMock((body) async {
      switch (body['method']) {
        case 'getrawtransaction':
          return http.Response(
              json.encode(_parents.answer(body['params'] as List)), 200);
        case 'sendrawtransaction':
          broadcast = (body['params'] as List).first as String;
          return http.Response(
              json.encode({'result': 'f' * 64, 'error': null}), 200);
        default:
          return http.Response(
              json.encode({'result': null, 'error': null}), 200);
      }
    }),
    network: SoqNetwork.mainnet,
  );
  late final UtxoService _utxos =
      UtxoService(_rpc, network: SoqNetwork.mainnet);
  late final TxBuilder builder = TxBuilder(_rpc, _utxos);

  Future<void> fund() {
    const coinSat = 50000000 * _koinu;
    return _utxos.addUtxo(Utxo(
      txid: _parents.pay(coinSat, '5120${'bb' * 32}'),
      vout: 0,
      value: coinSat / _koinu,
      valueSat: coinSat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _own,
      confirmations: 6,
    ));
  }

  /// Hands the builder [amount] to send, held to [quote] when one is given.
  Future<String> send(double amount, {FeeQuote? quote}) =>
      builder.sendTransaction(
        toAddress: _own,
        amountSoq: amount,
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _own,
        feePerKb: quote?.feePerKb ?? 0.001,
        maxFeeSat: quote?.feeSat,
      );

  /// The value of the payee output of the broadcast transaction, in koinu.
  int get paid => TxParser.parse(broadcast!).outputs.first.valueSat;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  group('the amount field read to koinu', () {
    test('a figure of up to eight decimal places reads to its own koinu, at '
        'every size up to the supply ceiling', () {
      final rnd = Random(7);
      final figures = [
        '0.00000001',
        '33554431.99999999',
        '33554432.00039595',
        '40000000.00003988',
        '90071992.54740993', // one koinu past 2^53
        '19999999999.99999999',
        '20000000000',
        // Eight decimals at even steps up from 2^25 SOQ and down from the
        // ceiling, then random digits at every size.
        for (var i = 0; i < 20000; i++)
          _eightDecimals((1 << 25) * _koinu + i * 7919),
        for (var i = 0; i < 20000; i++)
          _eightDecimals(_ceilingSat - i * 104729),
        for (var i = 0; i < 20000; i++) _randomFigure(rnd),
      ];
      final wrong = <String>[];
      for (final text in figures) {
        final exact = _exactKoinu(text);
        final want =
            exact == BigInt.zero || exact > BigInt.from(_ceilingSat)
                ? null
                : exact.toInt();
        final got = _koinuOf(text);
        if (got != want) wrong.add('$text read as $got, not $want');
      }
      expect(wrong.length, 0,
          reason: 'of ${figures.length} figures; the first: '
              '${wrong.take(3).join('; ')}');
    });

    test('a figure with more than eight decimal places is refused, zeros '
        'included', () {
      for (final text in [
        '1.123456789',
        '0.000000004',
        '.123456789',
        '2.500000000',
        '0.000000000',
      ]) {
        expect(amountRefusal(text), _tooManyDecimals, reason: text);
        expect(_koinuOf(text), isNull, reason: text);
      }
    });

    test('a figure above the supply ceiling is refused, however long', () {
      expect(_koinuOf('20000000000'), _ceilingSat);
      for (final text in [
        '20000000000.00000001',
        '20000000001',
        '99999999999',
        '184467440737.09551616',
        '9' * 40,
      ]) {
        expect(_koinuOf(text), isNull, reason: text);
      }
    });

    test('a lone comma is read as the decimal point, as the field writes it',
        () {
      expect(_koinuOf('12,5'), 1250000000);
      expect(_koinuOf(',5'), 50000000);
      expect(_koinuOf('5,'), 500000000);
    });

    test('control: zero, however it is written, is no amount', () {
      for (final text in ['', '.', '0', '00', '0.', '.0', '0.00000000']) {
        expect(_koinuOf(text), isNull, reason: '"$text"');
      }
    });

    test('control: an amount written another way reads to the same koinu',
        () {
      for (final text in ['12.5', '12.50', '12.50000000', '012.5']) {
        expect(_koinuOf(text), 1250000000, reason: text);
      }
      for (final text in ['.5', '0.5', '0.50', '00.5']) {
        expect(_koinuOf(text), 50000000, reason: text);
      }
      for (final text in ['5', '5.', '5.0', '05']) {
        expect(_koinuOf(text), 500000000, reason: text);
      }
    });
  });

  group('the send screen', () {
    testWidgets('a typed 1.123456789 is not sent, and the screen says why',
        (tester) async {
      final wallet = await _send(tester, '1.123456789');
      expect(wallet.sent, isEmpty);
      expect(find.text(_tooManyDecimals), findsOneWidget);
      await _tearDownTree(tester);
    });

    testWidgets('a typed 0.000000004 is not sent', (tester) async {
      final wallet = await _send(tester, '0.000000004');
      expect(wallet.sent, isEmpty);
      await _tearDownTree(tester);
    });

    testWidgets('a typed 40000000.00003988 is sent for 4000000000003988 '
        'koinu, and its fee was quoted for that figure', (tester) async {
      // Wide enough for the readout of seventeen characters in the test
      // font, whose every glyph is as wide as it is tall.
      tester.view.physicalSize = const Size(2000, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final wallet = await _send(tester, '40000000.00003988');
      expect(wallet.sent, [4000000000003988]);
      expect(wallet.quoted.last, 4000000000003988);
      await _tearDownTree(tester);
    });

    testWidgets('the SENT screen shows the amount the wallet was handed, '
        'whatever the field holds by then', (tester) async {
      final prompt = _PendingPrompt();
      final wallet = await _send(tester, '1', auth: prompt);
      expect(prompt.prompts, 1);
      expect(wallet.sent, isEmpty);

      // The prompt is up and the field takes another figure under it.
      await tester.enterText(_amountField, '2');
      await tester.pump();
      prompt.answer.complete(AuthOutcome.success);
      await _settle(tester);

      expect(wallet.sent, [_koinu]);
      expect(find.text('SENT'), findsOneWidget);
      expect(find.text('1 SOQ'), findsOneWidget);
      expect(find.text('2 SOQ'), findsNothing);
      await _tearDownTree(tester);
    });

    // The last two are written the same way whether the figure comes from
    // the koinu or from the field.
    for (final (typed, shown, control) in [
      ('12.50', '12.5 SOQ', ''),
      ('.5', '0.5 SOQ', ''),
      ('5.', '5 SOQ', ''),
      ('0.00000001', '0.00000001 SOQ', 'control: '),
      ('1250', '1250 SOQ', 'control: '),
    ]) {
      testWidgets('${control}the SENT screen writes a typed $typed as '
          '$shown, from the koinu sent', (tester) async {
        final wallet = await _send(tester, typed);
        expect(wallet.sent, [_exactKoinu(typed).toInt()]);
        expect(find.text('SENT'), findsOneWidget);
        expect(find.text(shown), findsOneWidget);
        await _tearDownTree(tester);
      });
    }

    testWidgets('control: a typed 12,5 is sent for 1250000000 koinu',
        (tester) async {
      final wallet = await _send(tester, '12,5');
      expect(wallet.sent, [1250000000]);
      expect(wallet.quoted.last, 1250000000);
      await _tearDownTree(tester);
    });

    testWidgets('control: a typed 0 is not sent', (tester) async {
      final wallet = await _send(tester, '0');
      expect(wallet.sent, isEmpty);
      expect(find.text('Enter an amount'), findsOneWidget);
      await _tearDownTree(tester);
    });

    testWidgets('control: a typed 20000000001 is not sent', (tester) async {
      final wallet = await _send(tester, '20000000001');
      expect(wallet.sent, isEmpty);
      expect(find.text('Amount exceeds maximum supply'), findsOneWidget);
      await _tearDownTree(tester);
    });
  });

  group('the transaction builder', () {
    // Under 33,554,432 SOQ a binary fraction still holds every koinu.
    for (final (text, control) in [
      ('0.00000001', 'control: '),
      ('1.12345678', 'control: '),
      ('33554432.00039595', ''),
      ('40000000.00003988', ''),
    ]) {
      test('${control}the payee output of a send of $text carries its '
          'koinu, and the fee was quoted for that figure', () async {
        final w = _Builder();
        await w.fund();
        final quote =
            w.builder.quoteSoqFee(amountSat: _koinuOf(text)!, feePerKb: 0.001)!;
        await w.send(parseAmount(text)!, quote: quote);
        expect(w.paid, _exactKoinu(text).toInt());
        expect(quote.amountSat, w.paid);
      });
    }

    test('a send of nothing, or of less, is refused before anything is '
        'signed', () async {
      final nothing = _Builder();
      await nothing.fund();
      await expectLater(nothing.send(0), throwsArgumentError);
      expect(nothing.broadcast, isNull);

      final less = _Builder();
      await less.fund();
      await expectLater(less.send(-1), throwsArgumentError);
      expect(less.broadcast, isNull);
    });
  });
}
