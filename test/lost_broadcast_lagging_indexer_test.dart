// The record of a broadcast whose reply was lost, against an indexer that
// lags and then follows the mempool: until it catches up it still lists the
// coins the first send spent and no change; once caught up it drops them and
// lists the first send's change, unconfirmed.
//
// A code from a proxy or a node still loading keeps the record, and the
// retry after the indexer catches up sends the same transaction again.

import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/balance_service.dart';
import 'package:soqushield/services/key_service.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

class _Gateway {
  _Gateway({required this.relayFirst});
  final bool relayFirst;

  final TestParents parents = TestParents();
  late final Map<String, int> coins = {
    for (var i = 1; i <= 3; i++)
      '${parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}')}:0': 100 * _shorsPerSoq,
  };
  final List<ParsedTx> relayed = [];
  final Set<String> _relayedHex = {};
  final Set<String> _spent = {};
  final Set<String> _spentAfterFirst = {};
  int broadcasts = 0;
  bool caughtUp = false;
  bool proxyErrorFirst = false;
  String? firstTxid;
  ParsedTx? firstTx;
  String changeScript = '';

  /// While true, the node answers every call with -28 (still loading).
  bool warmingUp = false;

  http.Client get client => MockClient((req) async {
        if (req.method == 'GET') {
          if (!req.url.path.contains('/utxos/')) {
            return http.Response('{}', 404);
          }
          return http.Response(
              json.encode({
                'utxos': [
                  for (final c in coins.entries)
                    if (!(caughtUp ? _spent : _spentAfterFirst).contains(c.key))
                      {
                        'txid': c.key.split(':').first,
                        'vout': 0,
                        'value': c.value,
                        'value_soq': c.value / _shorsPerSoq,
                        'height': 100,
                      },
                  if (caughtUp && firstTx != null)
                    for (var v = 0; v < firstTx!.outputs.length; v++)
                      if (hex.encode(firstTx!.outputs[v].scriptPubKey) ==
                          changeScript)
                        {
                          'txid': firstTxid,
                          'vout': v,
                          'value': firstTx!.outputs[v].valueSat,
                          'value_soq': firstTx!.outputs[v].valueSat / _shorsPerSoq,
                          'height': 0,
                        },
                ],
              }),
              200);
        }
        if (warmingUp) return _refusal(-28, 'Loading block index...');
        return answerRpc(req, (body) async {
          switch (body['method']) {
            case 'estimatesmartfee':
              return http.Response(
                  json.encode({
                    'result': {'feerate': 0.001},
                    'error': null
                  }),
                  200);
            case 'sendrawtransaction':
              broadcasts++;
              final raw = (body['params'] as List).first as String;
              if (_relayedHex.contains(raw)) {
                return _refusal(-27, 'transaction already in mempool');
              }
              final tx = TxParser.parse(raw);
              final spends = [
                for (final i in tx.inputs) '${i.prevTxid}:${i.prevVout}'
              ];
              if (spends.any(_spent.contains)) {
                return _refusal(-26, 'txn-mempool-conflict');
              }
              if (broadcasts == 1) {
                if (relayFirst) {
                  _spent.addAll(spends);
                  _relayedHex.add(raw);
                  relayed.add(tx);
                  firstTx = tx;
                }
                if (proxyErrorFirst) {
                  return _refusal(-32603, 'Proxy error: upstream timed out');
                }
                throw http.ClientException('Connection closed');
              }
              _spent.addAll(spends);
              _spentAfterFirst.addAll(spends);
              _relayedHex.add(raw);
              relayed.add(tx);
              return http.Response(
                  json.encode({'result': 'f' * 64, 'error': null}), 200);
            case 'getrawtransaction':
              final answer = parents.answer(body['params'] as List);
              return http.Response(
                  json.encode(answer), answer['error'] == null ? 200 : 500);
            default:
              return http.Response(
                  json.encode({'result': null, 'error': null}), 200);
          }
        });
      });

  static http.Response _refusal(int code, String message) => http.Response(
      json.encode({
        'result': null,
        'error': {'code': code, 'message': message},
      }),
      500);
}

