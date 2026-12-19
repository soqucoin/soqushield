// The fee a send pays is priced on the size a node charges for, at no less
// than the rate a node's block assembly takes.
//
// A node sizes a transaction for its fee by virtual size: a quarter of the
// weight, in which the witness counts once and every other byte four times.
// An input signed with ML-DSA-44 is 3,782 bytes and 976.25 virtual bytes.
// The least rate a send is priced at is 0.01 SOQ per 1,000 virtual bytes,
// the node's -blockmintxfee; a node relays from a tenth of it. The fee is
// the rate over the virtual size and one byte of margin, as the SDK's
// payment builder prices (tx.Transaction.EstimateFee), in whole shors,
// rounded up.
//
// The size and the fee of each send a case makes are measured on the bytes
// the gateway was asked to broadcast: the virtual size by walking them, the
// fee as the coins in less the outputs. Every other figure (a quote, the
// most a send carries, a fee set against whole numbers, the node client's
// answer, the screen) is read from the builder or the screen.

import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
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

/// The least rate a send is priced at, in SOQ per 1,000 virtual bytes: the
/// node's -blockmintxfee.
const _least = 0.01;

/// The fee, in shors, of [virtualSize] virtual bytes at [rateSat] shors per
/// 1,000 of them: over one byte of margin, rounded up to a whole shor.
int _feeOver(int virtualSize, {int rateSat = 1000000}) =>
    (rateSat * (virtualSize + 1) + 999) ~/ 1000;

/// The virtual size of the serialized transaction [raw] as a node counts it
/// for its fee: the weight (three times the bytes without the witness, plus
/// all the bytes) over four, rounded up. Measured on the bytes: each witness
/// item is walked by its own length.
int _virtualSize(String raw) {
  final b = Uint8List.fromList(hex.decode(raw));
  var o = 4; // the version
  int count() {
    final first = b[o++];
    if (first < 0xfd) return first;
    expect(first, 0xfd, reason: 'no count here is over two bytes');
    final v = b[o] | (b[o + 1] << 8);
    o += 2;
    return v;
  }

  // A length, then that many bytes.
  void skipCounted() {
    final length = count();
    o += length;
  }

  expect(b.sublist(4, 6), [0, 1], reason: 'the marker and the flag');
  o = 6;
  final inputs = count();
  for (var i = 0; i < inputs; i++) {
    o += 36;
    skipCounted(); // the scriptSig
    o += 4;
  }
  final outputs = count();
  for (var i = 0; i < outputs; i++) {
    o += 8;
    skipCounted(); // the script
  }
  final witnessFrom = o;
  for (var i = 0; i < inputs; i++) {
    final items = count();
    for (var j = 0; j < items; j++) {
      skipCounted();
    }
  }
  final witness = 2 + (o - witnessFrom);
  expect(o + 4, b.length, reason: 'the lock time ends the transaction');
  final weight = 3 * (b.length - witness) + b.length;
  return (weight + 3) ~/ 4;
}

/// A builder over confirmed coins, behind a gateway that answers the rate
/// request as a case sets it and keeps what it is asked to broadcast.
class _Wallet {
  final parents = TestParents();
  final _coinSat = <String, int>{};
  String? broadcast;
  int feeRequests = 0;

  /// What the gateway answers `estimatesmartfee` with as the node's rate.
  Object? feerate = _least;

  /// The gateway answers `estimatesmartfee` with no node behind it.
  bool rateFails = false;

