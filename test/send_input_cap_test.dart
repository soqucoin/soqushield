// A send is one transaction, and no heavier than a node's own wallet builds.
//
// A node refuses at broadcast a transaction heavier than its standard lane
// that pays less than its bulk rate, 10 SOQ/kB by default, which no send
// here is priced for. The default lane is 200,000 weight; the node's own
// wallet and the SDK's payment builder hold a transaction to half of it,
// 100,000, and a node that runs a wallet has a lane of at least that. An
// input signed with ML-DSA-44 weighs 3,905, so 25 inputs fit and 26 do not.
// A send whose coins would weigh more is refused: by the send screen before
// the credential, and by the builder before a coin is reserved, a parent
// read or anything signed. Its amount is never lowered to fit.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

/// The heaviest transaction a send builds, as the standard lane counts it:
/// the node wallet's MAX_WALLET_TX_LANE_WEIGHT and the SDK's
/// tx.MaxTxLaneWeight.
const _bound = 100000;

/// The most inputs under [_bound] for the one to three outputs a send has.
const _most = 25;

/// What the builder says of a send over the bound, and what the send screen
/// reads to word its refusal.
const _refusal = 'TooManyInputs';

/// What the send screen says over 30 coins of 1 SOQ: 25 of them less the fee
/// of spending them, 24.75496 SOQ.
const _mostMessage =
    'This amount takes more of the payments this wallet received than one '
    'transaction can spend. The most you can send at once is 24.75496 SOQ.';

/// What the send screen says over 30 coins of 1 SOQ of an amount more than
/// all of them carry: not enough, and the most one send carries.
const _notEnoughMessage = 'Not enough for the amount plus the network fee. '
    'The most you can send at once is 24.75496 SOQ.';

/// What the send screen says when the most one send carries is under the
/// smallest amount a send carries, 0.01 SOQ.
const _tooSmallMessage = 'The payments this wallet received are too small '
    'to send the smallest amount (0.01 SOQ) in one transaction.';

/// The fee the builder prices for [inputs] inputs and two outputs at the
/// least rate, in shors: 1,000 a virtual byte, a quarter of the weight
/// rounded up, and one byte of margin.
int _feeAtFloor(int inputs) =>
    1000 * ((4 * (96 + 41 * inputs) + 2 + 3741 * inputs + 3) ~/ 4 + 1);

/// The weight of the serialized transaction [raw] as a node counts it in its
/// standard lane: four times the virtual size, the weight (three times the
/// bytes without the witness, plus all the bytes) over four, rounded up.
/// Measured on the bytes: each witness item is walked by its own length.
int _laneWeight(String raw) {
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
  return 4 * ((weight + 3) ~/ 4);
}

/// A builder over confirmed coins, behind a gateway that keeps every call it
/// is asked and what it is asked to broadcast.
class _Wallet {
  final parents = TestParents();
  final asked = <String>[];
  String? broadcast;

