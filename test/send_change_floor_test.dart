// The change a send pays out is change the network relays.
//
// A node refuses as non-standard an address output under 279,500 shors, and
// it takes a transaction from a peer only when the fee covers 1,000,000
// shors more for each output under 1,000,000 shors (0.01 SOQ), which a send
// is not priced for. Change under 0.01 SOQ is therefore left to the fee, and
// the quote counts it. These cases take the quote as the send screen does,
// hand the builder its rate and figure, and read the outputs and the fee of
// the transaction broadcast.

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
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

/// The least rate a send is priced at, in SOQ/kB of virtual size.
const _floor = 0.01;

/// The fee one input and two outputs pay at the least rate, in shors: 1,073
/// virtual bytes and one of margin, at 1,000 shors each.
const _feeOneInput = 1074000;

/// The fee two inputs and three outputs pay at the least rate, in shors,
/// over 2,092 virtual bytes: a USDSOQ send of one USDSOQ coin, with one SOQ
/// coin for the fee.
const _feeUsdsoqSend = 2093000;

/// The transaction a send broadcast: the quote it was held to, the value of
/// each output in order, and the fee, coins in less outputs.
typedef _Sent = ({FeeQuote quote, List<int> outputs, int feePaid});

/// A builder over confirmed coins, behind a gateway that keeps what it is
/// asked to broadcast.
class _Wallet {
  final parents = TestParents();
  final _coinSat = <String, int>{};
  String? broadcast;