class _Wallet {
  _Wallet(this.gateway)
      : rpc = RpcService(client: gateway.client, network: SoqNetwork.mainnet),
        balance =
            BalanceService(client: gateway.client, network: SoqNetwork.mainnet) {
    utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    builder = TxBuilder(rpc, utxos);
    recipient = KeyService().deriveAddress(
        Uint8List(WalletKeys.pubKeySize)..fillRange(0, 32, 7),
        SoqNetwork.mainnet);
  }

  final _Gateway gateway;
  final RpcService rpc;
  final BalanceService balance;
  late final UtxoService utxos;
  late final TxBuilder builder;
  late final String recipient;

  Future<Object?> send(String to, double amount) async {
    final List<Utxo> live = await balance.getUtxos(_address);
    await utxos.syncFromRemote(live);
    try {
      await builder.sendTransaction(
        toAddress: to,
        amountSat: (amount * _shorsPerSoq).round(),
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _address,
        assetType: AssetType.soq,
        confidential: false,
      );
      return null;
    } catch (e) {
      return e;
    }
  }

  int paidTo(String to) {
    final script = hex.encode(builder.scriptPubKeyForAddress(to));
    var paid = 0;
    for (final tx in gateway.relayed) {
      for (final out in tx.outputs) {
        if (hex.encode(out.scriptPubKey) == script) paid += out.valueSat;
      }
    }
    return paid;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('after a lost reply, a retry while the node answers -28 and a retry '
      'after the indexer lists the first send pay the recipient once',
      () async {
    final wallet = _Wallet(_Gateway(relayFirst: true));
    wallet.gateway.changeScript =
        hex.encode(wallet.builder.scriptPubKeyForAddress(_address));

    final first = await wallet.send(wallet.recipient, 50);
    expect('$first', contains('Network error'));
    final record = json.decode(secureStore['soq_pending_broadcast_mainnet']!)
        as Map<String, dynamic>;
    wallet.gateway.firstTxid = record['txid'] as String;

    wallet.gateway.warmingUp = true;
    final second = await wallet.send(wallet.recipient, 50);
    wallet.gateway.warmingUp = false;
    expect(secureStore['soq_pending_broadcast_mainnet'], isNotNull,
        reason: 'the -28 answer keeps the record of the relayed send '
            '(second: $second)');

    final third = await wallet.send(wallet.recipient, 50);
    wallet.gateway.caughtUp = true;
    // The person tries again only when the screen said the send failed.
    final fourth =
        third == null ? null : await wallet.send(wallet.recipient, 50);

    expect(wallet.paidTo(wallet.recipient), 50 * _shorsPerSoq,
        reason: 'third: ${third ?? 'success'}; fourth: '
            '${fourth ?? 'success'}; the recipient is paid by '
            '${wallet.gateway.relayed.length} transactions');
  });

  test('the first broadcast is relayed and the proxy answers a JSON-RPC '
      'error (-32603): the record stays and the retry pays the recipient once',
      () async {
    final wallet = _Wallet(_Gateway(relayFirst: true));
    wallet.gateway.proxyErrorFirst = true;
    wallet.gateway.changeScript =
        hex.encode(wallet.builder.scriptPubKeyForAddress(_address));

    final first = await wallet.send(wallet.recipient, 50);
    expect(wallet.gateway.relayed, hasLength(1));
    expect(secureStore['soq_pending_broadcast_mainnet'], isNotNull,
        reason: 'the proxy error keeps the record (first: $first)');
    wallet.gateway.caughtUp = true;
    wallet.gateway.firstTxid = 'ab' * 32; // the change is unconfirmed, never chosen

    final second = await wallet.send(wallet.recipient, 50);
    expect(wallet.paidTo(wallet.recipient), 50 * _shorsPerSoq,
        reason: 'first: $first; second: ${second ?? 'success'}; the '
            'recipient is paid by ${wallet.gateway.relayed.length} '
            'transactions');
  });
}