  late final RpcService rpc = RpcService(
    client: rpcMock((body) async {
      asked.add(body['method'] as String);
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

  /// [count] confirmed coins of [sat] shors each.
  Future<void> coins(int count, int sat,
      {AssetType asset = AssetType.soq}) async {
    for (var i = 0; i < count; i++) {
      final txid = parents.pay(sat, '5120${'bb' * 32}');
      await utxos.addUtxo(Utxo(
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
  }

  Future<String> send(int amountSat,
          {int maxFeeSat = 10 * _shorsPerSoq, AssetType asset = AssetType.soq}) =>
      builder.sendTransaction(
        toAddress: _address,
        amountSat: amountSat,
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _address,
        feePerKb: _floor,
        maxFeeSat: maxFeeSat,
        assetType: asset,
      );

  ParsedTx get sent => TxParser.parse(broadcast!);
}

/// A refusal that names the send as more than one transaction carries.
final _overTheBound = throwsA(
    isA<Exception>().having((e) => '$e', 'what it says', contains(_refusal)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('a SOQ send from 30 coins of 1 SOQ', () {
    Future<_Wallet> wallet() async {
      final w = _Wallet();
      await w.coins(30, _shorsPerSoq);
      return w;
    }

    // 25.5 SOQ and its fee take 26 coins, 29 SOQ takes 30.
    for (final amountSat in [255 * _shorsPerSoq ~/ 10, 29 * _shorsPerSoq]) {
      test('a send of ${amountSat / _shorsPerSoq} SOQ is refused before any '
          'request, and nothing is broadcast, kept or held', () async {
        final w = await wallet();

        await expectLater(w.send(amountSat), _overTheBound);

        expect(w.asked, isEmpty, reason: 'no parent read, no broadcast');
        expect(w.broadcast, isNull);
        expect(await w.utxos.pendingBroadcast(), isNull);
        expect(w.utxos.spendableSoq, hasLength(30),
            reason: 'no coin stays reserved for a send not made');
      });
    }

    test('control: a send that takes 25 coins goes out, its first output the '
        'amount, and weighs no more than the bound', () async {
      final w = await wallet();

      // 24 coins do not cover 24.5 SOQ and a fee; 25 do.
      await w.send(245 * _shorsPerSoq ~/ 10);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs.first.valueSat, 245 * _shorsPerSoq ~/ 10);
      expect(_laneWeight(w.broadcast!), lessThanOrEqualTo(_bound));
      expect(_laneWeight(w.broadcast!), 98012);
      expect(TxBuilder.laneWeightFor(inputCount: _most, outputCount: 2), 98012);
    });

    test('one coin more than the control spends would be over the bound',
        () async {
      final w = await wallet();
      await w.send(245 * _shorsPerSoq ~/ 10);
      final at25 = _laneWeight(w.broadcast!);

      final one = _Wallet();
      await one.coins(2, _shorsPerSoq);
      await one.send(_shorsPerSoq ~/ 2);
      final at1 = _laneWeight(one.broadcast!);
      expect(one.sent.inputs, hasLength(1));
      expect(one.sent.outputs, hasLength(2));
      // The node's own figures for this shape: 3,880 bytes, 1,073 vB.
      expect(one.broadcast!.length ~/ 2, 3880);
      expect(at1, 4 * 1073);

      // Each input adds the same bytes, so the 26th would add this much.
      final perInput = (at25 - at1) / 24;
      expect(at25 + perInput, greaterThan(_bound));
    });

    test('a send over the bound is refused whatever fee its caller allows',
        () async {
      final w = await wallet();

      await expectLater(
          w.send(29 * _shorsPerSoq, maxFeeSat: 1000 * _shorsPerSoq), _overTheBound);

      expect(w.asked, isEmpty);
      expect(w.broadcast, isNull);
    });

    test('the refusal names the coins the send takes and the most one '
        'transaction spends', () async {
      final w = await wallet();

      await expectLater(
        w.send(255 * _shorsPerSoq ~/ 10),
        throwsA(isA<Exception>().having((e) => '$e', 'what it says',
            allOf(contains('26'), contains('$_most')))),
      );
    });

    test('after the refusal a send that fits goes out from the same coins',
        () async {
      final w = await wallet();
      await expectLater(w.send(29 * _shorsPerSoq), _overTheBound);

      await w.send(245 * _shorsPerSoq ~/ 10);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs.first.valueSat, 245 * _shorsPerSoq ~/ 10);
    });

    test('no quote for a send over the bound, so no screen can approve it',
        () async {
      final w = await wallet();

      expect(
          w.builder.quoteSoqFee(amountSat: 255 * _shorsPerSoq ~/ 10, feePerKb: _floor),
          isNull);
      expect(w.builder.quoteSoqFee(amountSat: 29 * _shorsPerSoq, feePerKb: _floor),
          isNull);
    });

    test('control: the quote for a send that takes 25 coins stands', () async {
      final w = await wallet();

      final quote = w.builder
          .quoteSoqFee(amountSat: 245 * _shorsPerSoq ~/ 10, feePerKb: _floor);

      expect(quote, isNotNull);
      expect(quote!.inputCount, _most);
      expect(quote.feeSat, _feeAtFloor(_most));
    });

    test('the most one send carries is the 25 largest coins less their fee, '
        'the largest amount the wallet quotes', () async {
      final w = await wallet();

      final ceiling = w.builder.soqSendCeiling(feePerKb: _floor);

      expect(ceiling.mostSat, _most * _shorsPerSoq - _feeAtFloor(_most));
      expect(ceiling.mostSat, 2475496000);
      expect(ceiling.heldToWeight, isTrue,
          reason: 'the 30 coins would carry more in a heavier transaction');
      expect(ceiling.mostAtAnyWeightSat, 30 * _shorsPerSoq - _feeAtFloor(30));
      final atMost = w.builder
          .quoteSoqFee(amountSat: ceiling.mostSat, feePerKb: _floor);
      expect(atMost?.inputCount, _most);
      expect(
          w.builder
              .quoteSoqFee(amountSat: ceiling.mostSat + 1, feePerKb: _floor),
          isNull);
    });

    test('a send of the most goes out, the amount as handed and no change',
        () async {
      final w = await wallet();
      final most = w.builder.soqSendCeiling(feePerKb: _floor).mostSat;
      final quote = w.builder.quoteSoqFee(amountSat: most, feePerKb: _floor)!;

      await w.send(most, maxFeeSat: quote.feeSat);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs.map((o) => o.valueSat), [most]);
    });
  });

  group('the most one send carries', () {
    Future<SendCeiling> over(List<(int, int)> coins) async {
      final w = _Wallet();
      for (final (count, sat) in coins) {
        await w.coins(count, sat);
      }
      return w.builder.soqSendCeiling(feePerKb: _floor);
    }

    test('from three coins is all three less their fee, and the weight does '
        'not hold it down', () async {
      final ceiling = await over([(3, _shorsPerSoq)]);

      expect(ceiling.mostSat, 3 * _shorsPerSoq - _feeAtFloor(3));
      expect(ceiling.heldToWeight, isFalse);
    });

    test('from exactly 25 coins is all of them less their fee', () async {
      final ceiling = await over([(_most, _shorsPerSoq)]);

      expect(ceiling.mostSat, _most * _shorsPerSoq - _feeAtFloor(_most));
      expect(ceiling.heldToWeight, isFalse);
    });

    test('leaves out coins worth less than the fee their input adds, and '
        'forty of them beside two large coins are not the weight holding it '
        'down', () async {
      // An input adds about 976,000 shors of fee at the least rate.
      final ceiling = await over([(2, _shorsPerSoq), (40, 100000)]);

      expect(ceiling.mostSat, 2 * _shorsPerSoq - _feeAtFloor(2));
      expect(ceiling.heldToWeight, isFalse);
    });

    test('is nothing from no coins, or from coins under their own fee',
        () async {
      expect((await over([])).mostSat, 0);
      expect((await over([])).heldToWeight, isFalse);
      expect((await over([(30, 100000)])).mostSat, 0);
      expect((await over([(30, 100000)])).heldToWeight, isFalse);
    });
  });

  group('the weight the builder counts', () {
    test('is the bound the node wallet and the SDK hold, and 25 inputs fit '
        'it for one, two and three outputs', () {
      expect(TxBuilder.maxTxLaneWeight, _bound);
      for (final outputs in [1, 2, 3]) {
        expect(TxBuilder.maxInputsFor(outputs), _most);
        expect(
            TxBuilder.laneWeightFor(inputCount: _most, outputCount: outputs),
            lessThanOrEqualTo(_bound));
        expect(
            TxBuilder.laneWeightFor(
                inputCount: _most + 1, outputCount: outputs),
            greaterThan(_bound));
      }
    });

    test('is the weight of the bytes broadcast, for one output, two and '
        'three', () async {
      // One coin spent whole: the recipient's output alone.
      final whole = _Wallet();
      await whole.coins(1, _shorsPerSoq);
      await whole.send(_shorsPerSoq - _feeAtFloor(1));
      expect(whole.sent.outputs, hasLength(1));
      expect(TxBuilder.laneWeightFor(inputCount: 1, outputCount: 1),
          _laneWeight(whole.broadcast!));

      // One coin of two: the recipient and the change.
      final two = _Wallet();
      await two.coins(2, _shorsPerSoq);
      await two.send(_shorsPerSoq ~/ 2);
      expect(two.sent.inputs, hasLength(1));
      expect(two.sent.outputs, hasLength(2));
      expect(TxBuilder.laneWeightFor(inputCount: 1, outputCount: 2),
          _laneWeight(two.broadcast!));

      // USDSOQ: its recipient, its change and the fee coin's change.
      final usd = _Wallet();
      await usd.coins(3, _shorsPerSoq, asset: AssetType.usdsoq);
      await usd.coins(1, 10 * _shorsPerSoq);
      await usd.send(25 * _shorsPerSoq ~/ 10, asset: AssetType.usdsoq);
      expect(usd.sent.inputs, hasLength(4));
      expect(usd.sent.outputs, hasLength(3));
      expect(TxBuilder.laneWeightFor(inputCount: 4, outputCount: 3),
          _laneWeight(usd.broadcast!));
    });
  });

  test('control: large coins are taken first, so 30 small coins beside two '
      'large ones do not refuse a send the large ones cover', () async {
    final w = _Wallet();
    await w.coins(30, _shorsPerSoq ~/ 100);
    await w.coins(2, 50 * _shorsPerSoq);

    await w.send(60 * _shorsPerSoq);

    expect(w.sent.inputs, hasLength(2));
    expect(w.sent.outputs.first.valueSat, 60 * _shorsPerSoq);
  });

  group('a USDSOQ send', () {
    test('whose USDSOQ coins and fee coin together are 26 is refused before '
        'any request', () async {
      final w = _Wallet();
      await w.coins(30, _shorsPerSoq, asset: AssetType.usdsoq);
      await w.coins(1, 10 * _shorsPerSoq);

      // 24.5 USDSOQ takes 25 USDSOQ coins, and the fee one SOQ coin.
      await expectLater(
          w.send(245 * _shorsPerSoq ~/ 10, asset: AssetType.usdsoq), _overTheBound);

      expect(w.asked, isEmpty);
      expect(w.broadcast, isNull);
      expect(w.utxos.spendableUsdsoq, hasLength(30));
      expect(w.utxos.spendableSoq, hasLength(1));
    });

    test('control: 24 USDSOQ coins and the fee coin go out in three outputs '
        'under the bound', () async {
      final w = _Wallet();
      await w.coins(30, _shorsPerSoq, asset: AssetType.usdsoq);
      await w.coins(1, 10 * _shorsPerSoq);

      await w.send(235 * _shorsPerSoq ~/ 10, asset: AssetType.usdsoq);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs, hasLength(3));
      expect(w.sent.outputs.first.valueSat, 235 * _shorsPerSoq ~/ 10);
      expect(_laneWeight(w.broadcast!), lessThanOrEqualTo(_bound));
      expect(TxBuilder.laneWeightFor(inputCount: _most, outputCount: 3),
          _laneWeight(w.broadcast!));
    });
  });

  group('the send screen over 30 coins of 1 SOQ', () {
    /// [amount] typed in the open screen's amount field, and SEND tapped.
    Future<void> typeAndTap(WidgetTester tester, String amount) async {
      await tester.enterText(find.byType(TextField).at(0), amount);
      await tester.pump();

      final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
      await tester.ensureVisible(send);
      await tester.pump();
      await tester.tap(send);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    /// The screen over [coins] coins of [coinSat] shors, and [smallCoins] of
    /// [smallCoinSat] beside them, with [amount] typed and SEND tapped. The
    /// balance figure is what the coins hold, or [balanceSat] when the two
    /// differ.
    Future<({_Wallet w, _QuotingWallet wallet, FakeAuthService auth})> tapSend(
        WidgetTester tester, String amount,
        {int coins = 30,
        int coinSat = _shorsPerSoq,
        int smallCoins = 0,
        int smallCoinSat = 0,
        int? balanceSat,
        bool refuseAtSend = false}) async {
      SharedPreferences.setMockInitialValues({});
      final w = _Wallet();
      await w.coins(coins, coinSat);
      await w.coins(smallCoins, smallCoinSat);
      final wallet = _QuotingWallet(w,
          balanceSat:
              balanceSat ?? coins * coinSat + smallCoins * smallCoinSat,
          refuseAtSend: refuseAtSend);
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
      await typeAndTap(tester, amount);
      return (w: w, wallet: wallet, auth: auth);
    }

    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump(const Duration(minutes: 1));
    }

    for (final amount in ['25.5', '29']) {
      testWidgets('$amount SOQ is refused before the credential, and no send '
          'is made', (tester) async {
        final s = await tapSend(tester, amount);

        expect(s.auth.prompts, 0);
        expect(s.wallet.approvals, isEmpty);
        expect(s.w.broadcast, isNull);
        await leave(tester);
      });
    }

    for (final amount in ['25.5', '29']) {
      testWidgets('$amount SOQ is answered with the most one send carries',
          (tester) async {
        final s = await tapSend(tester, amount);

        expect(find.text(_mostMessage), findsOneWidget);
        expect(find.textContaining('Not enough'), findsNothing);
        expect(s.auth.prompts, 0);
        expect(s.w.broadcast, isNull);
        await leave(tester);
      });
    }

    // 31 SOQ is more than the 30 coins carry in any number of transactions.
    testWidgets('31 SOQ is answered as not enough, with the most one send '
        'carries', (tester) async {
      final s = await tapSend(tester, '31');

      expect(find.text(_notEnoughMessage), findsOneWidget);
      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // All 30 coins less the fee of spending them carry 29.70615 SOQ. Up to
    // that the coins cover the amount, in more of them than one transaction
    // spends; one shor more and they do not cover it.
    testWidgets('29.70615 SOQ, what all 30 coins carry, is answered with '
        'the most one send carries', (tester) async {
      final s = await tapSend(tester, '29.70615');

      expect(find.text(_mostMessage), findsOneWidget);
      expect(find.textContaining('Not enough'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    testWidgets('29.70615001 SOQ, one shor more than all 30 coins carry, is '
        'answered as not enough', (tester) async {
      final s = await tapSend(tester, '29.70615001');

      expect(find.text(_notEnoughMessage), findsOneWidget);
      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // The balance figure counts 10 SOQ while the wallet still holds 30 coins
    // of 1 SOQ, a coin list read before the balance moved. What 25 of them
    // carry, 24.75496 SOQ, is more than the balance covers, so the next tap
    // refuses it as an amount: it is not named.
    testWidgets('over a balance of 10 SOQ, 29 SOQ is not answered with a '
        'figure the balance does not cover', (tester) async {
      final s = await tapSend(tester, '29', balanceSat: 10 * _shorsPerSoq);

      expect(find.textContaining('24.75496'), findsNothing);
      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(
          find.text('Not enough for the amount plus the network fee. '
              'A smaller amount may fit.'),
          findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);

      // The figure left unnamed is refused when typed.
      await typeAndTap(tester, '24.75496');

      expect(find.textContaining('Not enough for the amount plus the network '
          'fee'), findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // Over the same coins and a balance of 10 SOQ, 31 SOQ is more than the
    // coins carry at any weight. The figure is left unnamed there as well.
    testWidgets('over a balance of 10 SOQ, 31 SOQ is not answered with a '
        'figure the balance does not cover', (tester) async {
      final s = await tapSend(tester, '31', balanceSat: 10 * _shorsPerSoq);

      expect(find.textContaining('24.75496'), findsNothing);
      expect(find.textContaining('Not enough for the amount plus the network '
          'fee'), findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // 25 coins of 1,020,160 shors carry exactly 0.01 SOQ less their fee, the
    // smallest amount a send carries, and all 30 carry 1,219,800 shors: the
    // most one send carries is named, and it is sent.
    testWidgets('0.011 SOQ over 30 coins of 1020160 shors is answered with '
        '0.01 SOQ as the most one send carries', (tester) async {
      final s = await tapSend(tester, '0.011', coinSat: 1020160);

      expect(
          find.text('This amount takes more of the payments this wallet '
              'received than one transaction can spend. The most you can '
              'send at once is 0.0100 SOQ.'),
          findsOneWidget);
      expect(find.text(_tooSmallMessage), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    testWidgets('0.01 SOQ over 30 coins of 1020160 shors asks the credential '
        'and is sent from 25 coins', (tester) async {
      final s = await tapSend(tester, '0.01', coinSat: 1020160);

      expect(find.text(_tooSmallMessage), findsNothing);
      expect(s.auth.prompts, 1);
      expect(s.w.sent.inputs, hasLength(_most));
      expect(s.w.sent.outputs.map((o) => o.valueSat), [1000000]);
      await leave(tester);
    });

    // 25 coins of 1,020,000 shors carry 996,000 less their fee, and 25 of
    // 985,000 carry 121,000: either is under the smallest amount a send
    // carries, so no figure is named.
    for (final (count, coinSat) in [(100, 1020000), (30, 985000)]) {
      testWidgets('0.01 SOQ over $count coins of $coinSat shors is answered '
          'as coins too small for one send, with no figure', (tester) async {
        final s = await tapSend(tester, '0.01', coins: count, coinSat: coinSat);

        expect(find.text(_tooSmallMessage), findsOneWidget);
        expect(find.textContaining('The most you can send'), findsNothing);
        expect(find.textContaining('Not enough'), findsNothing);
        expect(s.auth.prompts, 0);
        expect(s.w.broadcast, isNull);
        await leave(tester);
      });
    }

    testWidgets('the figure the message names is sent as typed, from 25 '
        'coins', (tester) async {
      final s = await tapSend(tester, '24.75496');

      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(s.auth.prompts, 1);
      expect(s.w.sent.inputs, hasLength(_most));
      expect(s.w.sent.outputs.map((o) => o.valueSat), [2475496000]);
      await leave(tester);
    });

    testWidgets('a refusal by the builder after the credential is named, and '
        'says nothing was sent', (tester) async {
      // The coins changed between the quote and the send.
      final s = await tapSend(tester, '24.5', refuseAtSend: true);

      expect(s.auth.prompts, 1);
      expect(
          find.text('This amount takes more of the payments this wallet '
              'received than one transaction can spend. Nothing was sent. '
              'Send a smaller amount.'),
          findsOneWidget);
      expect(find.textContaining('Transaction failed'), findsNothing);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    testWidgets('control: 24.5 SOQ asks the credential and is sent as typed',
        (tester) async {
      final s = await tapSend(tester, '24.5');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.sent.inputs, hasLength(_most));
      expect(s.w.sent.outputs.first.valueSat, 245 * _shorsPerSoq ~/ 10);
      await leave(tester);
    });

    testWidgets('control: over three coins, an amount the wallet does not '
        'hold is still answered as not enough', (tester) async {
      final s = await tapSend(tester, '5', coins: 3);

      expect(find.textContaining('Not enough for the amount plus the network '
          'fee'), findsOneWidget);
      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(s.auth.prompts, 0);
      await leave(tester);
    });

    // Three coins of 1 SOQ carry 2.96973 SOQ: all three less the fee of
    // spending them, 3,027,000 shors. The balance less the two-input fee the
    // screen stands on with no quote is 2.9795 SOQ, which no quote covers.
    testWidgets('over three coins, 5 SOQ is answered with what the three '
        'carry, and that figure asks the credential and is sent as typed',
        (tester) async {
      final s = await tapSend(tester, '5', coins: 3);

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is 2.96973 SOQ.'),
          findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);

      await typeAndTap(tester, '2.96973');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.sent.inputs, hasLength(3));
      expect(s.w.sent.outputs.map((o) => o.valueSat), [296973000]);
      await leave(tester);
    });

    // 25 coins of 1 SOQ and five of 0.001 SOQ. Each small coin is worth
    // less than the fee its input adds, so the weight is not what holds the
    // wallet down, and the most is the 25 less their fee. The balance less
    // the two-input fee is 24.9845 SOQ, which no quote covers.
    testWidgets('over 25 coins of 1 SOQ and five under the fee of their '
        'input, 25 SOQ is answered with what the 25 carry', (tester) async {
      final s = await tapSend(tester, '25',
          coins: 25, smallCoins: 5, smallCoinSat: 100000);

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is 24.75496 SOQ.'),
          findsOneWidget);
      expect(find.textContaining('than one transaction can spend'),
          findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // 30 coins of 0.009 SOQ, each worth less than the fee its input adds
    // (about 976,000 shors): no send from them covers its own fee. The
    // balance less the two-input fee is 0.2495 SOQ, which is not named.
    testWidgets('over coins each under the fee of its input, 0.05 SOQ is '
        'answered as not covering the fee, with no figure', (tester) async {
      final s = await tapSend(tester, '0.05', coinSat: 900000);

      expect(find.text('Not enough to cover the network fee.'),
          findsOneWidget);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });
  });

  group('through the wallet provider', () {
    final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
        as Map<String, dynamic>;
    final mnemonic = kat['mnemonic'] as String;
    final address = (kat['vectors'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((v) =>
            v['network'] == 'mainnet' && v['accountIndex'] == 0)['address']
        as String;

    late ProviderContainer container;
    late _Gateway gateway;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      HttpOverrides.global = _RefusingOverrides();
      secureStore['soq_mnemonic_v2'] = mnemonic;
      secureStore['soq_address_v2'] = address;
      secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
      secureStore['soq_account_index_v2'] = '0';
      secureStore['soq_backup_confirmed_v2'] = 'true';
      secureStore['soq_network_v2'] = SoqNetwork.mainnet.name;
      secureStore['soq_mainnet_switch_v1'] = 'kept';

      gateway = _Gateway(address, coins: 30, coinSat: _shorsPerSoq);
      // The services create their HTTP clients when the provider is built.
      container = http.runWithClient(() {
        final c = ProviderContainer();
        c.read(walletProvider);
        return c;
      }, () => gateway.client);
      for (var i = 0; i < 400; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        final s = container.read(walletProvider);
        if (!s.isLoading && s.blockHeight > 0) break;
      }
    });

    tearDown(() async {
      await container.read(walletProvider.notifier).wipeWallet();
      container.dispose();
      HttpOverrides.global = null;
    });

    test('a send over the bound is refused with nothing broadcast, no row in '
        'Activity and the balance as it was', () async {
      final wallet = container.read(walletProvider.notifier);
      expect(container.read(walletProvider).blockHeight, 777);
      expect(await wallet.refreshFeeRate(), _floor);
      final before = container.read(walletProvider);

      await expectLater(
        wallet.sendTransaction(
          toAddress: address,
          amountSat: 29 * _shorsPerSoq,
          feePerKb: _floor,
          maxFeeSat: 10 * _shorsPerSoq,
        ),
        _overTheBound,
      );

      expect(gateway.asked, isNot(contains('getrawtransaction')));
      expect(gateway.asked, isNot(contains('sendrawtransaction')));
      expect(gateway.broadcast, isNull);
      final after = container.read(walletProvider);
      expect(after.isLoading, isFalse);
      expect(after.pendingBalance, before.pendingBalance);
      expect(after.balance, before.balance);
      expect(after.recentTransactions, isEmpty);
    });

    test('no quote from the provider for a send over the bound', () async {
      final wallet = container.read(walletProvider.notifier);
      await wallet.refreshFeeRate();

      expect(wallet.quoteFee(amountSat: 29 * _shorsPerSoq), isNull);
      expect(wallet.quoteFee(amountSat: 245 * _shorsPerSoq ~/ 10)?.inputCount, _most);
    });

    test('the provider reads the most one send carries once it has a rate',
        () async {
      final wallet = container.read(walletProvider.notifier);
      expect(wallet.sendCeiling(), isNull, reason: 'no rate fetched yet');

      await wallet.refreshFeeRate();

      final ceiling = wallet.sendCeiling()!;
      expect(ceiling.mostSat, 2475496000);
      expect(ceiling.heldToWeight, isTrue);
      expect(wallet.quoteFee(amountSat: ceiling.mostSat)?.inputCount, _most);
      expect(wallet.quoteFee(amountSat: ceiling.mostSat + 1), isNull);
    });

    test('control: a send that takes 25 coins goes out through the provider '
        'with the amount as handed', () async {
      final wallet = container.read(walletProvider.notifier);
      await wallet.refreshFeeRate();
      final quote = wallet.quoteFee(amountSat: 245 * _shorsPerSoq ~/ 10)!;

      await wallet.sendTransaction(
        toAddress: address,
        amountSat: 245 * _shorsPerSoq ~/ 10,
        feePerKb: quote.feePerKb,
        maxFeeSat: quote.feeSat,
      );

      final tx = TxParser.parse(gateway.broadcast!);
      expect(tx.inputs, hasLength(_most));
      expect(tx.outputs.first.valueSat, 245 * _shorsPerSoq ~/ 10);
      expect(_laneWeight(gateway.broadcast!), lessThanOrEqualTo(_bound));
    });
  });
}

/// A wallet whose quote is the builder's own, from the coins [wallet] holds,
/// and whose send is the builder's, with the rate and the figure the screen
/// handed over kept in [approvals].
class _QuotingWallet extends MockWalletNotifier {
  _QuotingWallet(this.wallet,
      {required int balanceSat, this.refuseAtSend = false})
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

  /// Whether the send finds five more coins of 0.01 SOQ spent first, as a
  /// coin list that changed since the quote would have it.
  final bool refuseAtSend;

  @override
  FeeQuote? quoteFee({required int amountSat}) => wallet.builder.quoteSoqFee(
        amountSat: amountSat,
        feePerKb: _floor,
      );

  @override
  SendCeiling? sendCeiling() =>
      wallet.builder.soqSendCeiling(feePerKb: _floor);

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) {
    approvals.add((feePerKb!, maxFeeSat!));
    if (refuseAtSend) {
      throw const TooManyInputsException(inputCount: 26, maxInputs: 25);
    }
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

/// The REST bridge and the RPC endpoint in one: [coins] confirmed coins of
/// [coinSat] shors each for [address], tip 777 and the least rate for every
/// `estimatesmartfee`. Keeps each RPC method it is asked and the raw
/// transaction it is asked to broadcast.
class _Gateway {
  _Gateway(this.address, {required this.coins, required this.coinSat});

  final String address;
  final int coins;
  final int coinSat;
  final asked = <String>[];
  String? broadcast;
  final parents = TestParents();
  late final List<String> coinTxids = [
    for (var i = 0; i < coins; i++) parents.pay(coinSat, '5120${'bb' * 32}'),
  ];

  http.Response _ok(Object body) => http.Response(jsonEncode(body), 200);

  http.Client get client => MockClient((req) async {
        if (req.method == 'POST') {
          return answerRpc(req, (body) async {
            asked.add(body['method'] as String);
            switch (body['method']) {
              case 'estimatesmartfee':
                return _ok({
                  'result': {'feerate': _floor},
                  'error': null,
                });
              case 'getrawtransaction':
                return _ok(parents.answer(body['params'] as List));
              case 'sendrawtransaction':
                broadcast = (body['params'] as List).first as String;
                return _ok({'result': 'f' * 64, 'error': null});
              default:
                return _ok({'result': null, 'error': null});
            }
          });
        }
        final p = req.url.path;
        if (p == '/api/v2/multi-balance/$address') {
          return _ok({
            'soq': {
              'confirmed': coins * coinSat,
              'unconfirmed': 0,
              'confirmed_soq': coins * coinSat / _shorsPerSoq,
              'unconfirmed_soq': 0.0,
            }
          });
        }
        if (p == '/api/v2/tip') return _ok({'height': 777});
        if (p == '/api/v2/utxos/$address') {
          return _ok({
            'utxos': [
              for (final txid in coinTxids)
                {
                  'txid': txid,
                  'vout': 0,
                  'value_soq': coinSat / _shorsPerSoq,
                  'value': coinSat,
                  'height': 100,
                }
            ]
          });
        }
        if (p.startsWith('/api/v2/history/')) return _ok({'transactions': []});
        return http.Response('not found', 404);
      });
}

/// Refuses every request the app opens outside the mock client.
class _RefusingHttpClient implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      throw const SocketException('no network in tests');
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RefusingOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RefusingHttpClient();
}
