// What the node's answers do to the record of a broadcast whose reply was
// lost.
//
// The record goes only when the node read the bytes and refused them. A
// code from a proxy or from a node that is still loading says nothing about
// the bytes, and the record stays. An answer that the node already holds the
// transaction (-27) is a sent result, at the first broadcast as on a retry.
//
// The gateway relays what it is given, refuses a transaction that spends a
// spent coin (-26) and a transaction it holds (-27), and lists only unspent
// coins; its indexer drops a spent coin at once and lists no change.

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
const _journalKey = 'soq_pending_broadcast_mainnet';

/// How the first broadcast is answered once the gateway relayed it.
enum _First { connectionDrops, alreadyHeld }

class _Gateway {
  _Gateway({required this.relayFirst, this.first = _First.connectionDrops});
  final bool relayFirst;
  final _First first;

  final TestParents parents = TestParents();
  late final Map<String, int> coins = {
    for (var i = 1; i <= 3; i++)
      '${parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}')}:0': 100 * _shorsPerSoq,
  };
  final List<ParsedTx> relayed = [];
  final Set<String> _relayedHex = {};
  final Set<String> _spent = {};
  int broadcasts = 0;

  /// While true, the node answers every call with -28 (still loading).
  bool warmingUp = false;

  /// While true, a broadcast is answered with a JSON-RPC body that holds no
  /// result and no error.
  bool emptyReply = false;

  /// When set, a broadcast of bytes the gateway has not relayed is refused
  /// with this code, and a lookup of any transaction the node does not
  /// serve is answered with [lookupResult].
  int? refuseWith;
  Map<String, dynamic>? lookupResult;

  http.Client get client => MockClient((req) async {
        if (req.method == 'GET') {
          if (!req.url.path.contains('/utxos/')) {
            return http.Response('{}', 404);
          }
          return http.Response(
              json.encode({
                'utxos': [
                  for (final c in coins.entries)
                    if (!_spent.contains(c.key))
                      {
                        'txid': c.key.split(':').first,
                        'vout': 0,
                        'value': c.value,
                        'value_soq': c.value / _shorsPerSoq,
                        'height': 100,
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
              if (emptyReply) {
                return http.Response(
                    json.encode({'result': null, 'error': null}), 200);
              }
              final raw = (body['params'] as List).first as String;
              if (_relayedHex.contains(raw)) {
                return _refusal(-27, 'transaction already in mempool');
              }
              if (refuseWith != null) return _refusal(refuseWith!, 'refused');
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
                }
                switch (first) {
                  case _First.connectionDrops:
                    throw http.ClientException('Connection closed');
                  case _First.alreadyHeld:
                    // A proxy sent the request on twice; the node's answer to
                    // the second is the one that comes back.
                    return _refusal(-27, 'transaction already in mempool');
                }
              }
              _spent.addAll(spends);
              _relayedHex.add(raw);
              relayed.add(tx);
              return http.Response(
                  json.encode({'result': 'f' * 64, 'error': null}), 200);
            case 'getrawtransaction':
              final answer = parents.answer(body['params'] as List);
              if (answer['error'] != null && lookupResult != null) {
                return http.Response(
                    json.encode({'result': lookupResult, 'error': null}), 200);
              }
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

  test('after a lost reply, a retry while the node answers -28 keeps the '
      'record, and the next retry pays the recipient once', () async {
    final wallet = _Wallet(_Gateway(relayFirst: true));

    final first = await wallet.send(wallet.recipient, 50);
    expect('$first', contains('Network error'));
    expect(wallet.gateway.relayed, hasLength(1));

    wallet.gateway.warmingUp = true;
    final second = await wallet.send(wallet.recipient, 50);
    wallet.gateway.warmingUp = false;

    final third = await wallet.send(wallet.recipient, 50);

    expect(wallet.paidTo(wallet.recipient), 50 * _shorsPerSoq,
        reason: 'second: $second; third: ${third ?? 'success'}; the '
            'recipient is paid by ${wallet.gateway.relayed.length} '
            'transactions');
  });

  test('a retry answered with a reply that cannot be read keeps the record '
      'and is a lost reply', () async {
    final wallet = _Wallet(_Gateway(relayFirst: true));
    await wallet.send(wallet.recipient, 50);
    final record = secureStore[_journalKey];
    expect(record, isNotNull);

    wallet.gateway.emptyReply = true;
    final second = await wallet.send(wallet.recipient, 50);

    expect(second, isA<BroadcastReplyLostException>());
    expect(secureStore[_journalKey], record);
  });

  // The node refuses the earlier bytes; its lookup by id answers with
  // something other than this transaction or its own -5.
  for (final (name, code, lookup) in [
    ('an empty answer', -22, <String, dynamic>{}),
    ('another transaction', -25, <String, dynamic>{
      'txid': 'ab' * 32,
      'hex': '0200000001${'ab' * 32}00000000'
          '00ffffffff0100e1f50500000000225120${'cc' * 32}00000000',
    }),
  ]) {
    test('a lookup answered with $name neither settles the earlier send nor '
        'drops its record', () async {
      final wallet = _Wallet(_Gateway(relayFirst: false));
      await wallet.send(wallet.recipient, 50);
      final record = secureStore[_journalKey];
      expect(record, isNotNull);

      wallet.gateway
        ..refuseWith = code
        ..lookupResult = lookup;
      final second = await wallet.send(wallet.recipient, 50);

      expect(second, isA<BroadcastUnsettledException>());
      expect(secureStore[_journalKey], record);
      expect(wallet.gateway.relayed, isEmpty);
    });
  }

  test('a first broadcast the node answers with -27 is a send that went '
      'through, and the recipient is paid once', () async {
    final wallet =
        _Wallet(_Gateway(relayFirst: true, first: _First.alreadyHeld));

    final first = await wallet.send(wallet.recipient, 50);
    // The person tries again only when the screen said the send failed.
    final second =
        first == null ? null : await wallet.send(wallet.recipient, 50);

    expect(first, isNull, reason: 'the node holds the transaction');
    expect(secureStore[_journalKey], isNull);
    expect(wallet.paidTo(wallet.recipient), 50 * _shorsPerSoq,
        reason: 'first: $first; second: ${second ?? 'success'}; the '
            'recipient is paid by ${wallet.gateway.relayed.length} '
            'transactions');
  });
}
