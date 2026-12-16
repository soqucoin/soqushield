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
const _koinu = 100000000;
const _floor = 0.001;

/// The heaviest transaction a send builds, as the standard lane counts it:
/// the node wallet's MAX_WALLET_TX_LANE_WEIGHT and the SDK's
/// tx.MaxTxLaneWeight.
const _bound = 100000;

/// The most inputs under [_bound] for the one to three outputs a send has.
const _most = 25;

/// What the builder says of a send over the bound, and what the send screen
/// reads to word its refusal.
const _refusal = 'TooManyInputs';

/// The fee the builder prices for [inputs] inputs and two outputs at the
/// relay floor, in koinu.
int _feeAtFloor(int inputs) => ((10 + inputs * 3750 + 2 * 34) * 100).ceil();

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

  /// [count] confirmed coins of [sat] koinu each.
  Future<void> coins(int count, int sat,
      {AssetType asset = AssetType.soq}) async {
    for (var i = 0; i < count; i++) {
      final txid = parents.pay(sat, '5120${'bb' * 32}');
      await utxos.addUtxo(Utxo(
        txid: txid,
        vout: 0,
        value: sat / _koinu,
        valueSat: sat,
        scriptPubKey: '5120${'bb' * 32}',
        address: _address,
        confirmations: 6,
        assetType: asset,
      ));
    }
  }

  Future<String> send(int amountSat,
          {int maxFeeSat = 10 * _koinu, AssetType asset = AssetType.soq}) =>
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
      await w.coins(30, _koinu);
      return w;
    }

    // 25.5 SOQ and its fee take 26 coins, 29 SOQ takes 30.
    for (final amountSat in [255 * _koinu ~/ 10, 29 * _koinu]) {
      test('a send of ${amountSat / _koinu} SOQ is refused before any '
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
      await w.send(245 * _koinu ~/ 10);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs.first.valueSat, 245 * _koinu ~/ 10);
      expect(_laneWeight(w.broadcast!), lessThanOrEqualTo(_bound));
      expect(_laneWeight(w.broadcast!), 98012);
    });

    test('one coin more than the control spends would be over the bound',
        () async {
      final w = await wallet();
      await w.send(245 * _koinu ~/ 10);
      final at25 = _laneWeight(w.broadcast!);

      final one = _Wallet();
      await one.coins(2, _koinu);
      await one.send(_koinu ~/ 2);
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
          w.send(29 * _koinu, maxFeeSat: 1000 * _koinu), _overTheBound);

      expect(w.asked, isEmpty);
      expect(w.broadcast, isNull);
    });

    test('the refusal names the coins the send takes and the most one '
        'transaction spends', () async {
      final w = await wallet();

      await expectLater(
        w.send(255 * _koinu ~/ 10),
        throwsA(isA<Exception>().having((e) => '$e', 'what it says',
            allOf(contains('26'), contains('$_most')))),
      );
    });

    test('after the refusal a send that fits goes out from the same coins',
        () async {
      final w = await wallet();
      await expectLater(w.send(29 * _koinu), _overTheBound);

      await w.send(245 * _koinu ~/ 10);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs.first.valueSat, 245 * _koinu ~/ 10);
    });

    test('no quote for a send over the bound, so no screen can approve it',
        () async {
      final w = await wallet();

      expect(
          w.builder.quoteSoqFee(amountSat: 255 * _koinu ~/ 10, feePerKb: _floor),
          isNull);
      expect(w.builder.quoteSoqFee(amountSat: 29 * _koinu, feePerKb: _floor),
          isNull);
    });

    test('control: the quote for a send that takes 25 coins stands', () async {
      final w = await wallet();

      final quote = w.builder
          .quoteSoqFee(amountSat: 245 * _koinu ~/ 10, feePerKb: _floor);

      expect(quote, isNotNull);
      expect(quote!.inputCount, _most);
      expect(quote.feeSat, _feeAtFloor(_most));
    });
  });

  test('control: large coins are taken first, so 30 small coins beside two '
      'large ones do not refuse a send the large ones cover', () async {
    final w = _Wallet();
    await w.coins(30, _koinu ~/ 100);
    await w.coins(2, 50 * _koinu);

    await w.send(60 * _koinu);

    expect(w.sent.inputs, hasLength(2));
    expect(w.sent.outputs.first.valueSat, 60 * _koinu);
  });

  group('a USDSOQ send', () {
    test('whose USDSOQ coins and fee coin together are 26 is refused before '
        'any request', () async {
      final w = _Wallet();
      await w.coins(30, _koinu, asset: AssetType.usdsoq);
      await w.coins(1, 10 * _koinu);

      // 24.5 USDSOQ takes 25 USDSOQ coins, and the fee one SOQ coin.
      await expectLater(
          w.send(245 * _koinu ~/ 10, asset: AssetType.usdsoq), _overTheBound);

      expect(w.asked, isEmpty);
      expect(w.broadcast, isNull);
      expect(w.utxos.spendableUsdsoq, hasLength(30));
      expect(w.utxos.spendableSoq, hasLength(1));
    });

    test('control: 24 USDSOQ coins and the fee coin go out in three outputs '
        'under the bound', () async {
      final w = _Wallet();
      await w.coins(30, _koinu, asset: AssetType.usdsoq);
      await w.coins(1, 10 * _koinu);

      await w.send(235 * _koinu ~/ 10, asset: AssetType.usdsoq);

      expect(w.sent.inputs, hasLength(_most));
      expect(w.sent.outputs, hasLength(3));
      expect(w.sent.outputs.first.valueSat, 235 * _koinu ~/ 10);
      expect(_laneWeight(w.broadcast!), lessThanOrEqualTo(_bound));
    });
  });

  group('the send screen over 30 coins of 1 SOQ', () {
    /// The screen with [amount] typed and SEND tapped.
    Future<({_Wallet w, _QuotingWallet wallet, FakeAuthService auth})> tapSend(
        WidgetTester tester, String amount) async {
      SharedPreferences.setMockInitialValues({});
      final w = _Wallet();
      await w.coins(30, _koinu);
      final wallet = _QuotingWallet(w, balanceSat: 30 * _koinu);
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
      await tester.enterText(find.byType(TextField).at(0), amount);
      await tester.pump();

      final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
      await tester.ensureVisible(send);
      await tester.pump();
      await tester.tap(send);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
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

    testWidgets('control: 24.5 SOQ asks the credential and is sent as typed',
        (tester) async {
      final s = await tapSend(tester, '24.5');

      expect(s.auth.prompts, 1);
      expect(s.wallet.approvals, hasLength(1));
      expect(s.w.sent.inputs, hasLength(_most));
      expect(s.w.sent.outputs.first.valueSat, 245 * _koinu ~/ 10);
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

      gateway = _Gateway(address, coins: 30, coinSat: _koinu);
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
          amountSat: 29 * _koinu,
          feePerKb: _floor,
          maxFeeSat: 10 * _koinu,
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

      expect(wallet.quoteFee(amountSat: 29 * _koinu), isNull);
      expect(wallet.quoteFee(amountSat: 245 * _koinu ~/ 10)?.inputCount, _most);
    });

    test('control: a send that takes 25 coins goes out through the provider '
        'with the amount as handed', () async {
      final wallet = container.read(walletProvider.notifier);
      await wallet.refreshFeeRate();
      final quote = wallet.quoteFee(amountSat: 245 * _koinu ~/ 10)!;

      await wallet.sendTransaction(
        toAddress: address,
        amountSat: 245 * _koinu ~/ 10,
        feePerKb: quote.feePerKb,
        maxFeeSat: quote.feeSat,
      );

      final tx = TxParser.parse(gateway.broadcast!);
      expect(tx.inputs, hasLength(_most));
      expect(tx.outputs.first.valueSat, 245 * _koinu ~/ 10);
      expect(_laneWeight(gateway.broadcast!), lessThanOrEqualTo(_bound));
    });
  });
}

/// A wallet whose quote is the builder's own, from the coins [wallet] holds,
/// and whose send is the builder's, with the rate and the figure the screen
/// handed over kept in [approvals].
class _QuotingWallet extends MockWalletNotifier {
  _QuotingWallet(this.wallet, {required int balanceSat})
      : super(WalletState(
          balance: balanceSat / _koinu,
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

/// The REST bridge and the RPC endpoint in one: [coins] confirmed coins of
/// [coinSat] koinu each for [address], tip 777 and the relay floor for every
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
              'confirmed_soq': coins * coinSat / _koinu,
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
                  'value_soq': coinSat / _koinu,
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
