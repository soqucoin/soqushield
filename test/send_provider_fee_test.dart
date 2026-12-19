// A send through the wallet provider pays the figure the screen quoted.
//
// The screen takes the provider's quote before the device credential and
// hands its rate and figure to WalletNotifier.sendTransaction. These cases
// run a real provider against one gateway whose rate or coin changes after
// the quote, and read the fee of the transaction the gateway was asked to broadcast.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';

import 'lite_test_support.dart';

const _shorsPerSoq = 100000000;

/// The least rate a send is priced at, in SOQ/kB of virtual size.
const _floor = 0.01;

/// The fee of one input and two outputs at [_floor]: 1,073 virtual bytes
/// and one of margin, at 1,000 shors each.
const _oneInputFeeSat = 1074000;
const _coinSat = 10 * _shorsPerSoq;

/// The REST bridge and the RPC endpoint in one: one confirmed coin, of 10 SOQ
/// until a case changes it, for [address], tip 777, and [rate] in SOQ/kB for every `estimatesmartfee`.
/// Keeps the raw transaction it is asked to broadcast.
class _Gateway {
  _Gateway(this.address);

  final String address;
  double rate = _floor;

  /// The gateway answers `estimatesmartfee` with no node behind it.
  bool rateFails = false;
  int feeRequests = 0;

  /// How many times the coin list was fetched.
  int utxoRequests = 0;
  String? broadcast;

  /// The method of every JSON-RPC call, in order.
  final asked = <String>[];
  int coinSat = _coinSat;
  final parents = TestParents();
  late String coinTxid = parents.pay(coinSat, parentSpk);

  /// The script of the coin's parent output. The builder checks the value it
  /// holds, not the script.
  final String parentSpk = '5120${'bb' * 32}';

  http.Response _ok(Object body) => http.Response(jsonEncode(body), 200);

