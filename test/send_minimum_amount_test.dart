// The least a send carries is the wallet's own floor, 0.01 SOQ, the node's
// soft dust limit.
//
// A node refuses as non-standard an address output under 279,500 shors, so
// a send of less fails at broadcast, after the credential. It takes a
// transaction from a peer only when the fee covers 1,000,000 shors more for
// each output under 1,000,000 shors (0.01 SOQ), which a send is not priced
// for: a send of 279,500 to 999,999 shors from one coin whose change is paid
// out, priced at the least rate, is taken by the node it is broadcast to and
// by none of its peers. One whose change under the limit is left as fee can pay that,
// and peers relay it; the floor refuses it too. A send under 0.01 SOQ is
// refused: by the send screen before the credential, and by the builder
// before any request and before anything is signed.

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

/// The least rate a send is priced at, in SOQ/kB of virtual size. One input
/// and two outputs pay 1,074,000 shors at it, two inputs 2,050,000.
const _floor = 0.01;

/// 0.01 SOQ, in shors.
const _least = 1000000;

/// What the builder says of an amount under the least, and what the send
/// screen reads to word its refusal.
const _refusal = 'AmountBelowMinimum';

/// What the send screen says when the typed amount and its fee do not fit
/// and 0.01 SOQ with its own fee does.
const _smallerMayFit =
    'Not enough for the amount plus the network fee. A smaller amount may '
    'fit.';

/// What the send screen says when the wallet holds shors it cannot spend
/// now (the balance with what the mempool moves counted is above what its
/// spendable coins hold) and the coins it can spend do not cover the amount.
const _notSpendableYet =
    'Part of this balance cannot be spent yet, and the rest does not cover '
    'this amount and the network fee. A payment can be spent once the '
    'network confirms it. Try again in a few minutes.';

/// The fee of a transaction of [inputs] inputs with a payee and a change
/// output at [_floor], in shors, as the builder prices it.
int _feeOf(int inputs) => TxBuilder.feeSatFor(
      feeRateSatPerKb: (_floor * _shorsPerSoq).round(),
      inputCount: inputs,
      outputCount: 2,
    );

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

  Future<void> coin(int sat,
      {AssetType asset = AssetType.soq, int confirmations = 6}) {
    final txid = parents.pay(sat, '5120${'bb' * 32}');
    return utxos.addUtxo(Utxo(
      txid: txid,
      vout: 0,
      value: sat / _shorsPerSoq,
      valueSat: sat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: confirmations,
      assetType: asset,
    ));
  }

  Future<String> send(int amountSat,
          {int? maxFeeSat, AssetType asset = AssetType.soq}) =>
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

  /// A SOQ send as the send screen makes it: the quote for [amountSat], then
  /// the send at the quote's rate, held to the quote's figure.
  Future<String> sendAtQuote(int amountSat) {
    final quote = builder.quoteSoqFee(amountSat: amountSat, feePerKb: _floor)!;
    return send(amountSat, maxFeeSat: quote.feeSat);
  }

  /// The value of each output of the broadcast transaction, in order.
  List<int> get outputs =>
      TxParser.parse(broadcast!).outputs.map((o) => o.valueSat).toList();
}

