// The transaction id a send hands back, against the gateway's reply.
//
// The builder holds the transaction it signed and computes its id itself
// (tx_builder.dart, sendTransaction), and the provider writes the id the
// builder hands back into the history as the id of the sent transaction
// (wallet_provider.dart, _sendLocked). These tests answer the broadcast with
// a string that is not the id of the transaction and check that the send
// does not hand that string back as the id.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:soqushield/models/txid.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

/// A gateway that gives the relay floor as the rate, serves the parent of
/// each coin, answers every broadcast with [reply] and keeps what it was
/// asked to broadcast.
class _Gateway {
  _Gateway(this.reply);

  final String reply;
  final parents = TestParents();
  String? broadcast;

  http.Client get client => rpcMock((body) async {
        switch (body['method']) {
          case 'getrawtransaction':
            return http.Response(
                json.encode(parents.answer(body['params'] as List)), 200);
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
  final spk = '5120${'bb' * 32}';
  await utxos.addUtxo(Utxo(
    txid: gateway.parents.pay(100 * _shorsPerSoq, spk),
    vout: 0,
    value: 100.0,
    valueSat: 100 * _shorsPerSoq,
    scriptPubKey: spk,
    address: _address,
    confirmations: 6,
  ));
  try {
    return await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: _address,
      amountSat: 100000000,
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
    expect(id, TxParser.parse(gateway.broadcast!).txid,
        reason: 'the send hands back the id of the bytes it broadcast');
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
