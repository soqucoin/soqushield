// The history row a send writes, against the gateway's reply.
//
// The provider lists a send under the id the builder hands back. When the
// history already holds a row under that id, that row becomes the send
// (wallet_provider.dart, _sendLocked): a sync may list a send before the
// builder returns. This case runs a real provider, answers the broadcast
// with the id of a receipt the history already lists, and checks that the
// receipt stays a receipt and the send gets its own row.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/tx_parser.dart';

import 'lite_test_support.dart';

const _shorsPerSoq = 100000000;
const _coinSat = 10 * _shorsPerSoq;

/// The REST bridge and the RPC endpoint in one: one confirmed coin of 10 SOQ
/// for [address], its transaction listed in the history, and tip 777. Answers
/// every broadcast with the id of that transaction and keeps what it was
/// asked to broadcast.
class _Gateway {
  _Gateway(this.address);

  final String address;
  final parents = TestParents();
  String? broadcast;

  /// The transaction of the coin. The builder reads the coin's value from
  /// it, and the history lists it as a receipt.
  late final String coinTxid = parents.pay(_coinSat, '5120${'bb' * 32}');

  http.Response _ok(Object body) => http.Response(jsonEncode(body), 200);

  http.Client get client => MockClient((req) async {
        if (req.method == 'POST') {
          return answerRpc(req, (body) async {
            switch (body['method']) {
              case 'estimatesmartfee':
                return _ok({
                  'result': {'feerate': 0.001},
                  'error': null,
                });
              case 'getrawtransaction':
                return _ok(parents.answer(body['params'] as List));
              case 'sendrawtransaction':
                broadcast = (body['params'] as List).first as String;
                return _ok({'result': coinTxid, 'error': null});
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
          return _ok({
            'utxos': [
              {
                'txid': coinTxid,
                'vout': 0,
                'value_soq': _coinSat / _shorsPerSoq,
                'value': _coinSat,
                'height': 100,
              }
            ]
          });
        }
        if (p == '/api/v2/history/$address') {
          return _ok({
            'transactions': [
              {'txid': coinTxid, 'height': 100, 'confirmed': true}
            ]
          });
        }
        // The raw transaction of a listed id is not served, so the sync
        // lists the receipt from its live coin.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final mnemonic = kat['mnemonic'] as String;
  String mainnetAddress(int account) => (kat['vectors'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((v) =>
          v['network'] == 'mainnet' &&
          v['accountIndex'] == account)['address'] as String;
  final address = mainnetAddress(0);
  final recipient = mainnetAddress(1);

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

  test('a reply that is the id of a listed receipt leaves the receipt as it '
      'is and lists the send under its own id', () async {
    final wallet = container.read(walletProvider.notifier);
    await wallet.refreshBalance();
    List<WalletTransaction> rows() =>
        container.read(walletProvider).recentTransactions;
    expect(rows().map((t) => (t.txid, t.type, t.amount)),
        [(gateway.coinTxid, TxType.received, 10.0)],
        reason: 'the history lists the coin as a receipt before the send');

    final id = await wallet.sendTransaction(toAddress: recipient, amountSat: _shorsPerSoq);

    expect(gateway.broadcast, isNotNull);
    final sendId = TxParser.parse(gateway.broadcast!).txid;
    final receipt = rows().singleWhere((t) => t.txid == gateway.coinTxid);
    expect((receipt.type, receipt.amount), (TxType.received, 10.0),
        reason: 'the gateway answered the broadcast with the id of the '
            'receipt of 10.0, and that row now reads ${receipt.type.name} '
            '${receipt.amount}');
    expect(id, sendId);
    expect(rows().map((t) => (t.txid, t.type, t.amount)), [
      (sendId, TxType.sent, 1.0),
      (gateway.coinTxid, TxType.received, 10.0),
    ]);
    expect(container.read(walletProvider).displayBalance, lessThan(9.0),
        reason: 'the balance shown falls by the amount and the fee bound');
  });
}