  http.Client get client => MockClient((req) async {
        if (req.method == 'POST') {
          return answerRpc(req, (body) async {
            asked.add(body['method'] as String);
            switch (body['method']) {
              case 'estimatesmartfee':
                feeRequests++;
                if (rateFails) return http.Response('bad gateway', 502);
                return _ok({
                  'result': {'feerate': rate},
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
              'confirmed': _coinSat,
              'unconfirmed': 0,
              'confirmed_soq': _coinSat / _shorsPerSoq,
              'unconfirmed_soq': 0.0,
            }
          });
        }
        if (p == '/api/v2/tip') return _ok({'height': 777});
        if (p == '/api/v2/utxos/$address') {
          utxoRequests++;
          return _ok({
            'utxos': [
              {
                'txid': coinTxid,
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

  /// The fee of the broadcast transaction, in shors: its one coin less what
  /// it pays out.
  int? get feePaid {
    final raw = broadcast;
    if (raw == null) return null;
    final tx = TxParser.parse(raw);
    expect(tx.inputs.length, 1);
    return coinSat - tx.outputs.fold<int>(0, (s, o) => s + o.valueSat);
  }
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final mnemonic = kat['mnemonic'] as String;
  final address = (kat['vectors'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((v) => v['network'] == 'mainnet' && v['accountIndex'] == 0)[
          'address'] as String;

  late ProviderContainer container;
  late _Gateway gateway;

  setUp(() async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    secureStore['soq_mnemonic_v2'] = mnemonic;
    secureStore['soq_address_v2'] = address;
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = SoqNetwork.mainnet.name;
    secureStore['soq_mainnet_switch_v1'] = 'kept';

    gateway = _Gateway(address);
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

  test('a rate that rises after the quote does not raise the fee paid',
      () async {
    final wallet = container.read(walletProvider.notifier);
    expect(container.read(walletProvider).blockHeight, 777);

    // The screen: one rate request when it opens, then the quote at the tap.
    expect(await wallet.refreshFeeRate(), _floor);
    final quote = wallet.quoteFee(amountSat: _shorsPerSoq)!;
    expect(quote.feeSat, _oneInputFeeSat,
        reason: 'one input, two outputs, the least rate');

    // The gateway answers every later request a hundred times higher.
    gateway.rate = _floor * 100;
    final requestsAtQuote = gateway.feeRequests;

    await wallet.sendTransaction(
      toAddress: address,
      amountSat: _shorsPerSoq,
      feePerKb: quote.feePerKb,
      maxFeeSat: quote.feeSat,
    );

    expect(gateway.feeRequests, requestsAtQuote,
        reason: 'the send is priced at the rate the screen quoted at');
    expect(gateway.feePaid, quote.feeSat,
        reason: 'the screen quoted ${quote.feeSat} shors');
  });

  test('the balance shown after a send falls by the amount and the figure '
      'the send was bound to', () async {
    final wallet = container.read(walletProvider.notifier);
    expect(container.read(walletProvider).balance, 10.0);

    await wallet.refreshFeeRate();
    final quote = wallet.quoteFee(amountSat: _shorsPerSoq)!;
    await wallet.sendTransaction(
      toAddress: address,
      amountSat: _shorsPerSoq,
      feePerKb: quote.feePerKb,
      maxFeeSat: quote.feeSat,
    );

    // The send comes off in the pending figure alone, and Home shows the
    // balance with it.
    final s = container.read(walletProvider);
    final out = _shorsPerSoq + quote.feeSat;
    expect((s.displayBalance * _shorsPerSoq).round(), _coinSat - out,
        reason: 'the send took 1 SOQ and ${quote.feeSat} shors of fee');
    expect((s.pendingBalance * _shorsPerSoq).round(), -out);
  });

  test('a coin that changes after the quote does not raise the fee paid',
      () async {
    final wallet = container.read(walletProvider.notifier);
    expect(await wallet.refreshFeeRate(), _floor);
    final quote = wallet.quoteFee(amountSat: _shorsPerSoq)!;
    expect(quote.feeSat, _oneInputFeeSat);

    // At the send the quoted coin is gone and the gateway reports another,
    // whose change is under the dust threshold: the change becomes fee,
    // 50,000 shors above the quote and below TxBuilder.defaultMaxFeeSat.
    gateway.coinSat = _shorsPerSoq + quote.feeSat + 50000;
    gateway.coinTxid = gateway.parents.pay(gateway.coinSat, gateway.parentSpk);
    expect(quote.feeSat + 50000 < TxBuilder.defaultMaxFeeSat, isTrue);

    await expectLater(
      wallet.sendTransaction(
        toAddress: address,
        amountSat: _shorsPerSoq,
        feePerKb: quote.feePerKb,
        maxFeeSat: quote.feeSat,
      ),
      throwsA(isA<FeeAboveQuoteException>()),
    );
    expect(gateway.broadcast, isNull,
        reason: 'the screen showed ${quote.feeSat} shors');
  });

  test('a send carries the amount it was handed, to the shor, at any size',
      () async {
    final wallet = container.read(walletProvider.notifier);
    // One coin of 50,000,000 SOQ. From 33,554,432 SOQ (2^25) a binary
    // fraction no longer holds every shor.
    gateway.coinSat = 50000000 * _shorsPerSoq;
    gateway.coinTxid = gateway.parents.pay(gateway.coinSat, gateway.parentSpk);

    final txid = await wallet.sendTransaction(
      toAddress: address,
      amountSat: 4000000000003988,
      feePerKb: _floor,
      maxFeeSat: _oneInputFeeSat,
    );

    expect(TxParser.parse(gateway.broadcast!).outputs.first.valueSat,
        4000000000003988,
        reason: 'the value of the payee output, in shors');
    final row = container.read(walletProvider).recentTransactions.first;
    expect(row.txid, txid);
    expect(row.amount, 40000000.00003988,
        reason: 'the Activity row reads the amount sent');
  });

  test('a send that leaves under 0.01 SOQ of its coin pays the payee alone, '
      'at the fee the wallet quoted', () async {
    final wallet = container.read(walletProvider.notifier);
    await wallet.refreshFeeRate();

    // After the amount and the 1,074,000 shors the transaction is priced at,
    // the 10 SOQ coin has 500,000 shors left over.
    const amountSat = _coinSat - _oneInputFeeSat - 500000;
    final quote = wallet.quoteFee(amountSat: amountSat)!;
    expect(quote.feeSat, _oneInputFeeSat + 500000);

    await wallet.sendTransaction(
      toAddress: address,
      amountSat: amountSat,
      feePerKb: quote.feePerKb,
      maxFeeSat: quote.feeSat,
    );

    final outputs = TxParser.parse(gateway.broadcast!).outputs;
    expect(outputs.map((o) => o.valueSat), [amountSat]);
    expect(gateway.feePaid, quote.feeSat);
    // The pending figure is what the send takes off.
    expect((container.read(walletProvider).pendingBalance * _shorsPerSoq).round(),
        -_coinSat,
        reason: 'the amount and the fee quoted are the whole coin');
  });

  test('a send under 0.01 SOQ is refused before the recovery phrase is read, '
      'and nothing is asked of the node or broadcast', () async {
    final wallet = container.read(walletProvider.notifier);
    await wallet.refreshFeeRate();
    final quote = wallet.quoteFee(amountSat: 999999)!;
    gateway.asked.clear();
    gateway.utxoRequests = 0;
    secureStorageCalls.clear();

    await expectLater(
      wallet.sendTransaction(
        toAddress: address,
        amountSat: 999999,
        feePerKb: quote.feePerKb,
        maxFeeSat: quote.feeSat,
      ),
      throwsA(isA<Exception>().having(
          (e) => '$e', 'what it says', contains('AmountBelowMinimum'))),
    );

    expect(secureStorageCalls.where((call) => call.contains('mnemonic')),
        isEmpty,
        reason: 'no key is derived for a send that is not made');
    expect(gateway.utxoRequests, 0,
        reason: 'the refusal comes before the coin list is fetched');
    expect(gateway.asked, isNot(contains('getrawtransaction')),
        reason: 'no coin is checked against its parent');
    expect(gateway.asked, isNot(contains('sendrawtransaction')));
    expect(gateway.broadcast, isNull);
    final state = container.read(walletProvider);
    expect(state.isLoading, isFalse);
    expect(state.pendingBalance, 0);
    expect(state.recentTransactions, isEmpty);
  });

  test('control: a send of 0.01 SOQ reads the recovery phrase and is '
      'broadcast for that amount', () async {
    final wallet = container.read(walletProvider.notifier);
    await wallet.refreshFeeRate();
    final quote = wallet.quoteFee(amountSat: 1000000)!;
    secureStorageCalls.clear();

    await wallet.sendTransaction(
      toAddress: address,
      amountSat: 1000000,
      feePerKb: quote.feePerKb,
      maxFeeSat: quote.feeSat,
    );

    expect(secureStorageCalls.where((call) => call.contains('mnemonic')),
        isNotEmpty);
    expect(TxParser.parse(gateway.broadcast!).outputs.first.valueSat, 1000000);
  });

  group('the rate the wallet keeps for a send', () {
    // What the gateway answers, and the rate kept: no rate under 0.01 SOQ/kB,
    // the least a send is priced at.
    for (final (answer, kept) in [(-1.0, 0.01), (0.004, 0.01), (0.001, 0.01)]) {
      test('is 0.01 SOQ/kB when the node answers $answer, and the send pays '
          '1,074,000 shors', () async {
        final wallet = container.read(walletProvider.notifier);
        gateway.rate = answer;

        expect(await wallet.refreshFeeRate(), kept);
        final quote = wallet.quoteFee(amountSat: _shorsPerSoq)!;
        expect(quote.feePerKb, kept, reason: 'the rate the quote is priced at');
        expect(quote.feeSat, 1074000,
            reason: 'one input and two outputs are 1,073 virtual bytes');

        await wallet.sendTransaction(
          toAddress: address,
          amountSat: _shorsPerSoq,
          feePerKb: quote.feePerKb,
          maxFeeSat: quote.feeSat,
        );
        expect(gateway.feePaid, 1074000);
      });
    }

    test('is 0.01 SOQ/kB when the gateway does not answer', () async {
      final wallet = container.read(walletProvider.notifier);
      gateway.rateFails = true;

      expect(await wallet.refreshFeeRate(), 0.01);
      expect(wallet.quoteFee(amountSat: _shorsPerSoq)!.feeSat, 1074000);
    });

    test('is the node\'s rate when that is above 0.01 SOQ/kB, and the send '
        'pays it', () async {
      final wallet = container.read(walletProvider.notifier);
      gateway.rate = 0.02;

      expect(await wallet.refreshFeeRate(), 0.02);
      final quote = wallet.quoteFee(amountSat: _shorsPerSoq)!;
      expect(quote.feeSat, 2148000);

      await wallet.sendTransaction(
        toAddress: address,
        amountSat: _shorsPerSoq,
        feePerKb: quote.feePerKb,
        maxFeeSat: quote.feeSat,
      );
      expect(gateway.feePaid, 2148000);
    });
  });
}
