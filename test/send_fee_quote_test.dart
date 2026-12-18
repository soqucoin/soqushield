// The quote a send carries is the fee it pays.
//
// The send screen takes the wallet's quote for the amount typed, before the
// device credential, and hands it to the provider as the rate and the most
// the transaction may pay. These cases take the quote the same way, through
// the builder, and compare it with the fee of the transaction broadcast.

import 'dart:convert';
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
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';
import 'package:soqushield/theme/figures.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

/// The least rate a send is priced at, in SOQ/kB of virtual size.
const _floor = 0.01;

/// A gateway at the least rate that counts the rate requests and keeps
/// what it is asked to broadcast.
class _Gateway {
  final parents = TestParents();
  int feeRequests = 0;
  String? broadcast;

  http.Client get client => rpcMock((body) async {
        switch (body['method']) {
          case 'estimatesmartfee':
            feeRequests++;
            return http.Response(
                json.encode({
                  'result': {'feerate': _floor},
                  'error': null,
                }),
                200);
          case 'getrawtransaction':
            return http.Response(
                json.encode(parents.answer(body['params'] as List)), 200);
          case 'sendrawtransaction':
            broadcast = (body['params'] as List).first as String;
            return http.Response(
                json.encode({'result': 'f' * 64, 'error': null}), 200);
          default:
            return http.Response(
                json.encode({'result': null, 'error': null}), 200);
        }
      });
}

/// The value of each coin [_wallet] made, by txid.
final _coinSat = <String, int>{};