  late final RpcService rpc = RpcService(
    client: rpcMock((body) async {
      switch (body['method']) {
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
    }),
    network: SoqNetwork.mainnet,
  );
  late final UtxoService utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  late final TxBuilder builder = TxBuilder(rpc, utxos);

  Future<void> coin(int sat, {AssetType asset = AssetType.soq}) {
    final txid = parents.pay(sat, '5120${'bb' * 32}');
    _coinSat[txid] = sat;
    return utxos.addUtxo(Utxo(
      txid: txid,
      vout: 0,
      value: sat / _shorsPerSoq,
      valueSat: sat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
      assetType: asset,
    ));
  }

  Future<String> send(double amountSoq,
          {int? maxFeeSat, AssetType asset = AssetType.soq}) =>
      builder.sendTransaction(
        toAddress: _address,
        amountSat: (amountSoq * _shorsPerSoq).round(),
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _address,
        feePerKb: _floor,
        maxFeeSat: maxFeeSat,
        assetType: asset,
      );

  /// The value of each output of the broadcast transaction, in order.
  List<int> get outputs =>
      TxParser.parse(broadcast!).outputs.map((o) => o.valueSat).toList();

  /// The fee of the broadcast transaction, in shors: its coins less its
  /// outputs.
  int get feePaid => TxParser.parse(broadcast!)
          .inputs
          .fold<int>(0, (sum, i) => sum + _coinSat[i.prevTxid]!) -
      outputs.fold<int>(0, (sum, v) => sum + v);

  /// A SOQ send as the send screen makes it: the quote for [amountSat], then
  /// the send at the quote's rate, held to the quote's figure.
  Future<_Sent> sendAtQuote(int amountSat) async {
    final quote = builder.quoteSoqFee(amountSat: amountSat, feePerKb: _floor)!;
    await send(amountSat / _shorsPerSoq, maxFeeSat: quote.feeSat);
    return (quote: quote, outputs: outputs, feePaid: feePaid);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('1 SOQ sent from one coin at the least rate', () {
    // The coin holds the amount, the 1,074,000 shors the transaction is
    // priced at, and the change named.
    Future<_Sent> sendLeaving(int changeSat) async {
      final w = _Wallet();
      await w.coin(_shorsPerSoq + _feeOneInput + changeSat);
      return w.sendAtQuote(_shorsPerSoq);
    }

    Future<void> leftToTheFee(int changeSat) async {
      final sent = await sendLeaving(changeSat);
      expect(sent.outputs, [_shorsPerSoq], reason: 'the payee and no change');
      expect(sent.quote.feeSat, _feeOneInput + changeSat);
      expect(sent.feePaid, sent.quote.feeSat);
    }

    Future<void> paidOut(int changeSat) async {
      final sent = await sendLeaving(changeSat);
      expect(sent.outputs, [_shorsPerSoq, changeSat]);
      expect(sent.quote.feeSat, _feeOneInput);
      expect(sent.feePaid, sent.quote.feeSat);
    }

    for (final changeSat in [100001, 279499, 279500, 999999]) {
      test('change of $changeSat shors is left to the fee, and the quote is '
          'the fee paid', () => leftToTheFee(changeSat));
    }
    for (final changeSat in [1, 100000]) {
      test('control: change of $changeSat shors is left to the fee, and the '
          'quote is the fee paid', () => leftToTheFee(changeSat));
    }
    for (final changeSat in [1000000, 1000001]) {
      test('control: change of $changeSat shors is paid out, and the quote '
          'is the fee paid', () => paidOut(changeSat));
    }

    test('a bound that leaves the change out refuses the send before any '
        'broadcast', () async {
      final w = _Wallet();
      await w.coin(_shorsPerSoq + _feeOneInput + 500000);

      await expectLater(
        w.send(1.0, maxFeeSat: _feeOneInput),
        throwsA(isA<FeeAboveQuoteException>()
            .having((e) => e.feeSat, 'feeSat', _feeOneInput + 500000)),
      );
      expect(w.broadcast, isNull);
    });

    test('with no bound stated, change that takes the fee above the default '
        'bound refuses the send before any broadcast', () async {
      // The most change that is left to the fee: with it the fee paid is
      // 2,073,999 shors, past the 2,050,000 a send with no bound is held to.
      final w = _Wallet();
      await w.coin(_shorsPerSoq + _feeOneInput + 999999);
      expect(_feeOneInput + 999999, greaterThan(TxBuilder.defaultMaxFeeSat));

      await expectLater(
          w.send(1.0), throwsA(isA<FeeAboveQuoteException>()));
      expect(w.broadcast, isNull);
    });
  });

  test('10 SOQ sent from one coin of 10.015 SOQ pays the payee alone, at the '
      'fee quoted', () async {
    final w = _Wallet();
    await w.coin(1001500000);

    final sent = await w.sendAtQuote(10 * _shorsPerSoq);

    expect(sent.outputs, [10 * _shorsPerSoq]);
    expect(sent.quote.feeSat, 1500000,
        reason: '1,074,000 shors priced and the 426,000 left over');
    expect(sent.feePaid, sent.quote.feeSat);
  });

  test('0.25 SOQ sent from coins of 0.02 SOQ leaves what is left over to the '
      'fee quoted', () async {
    // Each coin adds about 1,024,000 shors past the fee of its own input.
    // 24 of them carry 0.24472 SOQ, so the 25th, the most one transaction
    // takes, covers the send, and what is left over is under 0.01 SOQ:
    // 496,000.
    final w = _Wallet();
    for (var i = 0; i < 40; i++) {
      await w.coin(2000000);
    }

    final sent = await w.sendAtQuote(25000000);

    expect(sent.quote.inputCount, 25);
    expect(sent.outputs, [25000000]);
    expect(sent.quote.feeSat, 24504000 + 496000);
    expect(sent.feePaid, sent.quote.feeSat);
  });

  test('the SOQ change of a USDSOQ send, under 0.01 SOQ, is left to the fee '
      'within the bound', () async {
    final w = _Wallet();
    await w.coin(_shorsPerSoq, asset: AssetType.usdsoq);
    await w.coin(_feeUsdsoqSend + 999999);

    await w.send(1.0,
        maxFeeSat: _feeUsdsoqSend + 999999, asset: AssetType.usdsoq);

    expect(w.outputs, [_shorsPerSoq], reason: 'the USDSOQ payee and no change');
    expect(w.feePaid, _feeUsdsoqSend + 999999);
  });

  test('control: the SOQ change of a USDSOQ send, at 0.01 SOQ, is paid out',
      () async {
    final w = _Wallet();
    await w.coin(_shorsPerSoq, asset: AssetType.usdsoq);
    await w.coin(_feeUsdsoqSend + 1000000);

    await w.send(1.0, maxFeeSat: _feeUsdsoqSend, asset: AssetType.usdsoq);

    expect(w.outputs, [_shorsPerSoq, 1000000]);
    expect(w.feePaid, _feeUsdsoqSend);
  });

  testWidgets('the send screen shows the fee with the change left to it '
      'before the credential, and the send pays that fee and the amount '
      'typed', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final w = _Wallet();
    await w.coin(1001500000);
    final wallet = _QuotingWallet(w, balanceSat: 1001500000);
    final auth = FakeAuthService();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(auth),
        sessionProvider.overrideWith(MockSessionNotifier.new),
        quietDisplayPrefs,
        quietPrice,
        walletProvider.overrideWith(() => wallet),
      ],
      child: const MaterialApp(home: SendPilotScreen()),
    ));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(1), _address);
    await tester.enterText(find.byType(TextField).at(0), '10');
    await tester.pump();
    expect(find.textContaining('FEE ~0.0150 '), findsOneWidget,
        reason: '1,074,000 shors priced and the 426,000 left over');
    expect(auth.prompts, 0);

    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(auth.prompts, 1);
    expect(wallet.approvals, [(_floor, 1500000)]);
    expect(w.outputs, [10 * _shorsPerSoq]);
    expect(w.feePaid, 1500000);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });
}

/// A wallet whose quote is the builder's own, from the coins [wallet] holds,
/// and whose send is the builder's, with the rate and the figure the screen
/// handed over kept in [approvals].
class _QuotingWallet extends MockWalletNotifier {
  _QuotingWallet(this.wallet, {required int balanceSat})
      : super(WalletState(
          balance: balanceSat / _shorsPerSoq,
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

  final _Wallet wallet;
  final approvals = <(double, int)>[];

  @override
  FeeQuote? quoteFee({required int amountSat}) => wallet.builder.quoteSoqFee(
        amountSat: amountSat,
        feePerKb: _floor,
      );

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) {
    approvals.add((feePerKb!, maxFeeSat!));
    return wallet.builder.sendTransaction(
      toAddress: toAddress,
      amountSat: amountSat,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      feePerKb: feePerKb,
      maxFeeSat: maxFeeSat,
    );
  }
}
