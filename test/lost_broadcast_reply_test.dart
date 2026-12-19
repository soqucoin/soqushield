// A send that is tried again after its broadcast went unanswered pays the
// recipient once.
//
// The gateway here is honest about the chain. It relays what it is given,
// refuses a transaction that spends a coin it has already seen spent, and its
// unspent list follows what it relayed: the coins a relayed transaction spent
// are gone. The change of a relayed transaction is unconfirmed, and an
// unconfirmed coin is not spendable (lib/services/utxo_service.dart,
// `spendable`), so the list leaves it out.
//
// What is lost is the reply to the first broadcast: the request arrives, the
// transaction is relayed, and the app gets a dropped connection or a proxy
// error in place of the id.
//
// Each attempt runs the two steps of WalletNotifier._sendLocked
// (lib/providers/wallet_provider.dart): the live unspent list into the coin
// set, then TxBuilder.sendTransaction.

import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hashlib/hashlib.dart';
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

/// How the reply to the first broadcast is lost.
enum _Lost { nothing, connection, proxy }

class _Gateway {
  _Gateway(this.lost);

  final _Lost lost;

  /// Three confirmed coins of 100 SOQ each. Each is output 0 of a parent
  /// transaction the gateway serves to `getrawtransaction`, alone or in a
  /// batch, for a builder that reads a coin's value from its parent.
  late final Map<String, int> coins = {
    for (var i = 1; i <= 3; i++) '${_parent(i, 100 * _shorsPerSoq)}:0': 100 * _shorsPerSoq,
  };
  final Map<String, String> _parents = {};

  /// A version 2 transaction paying [valueSat] at output 0, kept by its txid.
  String _parent(int seed, int valueSat) {
    Uint8List le(int v, int bytes) => Uint8List.sublistView(
        ByteData(8)..setInt64(0, v, Endian.little), 0, bytes);
    final spk = hex.decode('5120${'bb' * 32}');
    final raw = (BytesBuilder()
          ..add(le(2, 4))
          ..add([1])
          ..add(le(seed, 8))
          ..add(Uint8List(24))
          ..add(le(0, 4))
          ..add([0])
          ..add(le(0xFFFFFFFF, 4))
          ..add([1])
          ..add(le(valueSat, 8))
          ..add([spk.length, ...spk])
          ..add(le(0, 4)))
        .toBytes();
    final txid = hex.encode(
        sha256.convert(sha256.convert(raw).bytes).bytes.reversed.toList());
    _parents[txid] = hex.encode(raw);
    return txid;
  }

  /// The parent [call] asks for, or null when it asks for none of them.
  Map<String, dynamic>? _parentAnswer(Map<String, dynamic> call) {
    if (call['method'] != 'getrawtransaction') return null;
    final raw = _parents[(call['params'] as List).first];
    return raw == null ? null : {'result': raw, 'error': null};
  }

  /// Every transaction relayed to the network, in order.
  final List<ParsedTx> relayed = [];
  final Set<String> _relayedHex = {};
  final Set<String> _spent = {};
  int broadcasts = 0;

  http.Client get client => MockClient((req) async {
        if (req.method == 'GET') {
          if (!req.url.path.contains('/utxos/')) {
            return http.Response('{}', 404);
          }
          return http.Response(
              json.encode({
                'utxos': [
                  for (final coin in coins.entries)
                    if (!_spent.contains(coin.key))
                      {
                        'txid': coin.key.split(':').first,
                        'vout': 0,
                        'value': coin.value,
                        'value_soq': coin.value / _shorsPerSoq,
                        'height': 100,
                      },
                ],
              }),
              200);
        }
        final decoded = json.decode(req.body);
        if (decoded is List) {
          return http.Response(
              json.encode([
                for (final call in decoded.cast<Map<String, dynamic>>())
                  {
                    ...(_parentAnswer(call) ?? {'result': null, 'error': null}),
                    'id': call['id'],
                  }
              ]),
              200);
        }
        final body = decoded as Map<String, dynamic>;
        final parent = _parentAnswer(body);
        if (parent != null) return http.Response(json.encode(parent), 200);
        switch (body['method']) {
          case 'estimatesmartfee':
            return http.Response(
                json.encode({
                  'result': {'feerate': 0.001},
                  'error': null,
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
              for (final i in tx.inputs) '${i.prevTxid}:${i.prevVout}',
            ];
            if (spends.any(_spent.contains)) {
              return _refusal(-26, 'txn-mempool-conflict');
            }
            _spent.addAll(spends);
            _relayedHex.add(raw);
            relayed.add(tx);
            if (broadcasts == 1) {
              switch (lost) {
                case _Lost.connection:
                  throw http.ClientException(
                      'Connection closed before full header was received');
                case _Lost.proxy:
                  return http.Response('<html>502 Bad Gateway</html>', 502);
                case _Lost.nothing:
                  break;
              }
            }
            return http.Response(
                json.encode({'result': 'f' * 64, 'error': null}), 200);
          default:
            return http.Response(
                json.encode({'result': null, 'error': null}), 200);
        }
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

  /// One tap on Send for 50 SOQ. Returns what the send threw, or null.
  Future<Object?> send() async {
    final List<Utxo> live = await balance.getUtxos(_address);
    await utxos.syncFromRemote(live);
    try {
      await builder.sendTransaction(
        toAddress: recipient,
        amountSat: 50 * _shorsPerSoq,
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

  /// What the relayed transactions pay the recipient, in shors. The gateway
  /// relays no two transactions that spend the same coin, so all of them can
  /// confirm.
  int get paidToRecipient {
    final script = hex.encode(builder.scriptPubKeyForAddress(recipient));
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

  test('control: an answered broadcast pays the recipient once', () async {
    final wallet = _Wallet(_Gateway(_Lost.nothing));
    expect(await wallet.send(), isNull);
    expect(wallet.gateway.relayed, hasLength(1));
    expect(wallet.paidToRecipient, 50 * _shorsPerSoq);
  });

  test('the connection drops after the transaction is relayed: the send is '
      'tried again and the recipient is paid once', () async {
    final wallet = _Wallet(_Gateway(_Lost.connection));

    final first = await wallet.send();
    // The send screen shows "Network error — check your connection and try
    // again" for this failure (send_pilot_screen.dart, _broadcastTransaction).
    expect('$first', contains('Network error'));
    expect(wallet.gateway.relayed, hasLength(1),
        reason: 'the transaction the app reports as failed is on the network');

    await wallet.send(); // the user tries again, as the screen says

    expect(wallet.paidToRecipient, 50 * _shorsPerSoq,
        reason: 'the recipient is paid by ${wallet.gateway.relayed.length} '
            'transactions that spend different coins');
  });

  test('the proxy answers 502 after the transaction is relayed: the send is '
      'tried again and the recipient is paid once', () async {
    final wallet = _Wallet(_Gateway(_Lost.proxy));

    final first = await wallet.send();
    // The send screen shows "Transaction failed. Please try again."
    expect(first, isA<RpcException>());
    expect(wallet.gateway.relayed, hasLength(1),
        reason: 'the transaction the app reports as failed is on the network');

    await wallet.send();

    expect(wallet.paidToRecipient, 50 * _shorsPerSoq,
        reason: 'the recipient is paid by ${wallet.gateway.relayed.length} '
            'transactions that spend different coins');
  });
}