/// A builder over a wallet of confirmed coins of [coinsSat] each.
Future<TxBuilder> _wallet(_Gateway gateway, List<int> coinsSat) async {
  final rpc = RpcService(client: gateway.client, network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (var i = 0; i < coinsSat.length; i++) {
    final txid = gateway.parents.pay(coinsSat[i], '5120${'bb' * 32}');
    _coinSat[txid] = coinsSat[i];
    await utxos.addUtxo(Utxo(
      txid: txid,
      vout: 0,
      value: coinsSat[i] / _shorsPerSoq,
      valueSat: coinsSat[i],
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
    ));
  }
  return TxBuilder(rpc, utxos);
}

Future<String> _send(TxBuilder b, double amountSoq,
        {double? feePerKb, int? maxFeeSat}) =>
    b.sendTransaction(
      toAddress: _address,
      amountSat: (amountSoq * _shorsPerSoq).round(),
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      feePerKb: feePerKb,
      maxFeeSat: maxFeeSat,
    );

/// The fee, in shors, of the broadcast transaction: coins in less outputs.
int _feePaid(String raw) {
  final tx = TxParser.parse(raw);
  final inSat =
      tx.inputs.fold<int>(0, (sum, i) => sum + _coinSat[i.prevTxid]!);
  final outSat = tx.outputs.fold<int>(0, (sum, o) => sum + o.valueSat);
  return inSat - outSat;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('a ten-input send with its quote pays the quoted fee and asks for no '
      'rate', () async {
    final gateway = _Gateway();
    final coins = List.filled(10, _shorsPerSoq ~/ 2);
    final b = await _wallet(gateway, coins);

    final quote = b.quoteSoqFee(amountSat: 49 * _shorsPerSoq ~/ 10, feePerKb: _floor);
    expect(quote, isNotNull);
    expect(quote!.inputCount, 10);

    await _send(b, 4.9, feePerKb: quote.feePerKb, maxFeeSat: quote.feeSat);

    expect(gateway.broadcast, isNotNull);
    expect(_feePaid(gateway.broadcast!), quote.feeSat);
    expect(gateway.feeRequests, 0, reason: 'the rate was the quote\'s');
  });

  test('a quote below the fee the coins need refuses the send before any '
      'broadcast', () async {
    final gateway = _Gateway();
    final b = await _wallet(gateway, List.filled(10, _shorsPerSoq ~/ 2));

    await expectLater(
      _send(b, 4.9, feePerKb: _floor, maxFeeSat: 760000),
      throwsA(isA<FeeAboveQuoteException>()),
    );
    expect(gateway.broadcast, isNull);
  });

  test('with no quote a send is held to the default bound', () async {
    final gateway = _Gateway();
    final b = await _wallet(gateway, List.filled(10, _shorsPerSoq ~/ 2));

    await expectLater(_send(b, 4.9), throwsA(isA<FeeAboveQuoteException>()));
    expect(gateway.broadcast, isNull);
    expect(TxBuilder.defaultMaxFeeSat, 2050000);
  });

  test('change under the dust threshold is in the quote and in the fee paid',
      () async {
    // One coin of 1.01174 SOQ, sending 1 SOQ: the modelled fee at the least
    // rate is 1,074,000 shors and the change, 100,000 shors, is dust that
    // stays in the transaction as fee.
    final coins = [_shorsPerSoq + 1174000];
    final gateway = _Gateway();
    final b = await _wallet(gateway, coins);

    final quote = b.quoteSoqFee(amountSat: _shorsPerSoq, feePerKb: _floor);
    expect(quote!.feeSat, 1174000);

    await expectLater(
      _send(b, 1.0, feePerKb: _floor, maxFeeSat: 1074000),
      throwsA(isA<FeeAboveQuoteException>()),
      reason: 'the modelled fee is not the fee paid',
    );
    expect(gateway.broadcast, isNull);

    await _send(b, 1.0, feePerKb: _floor, maxFeeSat: quote.feeSat);
    expect(_feePaid(gateway.broadcast!), quote.feeSat);
  });

  testWidgets('the send screen hands the provider the figure it showed',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final wallet = _ApprovingWallet();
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
    expect(find.textContaining('0.0124'), findsWidgets,
        reason: 'the quote is the fee shown, rounded up');

    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(wallet.approvals, [(0.002, 1234567)]);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a quote that changes between the draw and the tap refuses '
      'that tap; the next tap carries the figure then shown', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final wallet = _ApprovingWallet();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(
            () => MockAuthNotifier(AuthStatus.authenticated),
          ),
          authServiceProvider.overrideWithValue(FakeAuthService()),
          sessionProvider.overrideWith(MockSessionNotifier.new),
          quietDisplayPrefs,
          quietPrice,
          walletProvider.overrideWith(() => wallet),
        ],
        child: const MaterialApp(home: SendPilotScreen()),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(1), _address);
    await tester.enterText(find.byType(TextField).at(0), '1');
    await tester.pump();
    expect(find.textContaining('FEE ~0.0124 '), findsOneWidget);

    // The quote moves with nothing on the screen rebuilt.
    wallet.feeSat = 2345678;
    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      wallet.approvals,
      isEmpty,
      reason: 'the tap carried a figure the screen had not drawn',
    );
    expect(find.textContaining('network fee changed'), findsOneWidget);
    expect(find.textContaining('FEE ~0.0235 '), findsOneWidget);

    await tester.pump(const Duration(seconds: 5));
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(wallet.approvals, [(0.002, 2345678)]);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('the fee shown is never below the quote', (tester) async {
    // A quote of 3,764,800 shors, 0.037648 SOQ. Rounded to the nearest
    // fourth place it would read 0.0376, below the fee paid.
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(FakeAuthService()),
        sessionProvider.overrideWith(MockSessionNotifier.new),
        quietDisplayPrefs,
        quietPrice,
        walletProvider.overrideWith(() => _ApprovingWallet(feeSat: 3764800)),
      ],
      child: const MaterialApp(home: SendPilotScreen()),
    ));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(0), '4.9');
    await tester.pump();

    expect(find.textContaining('0.0376'), findsNothing,
        reason: 'the fee line shows a figure below the quote');
    expect(find.textContaining('FEE ~0.0377 '), findsOneWidget,
        reason: 'the fee line rounds up');
    final figure = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((p) => p.painter)
        .whereType<TxAnatomyPainter>()
        .single;
    expect(figure.feeValue, '~0.0377', reason: 'the figure rounds up');

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });
}

/// A wallet whose quote is a known figure, recording what each send carries.
class _ApprovingWallet extends MockWalletNotifier {
  _ApprovingWallet({this.feeSat = 1234567})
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

  int feeSat;
  final approvals = <(double, int)>[];

  @override
  Future<double> refreshFeeRate() async => 0.002;

  @override
  FeeQuote? quoteFee({required int amountSat}) => FeeQuote(
        amountSat: amountSat,
        feePerKb: 0.002,
        inputCount: 3,
        feeSat: feeSat,
      );

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    approvals.add((feePerKb!, maxFeeSat!));
    return 'ab' * 32;
  }
}