/// A refusal that names the amount as under the least.
final _belowTheLeast = throwsA(
    isA<Exception>().having((e) => '$e', 'what it says', contains(_refusal)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('a SOQ send from one coin of 10 SOQ', () {
    Future<_Wallet> wallet() async {
      final w = _Wallet();
      await w.coin(10 * _shorsPerSoq);
      return w;
    }

    // 1 and 99,999 are under the node's hard dust limit, 100,000 and 279,499
    // under its cost of an output, and a node refuses each at broadcast.
    // 279,500 and 999,999 it takes, and its peers do not.
    for (final amountSat in [1, 99999, 100000, 279499, 279500, 999999]) {
      test('a send of $amountSat shors is refused before any request, and '
          'nothing is broadcast or kept', () async {
        final w = await wallet();

        await expectLater(w.sendAtQuote(amountSat), _belowTheLeast);

        expect(w.asked, isEmpty,
            reason: 'no parent read, no fee asked, no broadcast');
        expect(w.broadcast, isNull);
        expect(await w.utxos.pendingBroadcast(), isNull);
      });
    }

    for (final amountSat in [_least, _least + 1]) {
      test('control: a send of $amountSat shors goes out, and its first '
          'output is the amount', () async {
        final w = await wallet();

        await w.sendAtQuote(amountSat);

        expect(w.outputs.first, amountSat);
      });
    }

    test('a send under the least is refused whatever fee its caller allows',
        () async {
      final w = await wallet();

      await expectLater(w.send(999999, maxFeeSat: 5 * _shorsPerSoq), _belowTheLeast);

      expect(w.asked, isEmpty);
      expect(w.broadcast, isNull);
    });

    test('the refusal names the least a send carries', () async {
      final w = await wallet();

      await expectLater(
        w.sendAtQuote(999999),
        throwsA(isA<Exception>().having(
            (e) => '$e', 'what it says', contains('$_least shors'))),
      );
    });
  });

  test('a USDSOQ send under 0.01 is refused before any request', () async {
    final w = _Wallet();
    await w.coin(_shorsPerSoq, asset: AssetType.usdsoq);
    await w.coin(10 * _shorsPerSoq);

    await expectLater(
      w.send(999999, maxFeeSat: _shorsPerSoq, asset: AssetType.usdsoq),
      _belowTheLeast,
    );

    expect(w.asked, isEmpty);
    expect(w.broadcast, isNull);
  });

  test('control: a USDSOQ send of 0.01 goes out, and its first output is the '
      'amount', () async {
    final w = _Wallet();
    await w.coin(_shorsPerSoq, asset: AssetType.usdsoq);
    await w.coin(10 * _shorsPerSoq);

    await w.send(_least, maxFeeSat: _shorsPerSoq, asset: AssetType.usdsoq);

    expect(w.outputs.first, _least);
  });

  group('the send screen', () {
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

    /// The screen over a wallet of [coins] coins (one unless given) of
    /// [coinSat] shors each (10 SOQ unless given) at [rate] SOQ/kB (the
    /// least rate unless given), whose balance figure is [balanceSat] (what
    /// the coins hold unless given), with [amount] typed and SEND tapped.
    /// [unconfirmed] are coins the tracker holds at no confirmations, as it
    /// holds a send's change until a block takes the send. [pendingSat] is
    /// what the mempool moves (nothing unless given): a send lowers it by
    /// its amount and fee while the balance figure still counts the coins
    /// it spent. [pendingSoq] is that figure as the indexer answered it,
    /// for an answer that is no number of shors.
    Future<({_Wallet w, _QuotingWallet wallet, FakeAuthService auth})> tapSend(
        WidgetTester tester, String amount,
        {int coinSat = 10 * _shorsPerSoq,
        int coins = 1,
        List<int> unconfirmed = const [],
        int? balanceSat,
        int pendingSat = 0,
        double? pendingSoq,
        double rate = _floor}) async {
      SharedPreferences.setMockInitialValues({});
      final w = _Wallet();
      for (var i = 0; i < coins; i++) {
        await w.coin(coinSat);
      }
      for (final sat in unconfirmed) {
        await w.coin(sat, confirmations: 0);
      }
      final wallet = _QuotingWallet(w,
          balanceSat: balanceSat ?? coins * coinSat,
          pendingSat: pendingSat,
          pendingSoq: pendingSoq,
          rate: rate);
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

    for (final amount in ['0.00999999', '0.002795', '0.00000001']) {
      testWidgets('$amount SOQ is refused before the credential, with the '
          'least a send carries, and no send is made', (tester) async {
        final s = await tapSend(tester, amount);

        expect(
            find.text('The smallest amount you can send is 0.01 SOQ.'),
            findsOneWidget);
        expect(s.auth.prompts, 0);
        expect(s.wallet.approvals, isEmpty);
        expect(s.w.broadcast, isNull);
        await leave(tester);
      });
    }

    // One coin of 0.012 SOQ: 0.01 and its fee do not fit, and what is left
    // after the fee is under 0.01, which the screen refuses. The refusal
    // names no amount under the least as one that can be sent.
    testWidgets('0.01 SOQ from a wallet of 0.012 SOQ is refused before the '
        'credential, and no amount under 0.01 is offered', (tester) async {
      final s = await tapSend(tester, '0.01', coinSat: 1200000);

      expect(
          find.text('The wallet holds too little to send the smallest amount '
              '(0.01 SOQ) and the network fee.'),
          findsOneWidget);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // One coin of 0.025 SOQ at the least rate. 0.02 has no quote. The coin
    // less its one-input fee (0.01074 SOQ) carries 0.01426 SOQ, and that
    // is named. The balance less the two-input fee the screen stands on
    // with no quote (0.0205 SOQ) is under 0.01, and is not what it can send.
    testWidgets('0.02 SOQ from a wallet of 0.025 SOQ is answered with what '
        'the coin carries, and that figure asks the credential and is sent '
        'as typed', (tester) async {
      final s = await tapSend(tester, '0.02', coinSat: 2500000);

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is 0.01426 SOQ.'),
          findsOneWidget);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);

      await typeAndTap(tester, '0.01426');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs, [1426000]);
      await leave(tester);
    });

    // A coin that carries exactly 0.01 SOQ less its one-input fee is named
    // as the most; one shor less carries under the least, and no figure is
    // named.
    testWidgets('0.02 SOQ from a wallet of 0.02074 SOQ names 0.0100 SOQ as '
        'the most, and 0.01 SOQ then asks the credential', (tester) async {
      final s = await tapSend(tester, '0.02', coinSat: 2074000);

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is 0.0100 SOQ.'),
          findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);

      await typeAndTap(tester, '0.01');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs, [_least]);
      await leave(tester);
    });

    testWidgets('0.02 SOQ from a wallet of 0.02073999 SOQ names no figure',
        (tester) async {
      final s = await tapSend(tester, '0.02', coinSat: 2073999);

      expect(find.textContaining('The most you can send'), findsNothing);
      expect(
          find.text('The wallet holds too little to send the smallest amount '
              '(0.01 SOQ) and the network fee.'),
          findsOneWidget);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // One coin of 0.15 SOQ at 0.1 SOQ/kB: the two-input fee (0.205 SOQ) is
    // more than the balance. The coin less its one-input fee (0.1074 SOQ)
    // carries 0.0426 SOQ, and that is named.
    testWidgets('0.2 SOQ from a wallet of 0.15 SOQ at 0.1 SOQ/kB is '
        'answered with what the coin carries, and that figure asks the '
        'credential and is sent as typed', (tester) async {
      final s = await tapSend(tester, '0.2', coinSat: 15000000, rate: 0.1);

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is 0.0426 SOQ.'),
          findsOneWidget);
      expect(find.textContaining('Not enough to cover the network fee'),
          findsNothing);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);

      await typeAndTap(tester, '0.0426');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs, [4260000]);
      await leave(tester);
    });

    // One coin of 0.11 SOQ at 0.1 SOQ/kB covers its one-input fee and
    // 0.0026 SOQ more, under the least a send carries. The fee is covered:
    // what the wallet holds is too little for the least with it.
    testWidgets('0.2 SOQ from a wallet of 0.11 SOQ at 0.1 SOQ/kB is told '
        'it holds too little, not that the fee is not covered',
        (tester) async {
      final s = await tapSend(tester, '0.2', coinSat: 11000000, rate: 0.1);

      expect(
          find.text('The wallet holds too little to send the smallest amount '
              '(0.01 SOQ) and the network fee.'),
          findsOneWidget);
      expect(find.textContaining('Not enough to cover the network fee'),
          findsNothing);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // One coin of 0.1 SOQ at 0.1 SOQ/kB is worth less than its one-input
    // fee.
    testWidgets('control: 0.2 SOQ from a wallet of 0.1 SOQ at 0.1 SOQ/kB '
        'says the fee is not covered', (tester) async {
      final s = await tapSend(tester, '0.2', coinSat: 10000000, rate: 0.1);

      expect(find.text('Not enough to cover the network fee.'),
          findsOneWidget);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // A balance figure under what the coins hold: two coins of 0.05 SOQ and
    // a balance of 0.025 SOQ. 0.06 has a quote, from both coins, and with
    // its two-input fee (0.0205 SOQ) is more than the balance; the balance
    // less that fee is under 0.01. 0.01 with its one-input fee (0.01074
    // SOQ) fits the balance: the screen names no figure and does not say
    // the wallet holds too little.
    testWidgets('control: an amount its quote covers and the balance does '
        'not, where 0.01 SOQ fits the balance, is answered with a smaller '
        'amount may fit, and 0.01 SOQ then asks the credential',
        (tester) async {
      final s = await tapSend(tester, '0.06',
          coinSat: 5000000, coins: 2, balanceSat: 2500000);

      expect(find.text(_smallerMayFit), findsOneWidget);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);

      await typeAndTap(tester, '0.01');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs.first, _least);
      await leave(tester);
    });

    // One coin of 100 SOQ, and 1 SOQ sent a moment ago: the tracker holds
    // the change alone, at no confirmations, the balance figure still reads
    // 100 SOQ until a block takes the send, and the pending figure is down
    // by the amount and the fee. The wallet is short of no fee and holds
    // plenty: it is told the balance is not spendable yet.
    testWidgets('5 SOQ from a wallet whose one coin is unconfirmed change is '
        'answered with a balance that cannot be spent yet, and no figure',
        (tester) async {
      final s = await tapSend(tester, '5',
          coins: 0,
          unconfirmed: [99 * _shorsPerSoq - _feeOf(1)],
          balanceSat: 100 * _shorsPerSoq,
          pendingSat: -(_shorsPerSoq + _feeOf(1)));

      expect(find.text(_notSpendableYet), findsOneWidget);
      expect(find.textContaining('cover the network fee'), findsNothing);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // The same with a confirmed coin of 0.012 SOQ beside the change: the
    // coin carries under 0.01 SOQ, and the wallet is not said to hold too
    // little.
    testWidgets('5 SOQ from a small coin beside unconfirmed change is '
        'answered with a balance that cannot be spent yet, and the wallet is '
        'not said to hold too little', (tester) async {
      final s = await tapSend(tester, '5',
          coinSat: 1200000,
          unconfirmed: [99 * _shorsPerSoq - _feeOf(1)],
          balanceSat: 100 * _shorsPerSoq + 1200000,
          pendingSat: -(_shorsPerSoq + _feeOf(1)));

      expect(find.text(_notSpendableYet), findsOneWidget);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // One coin of 100 SOQ sent whole, with no change: the tracker holds no
    // coin, the balance figure still reads 100 SOQ until a block takes the
    // send, and the pending figure is down by all of it. The wallet holds
    // nothing and nothing becomes spendable: it is not told to try again.
    testWidgets('5 SOQ from a wallet whose one coin was sent whole is '
        'answered with the fee not covered, and not with a balance that '
        'cannot be spent yet', (tester) async {
      final s = await tapSend(tester, '5',
          coins: 0, balanceSat: 100 * _shorsPerSoq, pendingSat: -100 * _shorsPerSoq);

      expect(find.text('Not enough to cover the network fee.'), findsOneWidget);
      expect(find.text(_notSpendableYet), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // The same send with a confirmed coin of 0.012 SOQ left: every coin the
    // wallet holds is spendable, and they are too small.
    testWidgets('5 SOQ from a small coin left after another was sent whole '
        'is answered with a wallet that holds too little, and not with a '
        'balance that cannot be spent yet', (tester) async {
      final s = await tapSend(tester, '5',
          coinSat: 1200000,
          balanceSat: 100 * _shorsPerSoq + 1200000,
          pendingSat: -100 * _shorsPerSoq);

      expect(
          find.text('The wallet holds too little to send the smallest amount '
              '(0.01 SOQ) and the network fee.'),
          findsOneWidget);
      expect(find.text(_notSpendableYet), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // A confirmed coin of 0.012 SOQ and a payment of 5 SOQ on its way in:
    // the balance figure is the confirmed coin, and the pending figure the
    // payment. The wallet is not said to hold too little.
    testWidgets('1 SOQ from a small coin beside a payment on its way in is '
        'answered with a balance that cannot be spent yet', (tester) async {
      final s = await tapSend(tester, '1',
          coinSat: 1200000,
          unconfirmed: [5 * _shorsPerSoq],
          balanceSat: 1200000,
          pendingSat: 5 * _shorsPerSoq);

      expect(find.text(_notSpendableYet), findsOneWidget);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // A wallet whose first payment, 5 SOQ, has no confirmation: the balance
    // figure is nothing and the pending figure is the payment. It is told
    // the balance cannot be spent yet, not that it has none.
    testWidgets('1 SOQ from a wallet whose only payment is on its way in is '
        'answered with a balance that cannot be spent yet', (tester) async {
      final s = await tapSend(tester, '1',
          coins: 0,
          unconfirmed: [5 * _shorsPerSoq],
          balanceSat: 0,
          pendingSat: 5 * _shorsPerSoq);

      expect(find.text(_notSpendableYet), findsOneWidget);
      expect(find.text('Insufficient SOQ balance'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    testWidgets('control: 1 SOQ from a wallet that holds nothing, with '
        'nothing on its way in, is answered with an insufficient balance',
        (tester) async {
      final s = await tapSend(tester, '1', coins: 0, balanceSat: 0);

      expect(find.text('Insufficient SOQ balance'), findsOneWidget);
      expect(find.text(_notSpendableYet), findsNothing);
      expect(s.auth.prompts, 0);
      await leave(tester);
    });

    // A pending figure that is no number of shors, as an indexer could
    // answer: the tap still gets its answer, from the balance figure and
    // the coins, and the wallet is not told to try again.
    for (final pending in [double.infinity, double.negativeInfinity, 2e300]) {
      testWidgets('20 SOQ from a coin of 10 SOQ under a pending figure of '
          '$pending names what the coin carries', (tester) async {
        final s = await tapSend(tester, '20', pendingSoq: pending);

        expect(tester.takeException(), isNull);
        expect(
            find.text('Not enough for the amount plus the network fee. '
                'The most you can send is '
                '${formatShors(10 * _shorsPerSoq - _feeOf(1))} SOQ.'),
            findsOneWidget);
        expect(find.text(_notSpendableYet), findsNothing);
        expect(s.auth.prompts, 0);
        await leave(tester);
      });
    }

    testWidgets('1 SOQ from a wallet with nothing confirmed under a pending '
        'figure of infinity is answered with an insufficient balance',
        (tester) async {
      final s = await tapSend(tester, '1',
          coins: 0, balanceSat: 0, pendingSoq: double.infinity);

      expect(tester.takeException(), isNull);
      expect(find.text('Insufficient SOQ balance'), findsOneWidget);
      expect(s.auth.prompts, 0);
      await leave(tester);
    });

    // A balance figure of 50 SOQ over a tracker with no coin, as when the
    // balance was answered and the list of coins was not.
    testWidgets('5 SOQ from a balance figure with no coin behind it is '
        'answered with a balance that cannot be spent yet', (tester) async {
      final s = await tapSend(tester, '5', coins: 0, balanceSat: 50 * _shorsPerSoq);

      expect(find.text(_notSpendableYet), findsOneWidget);
      expect(find.textContaining('cover the network fee'), findsNothing);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.w.broadcast, isNull);
      await leave(tester);
    });

    // A confirmed coin of 3 SOQ beside the unconfirmed change of a send of
    // 4 SOQ from a coin of 100 SOQ: what the confirmed coin carries is
    // named, and is sent as typed.
    testWidgets('control: 5 SOQ from a coin of 3 SOQ beside unconfirmed '
        'change names what the coin carries, and that figure is sent as '
        'typed', (tester) async {
      final most = 3 * _shorsPerSoq - _feeOf(1);
      final s = await tapSend(tester, '5',
          coinSat: 3 * _shorsPerSoq,
          unconfirmed: [96 * _shorsPerSoq - _feeOf(1)],
          balanceSat: 103 * _shorsPerSoq,
          pendingSat: -(4 * _shorsPerSoq + _feeOf(1)));

      expect(
          find.text('Not enough for the amount plus the network fee. '
              'The most you can send is ${formatShors(most)} SOQ.'),
          findsOneWidget);
      expect(find.text(_notSpendableYet), findsNothing);
      expect(s.auth.prompts, 0);

      await typeAndTap(tester, formatShors(most));

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs, [most]);
      await leave(tester);
    });

    // The tracker holds a coin the balance figure does not count: two coins
    // of 1 SOQ under a balance figure of 1 SOQ. What the two coins carry is
    // more than the balance covers, and the next tap would refuse it. The
    // figure named is under the balance, and the next tap takes it.
    testWidgets('5 SOQ from coins that hold more than the balance figure '
        'names a figure the balance covers, and that figure asks the '
        'credential and is sent as typed', (tester) async {
      final overCoins = 2 * _shorsPerSoq - _feeOf(2);
      final s = await tapSend(tester, '5',
          coinSat: _shorsPerSoq, coins: 2, balanceSat: _shorsPerSoq);

      final said = tester
          .widgetList<Text>(find.textContaining('The most you can send is '))
          .single
          .data!;
      final figure =
          RegExp(r'is (\d+\.\d+) SOQ\.$').firstMatch(said)!.group(1)!;
      final named = readAmount(figure).shors!;
      // The balance less a standing fee: under the balance, and by no more
      // than two two-input fees.
      expect(named, lessThan(_shorsPerSoq));
      expect(named, greaterThan(_shorsPerSoq - 2 * _feeOf(2)));
      expect(find.textContaining(formatShors(overCoins)), findsNothing);
      expect(s.auth.prompts, 0);
      expect(s.wallet.approvals, isEmpty);

      await typeAndTap(tester, figure);

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs.first, named);
      await leave(tester);
    });

    // The same coins under a balance figure that covers 0.01 SOQ with its
    // one-input fee and 1,000 shors more: the balance less the standing
    // two-input fee is under 0.01 SOQ, so no figure is named, and 0.01 SOQ
    // fits.
    testWidgets('5 SOQ from coins that hold more than a balance figure near '
        '0.01 SOQ names no figure, and 0.01 SOQ then asks the credential',
        (tester) async {
      final s = await tapSend(tester, '5',
          coinSat: _shorsPerSoq, coins: 2, balanceSat: _least + _feeOf(1) + 1000);

      expect(find.text(_smallerMayFit), findsOneWidget);
      expect(find.textContaining('The most you can send'), findsNothing);
      expect(s.auth.prompts, 0);

      await typeAndTap(tester, '0.01');

      expect(s.auth.prompts, 1);
      expect(s.w.outputs.first, _least);
      await leave(tester);
    });

    // The line between a wallet that holds too little and one that does not
    // cover the fee, to the shor: a coin worth the fee of its input carries
    // nothing, and one shor more carries one shor.
    testWidgets('0.02 SOQ from a coin worth the fee of its input is answered '
        'with the fee not covered, and from one shor more with a wallet '
        'that holds too little', (tester) async {
      var s = await tapSend(tester, '0.02', coinSat: _feeOf(1));

      expect(find.text('Not enough to cover the network fee.'), findsOneWidget);
      expect(find.textContaining('holds too little'), findsNothing);
      expect(s.auth.prompts, 0);
      await leave(tester);

      s = await tapSend(tester, '0.02', coinSat: _feeOf(1) + 1);

      expect(
          find.text('The wallet holds too little to send the smallest amount '
              '(0.01 SOQ) and the network fee.'),
          findsOneWidget);
      expect(find.text('Not enough to cover the network fee.'), findsNothing);
      expect(s.auth.prompts, 0);
      await leave(tester);
    });

    testWidgets('control: 0.01 SOQ asks the credential and is sent as typed',
        (tester) async {
      final s = await tapSend(tester, '0.01');

      expect(find.textContaining('The smallest amount'), findsNothing);
      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.outputs.first, _least);
      await leave(tester);
    });
  });
}

/// A wallet whose rate is [rate], whose quote and whose most for one send
/// are the builder's own at that rate, as the provider reads them, from the
/// coins [wallet] holds, and whose send is the builder's, with
/// the rate and the figure the screen handed over kept in [approvals].
class _QuotingWallet extends MockWalletNotifier {
  _QuotingWallet(this.wallet,
      {required int balanceSat,
      int pendingSat = 0,
      double? pendingSoq,
      this.rate = _floor})
      : super(WalletState(
          balance: balanceSat / _shorsPerSoq,
          pendingBalance: pendingSoq ?? pendingSat / _shorsPerSoq,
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
  final double rate;
  final approvals = <(double, int)>[];

  @override
  Future<double> refreshFeeRate() async => rate;

  @override
  FeeQuote? quoteFee({required int amountSat}) => wallet.builder.quoteSoqFee(
        amountSat: amountSat,
        feePerKb: rate,
      );

  @override
  SendCeiling? sendCeiling() => wallet.builder.soqSendCeiling(feePerKb: rate);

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