  late final RpcService rpc = RpcService(
    client: rpcMock((body) async {
      switch (body['method']) {
        case 'estimatesmartfee':
          feeRequests++;
          if (rateFails) return http.Response('bad gateway', 502);
          return http.Response(
              json.encode({
                'result': {'feerate': feerate},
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
    }),
    network: SoqNetwork.mainnet,
  );
  late final UtxoService utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  late final TxBuilder builder = TxBuilder(rpc, utxos);

  /// [count] confirmed coins of [sat] shors each.
  Future<void> coins(int count, int sat) async {
    for (var i = 0; i < count; i++) {
      final txid = parents.pay(sat, '5120${'bb' * 32}');
      _coinSat[txid] = sat;
      await utxos.addUtxo(Utxo(
        txid: txid,
        vout: 0,
        value: sat / _shorsPerSoq,
        valueSat: sat,
        scriptPubKey: '5120${'bb' * 32}',
        address: _address,
        confirmations: 6,
      ));
    }
  }

  Future<String> send(int amountSat, {double? feePerKb, int? maxFeeSat}) =>
      builder.sendTransaction(
        toAddress: _address,
        amountSat: amountSat,
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _address,
        feePerKb: feePerKb,
        maxFeeSat: maxFeeSat,
      );

  ParsedTx get sent => TxParser.parse(broadcast!);

  /// The fee of the broadcast transaction, in shors: coins in less outputs.
  int get feePaid {
    final tx = sent;
    final inSat =
        tx.inputs.fold<int>(0, (sum, i) => sum + _coinSat[i.prevTxid]!);
    return inSat - tx.outputs.fold<int>(0, (sum, o) => sum + o.valueSat);
  }
}

/// A wallet of one coin of 1 SOQ.
Future<_Wallet> _oneCoin() async {
  final w = _Wallet();
  await w.coins(1, _shorsPerSoq);
  return w;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('at the least rate, the fee paid over the bytes broadcast', () {
    // Inputs, the virtual size of that many with a payee and change, and
    // the fee: 1,000 shors a virtual byte, and one byte more.
    for (final (inputs, virtualSize, feeSat) in [
      (1, 1073, 1074000),
      (2, 2049, 2050000),
      (3, 3026, 3027000),
      (25, 24503, 24504000),
    ]) {
      test('from $inputs coin${inputs == 1 ? '' : 's'} is $feeSat shors',
          () async {
        final w = _Wallet();
        await w.coins(inputs, _shorsPerSoq);
        // Every coin is needed, and 0.05 SOQ comes back as change.
        final amountSat = inputs * _shorsPerSoq - feeSat - 5000000;

        final quote =
            w.builder.quoteSoqFee(amountSat: amountSat, feePerKb: _least);
        expect(quote, isNotNull);
        expect(quote!.inputCount, inputs);
        expect(quote.feeSat, feeSat, reason: 'the figure the screen shows');

        await w.send(amountSat, feePerKb: _least, maxFeeSat: quote.feeSat);

        expect(w.sent.inputs.length, inputs);
        expect(w.sent.outputs.map((o) => o.valueSat), [amountSat, 5000000]);
        expect(_virtualSize(w.broadcast!), virtualSize);
        expect(w.feePaid, feeSat);
        expect(w.feePaid, _feeOver(_virtualSize(w.broadcast!)),
            reason: 'the rate, over the size a node charges for and one '
                'byte');
      });
    }

    test('is one shor under the quote refused, and the quote sent', () async {
      final w = await _oneCoin();
      await expectLater(
        w.send(50000000, feePerKb: _least, maxFeeSat: 1073999),
        throwsA(isA<FeeAboveQuoteException>()),
      );
      expect(w.broadcast, isNull);

      await w.send(50000000, feePerKb: _least, maxFeeSat: 1074000);
      expect(w.feePaid, 1074000);
    });

    test('is what the most one send carries leaves out', () async {
      final w = _Wallet();
      await w.coins(30, _shorsPerSoq);
      final ceiling = w.builder.soqSendCeiling(feePerKb: _least);
      expect(ceiling.mostSat, 25 * _shorsPerSoq - 24504000);
      expect(ceiling.mostAtAnyWeightSat, 30 * _shorsPerSoq - _feeOver(29384));

      final quote = w.builder
          .quoteSoqFee(amountSat: ceiling.mostSat, feePerKb: _least)!;
      await w.send(ceiling.mostSat,
          feePerKb: _least, maxFeeSat: quote.feeSat);
      expect(w.sent.outputs.map((o) => o.valueSat), [ceiling.mostSat]);
      expect(w.feePaid, 24504000);
    });
  });

  group('a rate under the least is priced at the least', () {
    for (final rate in [0.001, 0.004, 0.00999999, 0.0, -1.0]) {
      test('$rate SOQ/kB: one input pays 1,074,000 shors', () async {
        final w = await _oneCoin();
        final quote =
            w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: rate)!;
        expect(quote.feeSat, 1074000);

        await w.send(50000000, feePerKb: rate, maxFeeSat: quote.feeSat);
        expect(w.feePaid, 1074000);
        expect(w.feePaid, _feeOver(_virtualSize(w.broadcast!)));
      });
    }
  });

  group('a rate above the least is the rate paid', () {
    test('0.02 SOQ/kB: one input pays 2,148,000 shors', () async {
      final w = await _oneCoin();
      final quote =
          w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: 0.02)!;
      expect(quote.feeSat, 2148000);

      await w.send(50000000, feePerKb: 0.02, maxFeeSat: quote.feeSat);
      expect(w.feePaid, 2148000);
      expect(w.feePaid,
          _feeOver(_virtualSize(w.broadcast!), rateSat: 2000000));
    });

    test('a fee that is not a whole shor is rounded up', () async {
      // 1,234,560 shors/kB over 1,074 virtual bytes is 1,325,917.44 shors.
      final w = await _oneCoin();
      final quote =
          w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: 0.0123456)!;
      expect(quote.feeSat, 1325918);

      await w.send(50000000, feePerKb: 0.0123456, maxFeeSat: quote.feeSat);
      expect(w.feePaid, 1325918);
    });
  });

  group('a rate past any real one', () {
    /// The most shors one transaction carries: 20,000,000,000 SOQ.
    const most = 2000000000000000000;

    /// The fee of one input and two outputs at [rateSat] shors per kB.
    int fee(int rateSat) => TxBuilder.feeSatFor(
        feeRateSatPerKb: rateSat, inputCount: 1, outputCount: 2);

    /// The same fee in whole numbers of any size: the rate over 1,074
    /// virtual bytes, rounded up, and no more than [most].
    int exact(int rateSat) {
      final shors =
          (BigInt.from(rateSat) * BigInt.from(1074) + BigInt.from(999)) ~/
              BigInt.from(1000);
      return shors > BigInt.from(most) ? most : shors.toInt();
    }

    test('is priced to the shor where the rate times the size is past 64 '
        'bits and the fee is not', () {
      // From 8,587,869,680,497,930 shors/kB the product does not fit.
      expect(fee(8587869680497929), 9223372036854776);
      expect(fee(8587869680497930), 9223372036854777);
      expect(fee(9000000000000000), 9666000000000000,
          reason: '90,000,000 SOQ/kB');
      expect(fee(400000000000000000), 429600000000000000,
          reason: '4,000,000,000 SOQ/kB');
      expect(fee(1234567890123456789), 1325925913992592592);
      for (final rateSat in [
        1000000,
        1234560,
        8587869680497928,
        8587869680497931,
        17175739360995859,
        999999999999999999,
        1862197392923649000,
      ]) {
        expect(fee(rateSat), exact(rateSat), reason: '$rateSat shors/kB');
      }
    });

    test('is held at the most a transaction carries, and a higher rate '
        'never prices less', () {
      expect(fee(1862197392923649905), 1999999999999999998);
      expect(fee(1862197392923649906), most);
      expect(fee(1862197392923649907), most);
      expect(fee(2000000000000000000), most, reason: '20,000,000,000 SOQ/kB');
      expect(fee(0x7fffffffffffffff), most);

      var last = 0;
      for (final rateSat in [
        1000000,
        100000000000,
        8587869680497929,
        8587869680497930,
        9000000000000000,
        18446744073709551,
        400000000000000000,
        1862197392923649905,
        1862197392923649906,
        0x7fffffffffffffff,
      ]) {
        expect(fee(rateSat), greaterThanOrEqualTo(last),
            reason: '$rateSat shors/kB');
        last = fee(rateSat);
      }
    });

    test('90,000,000 SOQ/kB is quoted to a wallet that holds its fee, and '
        'the send pays it', () async {
      final w = _Wallet();
      await w.coins(1, 100000000 * _shorsPerSoq);

      final quote =
          w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: 9e7)!;
      expect(quote.feeSat, 9666000000000000, reason: '96,660,000 SOQ');

      await w.send(50000000, feePerKb: 9e7, maxFeeSat: quote.feeSat);
      expect(w.sent.outputs.first.valueSat, 50000000);
      expect(w.feePaid, 9666000000000000);
    });

    // 100,000,000,000 SOQ/kB is past the largest whole number of shors. Its
    // fee, and that of 20,000,000,000 SOQ/kB, is more than a transaction
    // carries. 4,000,000,000 and 90,000,000 SOQ/kB cost 4,296,000,000 and
    // 96,660,000 SOQ. No product may wrap into a fee that is small, or
    // under nothing.
    for (final rate in [1e11, 2e10, 4e9, 9e7]) {
      test('$rate SOQ/kB quotes nothing to a wallet of 3,000,000 SOQ, and '
          'sends nothing', () async {
        final w = _Wallet();
        await w.coins(3, 1000000 * _shorsPerSoq);

        expect(w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: rate),
            isNull);
        final ceiling = w.builder.soqSendCeiling(feePerKb: rate);
        expect(ceiling.mostSat, 0);
        expect(ceiling.mostAtAnyWeightSat, 0);

        await expectLater(
          w.send(50000000, feePerKb: rate, maxFeeSat: 1000 * _shorsPerSoq),
          throwsA(isA<InsufficientFundsException>()),
        );
        expect(w.broadcast, isNull);
      });
    }

    test('control: 1,000 SOQ/kB is priced as it stands', () async {
      final w = _Wallet();
      await w.coins(3, 1000000 * _shorsPerSoq);
      final quote =
          w.builder.quoteSoqFee(amountSat: 50000000, feePerKb: 1000.0)!;
      expect(quote.feeSat, 1074 * _shorsPerSoq);
    });
  });

  group('a send that states no rate', () {
    test('is priced at the least when the node has no estimate', () async {
      final w = await _oneCoin();
      w.feerate = -1;
      await w.send(50000000);
      expect(w.feeRequests, 1);
      expect(w.feePaid, 1074000);
    });

    test('is priced at the least when the gateway does not answer', () async {
      final w = await _oneCoin();
      w.rateFails = true;
      await w.send(50000000);
      expect(w.feePaid, 1074000);
    });

    test('is priced at the least when the node answers a rate under it',
        () async {
      final w = await _oneCoin();
      w.feerate = 0.001;
      await w.send(50000000);
      expect(w.feePaid, 1074000);
    });

    test('is held to the two-input figure at the least rate, 2,050,000 shors',
        () async {
      expect(TxBuilder.defaultMaxFeeSat, 2050000);

      // Two inputs at the least rate are the bound, and are sent.
      final two = _Wallet();
      await two.coins(2, _shorsPerSoq);
      await two.send(150000000);
      expect(two.feePaid, 2050000);

      // One input at twice the least rate is 2,148,000 shors: refused.
      final dear = await _oneCoin();
      dear.feerate = 0.02;
      await expectLater(
          dear.send(50000000), throwsA(isA<FeeAboveQuoteException>()));
      expect(dear.broadcast, isNull);
    });
  });

  group('the rate the node client answers', () {
    Future<double> answered(Object? feerate) {
      final w = _Wallet()..feerate = feerate;
      return w.rpc.estimateSmartFee(6);
    }

    test('is the least rate when the node has no estimate', () async {
      expect(await answered(-1), 0.01);
      expect(await answered(null), 0.01);
    });

    test('with no estimate is the least rate the builder prices', () {
      expect(RpcService.noEstimateFeeRate, TxBuilder.minFeeRateSoqPerKb);
    });

    test('is the node\'s rate when it has one', () async {
      expect(await answered(0.01), 0.01);
      expect(await answered(0.02), 0.02);
      expect(await answered(0.01234), 0.01234);
    });
  });

  group('the send screen', () {
    Future<_ScreenWallet> open(WidgetTester tester,
        {double rate = _least, bool rateFails = false}) async {
      SharedPreferences.setMockInitialValues({});
      final wallet =
          _ScreenWallet(await _oneCoin(), rate: rate, rateFails: rateFails);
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
      return wallet;
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump(const Duration(minutes: 1));
    }

    testWidgets('shows the one-input fee, 0.0108 SOQ, and the send pays '
        '1,074,000 shors', (tester) async {
      final wallet = await open(tester);
      await tester.enterText(find.byType(TextField).at(1), _address);
      await tester.enterText(find.byType(TextField).at(0), '0.5');
      await tester.pump();
      expect(find.textContaining('FEE ~0.0108 '), findsOneWidget);

      final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
      await tester.ensureVisible(send);
      await tester.pump();
      await tester.tap(send);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(wallet.approvals, [(0.01, 1074000)]);
      expect(wallet.coins.sent.outputs.first.valueSat, 50000000);
      expect(wallet.coins.feePaid, 1074000);
      await close(tester);
    });

    testWidgets('with no rate shows the two-input figure at the least rate',
        (tester) async {
      await open(tester, rateFails: true);
      await tester.enterText(find.byType(TextField).at(0), '0.5');
      await tester.pump();
      expect(find.textContaining('FEE ~0.0205 '), findsOneWidget);
      await close(tester);
    });

    testWidgets('with no quote shows the two-input figure at the rate',
        (tester) async {
      // 5 SOQ is more than the wallet's one coin: there is no quote.
      await open(tester, rate: 0.02);
      await tester.enterText(find.byType(TextField).at(0), '5');
      await tester.pump();
      expect(find.textContaining('FEE ~0.0410 '), findsOneWidget);
      await close(tester);
    });
  });
}

/// A wallet whose rate is [rate], whose quote is the builder's over the
/// coins [coins] holds, and whose send is the builder's, with the rate and
/// the figure the screen handed over kept in [approvals].
class _ScreenWallet extends MockWalletNotifier {
  _ScreenWallet(this.coins, {required this.rate, this.rateFails = false})
      : super(WalletState(
          balance: 1.0,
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

  final _Wallet coins;
  final double rate;
  final bool rateFails;
  final approvals = <(double, int)>[];

  @override
  Future<double> refreshFeeRate() async =>
      rateFails ? throw StateError('no rate') : rate;

  @override
  FeeQuote? quoteFee({required int amountSat}) =>
      coins.builder.quoteSoqFee(amountSat: amountSat, feePerKb: rate);

  @override
  SendCeiling? sendCeiling() => coins.builder.soqSendCeiling(feePerKb: rate);

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) {
    approvals.add((feePerKb!, maxFeeSat!));
    return coins.send(amountSat, feePerKb: feePerKb, maxFeeSat: maxFeeSat);
  }
}
