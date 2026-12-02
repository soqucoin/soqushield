// The transaction id a send hands back, against the gateway's reply.
//
// After a broadcast the builder returns the string the gateway replied
// (tx_builder.dart, sendTransaction, after sendRawTransaction), and the
// provider writes that string into the history as the id of the sent
// transaction (wallet_provider.dart, _sendLocked). The builder holds the
// transaction it signed and can compute its id itself. These tests answer the
// broadcast with a string that is not the id of the transaction and check
// that the send does not hand that string back as the id.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:soqushield/models/txid.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _koinu = 100000000;

/// A gateway that gives the relay floor as the rate, answers every broadcast
/// with [reply] and keeps what it was asked to broadcast.
class _Gateway {
  _Gateway(this.reply);

  final String reply;
  String? broadcast;

  http.Client get client => MockClient((req) async {
        final body = json.decode(req.body) as Map<String, dynamic>;
        switch (body['method']) {
          case 'estimatesmartfee':
            return http.Response(
                json.encode({
                  'result': {'feerate': 0.001},
                  'error': null,
                }),
                200);
          case 'sendrawtransaction':
            broadcast = (body['params'] as List).first as String;
            return http.Response(
                json.encode({'result': reply, 'error': null}), 200);
          default:
            return http.Response(
                json.encode({'result': null, 'error': null}), 200);
        }
      });
}

/// Sends 1 SOQ from a wallet of one confirmed coin of 100 SOQ. Returns the id
/// the send handed back, or null when the send refused the gateway's reply.
Future<String?> _idOfSend(_Gateway gateway) async {
  final rpc = RpcService(client: gateway.client, network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  await utxos.addUtxo(Utxo(
    txid: '1'.padLeft(64, '0'),
    vout: 0,
    value: 100.0,
    valueSat: 100 * _koinu,
    scriptPubKey: '5120${'bb' * 32}',
    address: _address,
    confirmations: 6,
  ));
  try {
    return await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: _address,
      amountSoq: 1.0,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      assetType: AssetType.soq,
      confidential: false,
    );
  } catch (_) {
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('a reply that is the id of another transaction is not handed back',
      () async {
    final other = 'f' * 64;
    final gateway = _Gateway(other);

    final id = await _idOfSend(gateway);

    expect(gateway.broadcast, isNotNull);
    expect(id, isNot(other),
        reason: 'the gateway answered the broadcast with the id of another '
            'transaction and the send handed that id back');
  });

  test('a reply that is no transaction id is not handed back', () async {
    const text = 'see https://example.invalid/claim';
    final gateway = _Gateway(text);

    final id = await _idOfSend(gateway);

    expect(gateway.broadcast, isNotNull);
    expect(id == null || isTxid(id), isTrue,
        reason: 'the gateway answered the broadcast with "$text" and the '
            'send handed back "$id" as the transaction id');
  });
}
