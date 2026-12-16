// The witness versions a wallet accepts as the destination of a SOQ send, per
// network.
//
// tx_builder.dart lists versions 5 and 7 as "only usable where the USDSOQ
// deployment is active" and states the rule for the set: a version belongs in
// it only when its consensus rule makes its outputs require an authorization
// to spend. That deployment is active on stagenet and is not scheduled on
// mainnet, so on mainnet the rule admits version 1 alone.

import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';
import 'witness_version_pin_test.dart' show craftAddress;

/// Sends 1 SOQ from a wallet of one 10 SOQ coin to [to] on [network] and
/// returns the scriptPubKey, in hex, of the first output of the transaction
/// the gateway was asked to broadcast, or null when nothing was broadcast.
/// The gateway serves the coin's parent, so a send the builder accepts is
/// signed and broadcast.
Future<String?> _firstOutputOfSend(SoqNetwork network, String to) async {
  String? raw;
  final parents = TestParents();
  final rpc = RpcService(
    client: rpcMock((body) async {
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
          raw = (body['params'] as List).first as String;
          return http.Response(
              json.encode({'result': 'f' * 64, 'error': null}), 200);
        default:
          return http.Response(
              json.encode({'result': null, 'error': null}), 200);
      }
    }),
    network: network,
  );
  final own = craftAddress(network.hrp, 1);
  final utxos = UtxoService(rpc, network: network);
  final spk = '5120${'bb' * 32}';
  await utxos.addUtxo(Utxo(
    txid: parents.pay(1000000000, spk),
    vout: 0,
    value: 10.0,
    valueSat: 1000000000,
    scriptPubKey: spk,
    address: own,
    confirmations: 6,
  ));
  try {
    await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: to,
      amountSat: 100000000,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: own,
      assetType: AssetType.soq,
      confidential: false,
    );
  } catch (_) {
    // A refusal is the accepted outcome for a version the network does not
    // spend.
  }
  if (raw == null) return null;
  return hex.encode(TxParser.parse(raw!).outputs.first.scriptPubKey);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('version 1 is accepted on both networks', () {
    for (final n in SoqNetwork.values) {
      expect(TxBuilder.validateAddress(craftAddress(n.hrp, 1), n), isNull);
    }
  });

  test('versions 5 and 7 are accepted on stagenet', () {
    for (final v in [5, 7]) {
      expect(
          TxBuilder.validateAddress(
              craftAddress('ssq', v), SoqNetwork.stagenet),
          isNull);
    }
  });

  test('a mainnet SOQ send to a version 1 address is broadcast', () async {
    // The same gateway carries an accepted send to the broadcast, so the
    // null below for versions 5 and 7 is the builder's refusal.
    final script =
        await _firstOutputOfSend(SoqNetwork.mainnet, craftAddress('sq', 1));
    expect(script, startsWith('5120'));
  });

  for (final v in [5, 7]) {
    test('the validator refuses a version $v address on mainnet', () {
      expect(
          TxBuilder.validateAddress(craftAddress('sq', v), SoqNetwork.mainnet),
          isNotNull,
          reason: 'mainnet has no rule that makes a version $v output '
              'require an authorization to spend');
    });

    test('a mainnet SOQ send to a version $v address broadcasts nothing',
        () async {
      final script =
          await _firstOutputOfSend(SoqNetwork.mainnet, craftAddress('sq', v));
      expect(script, isNull,
          reason: 'the broadcast transaction pays 1 SOQ to the script '
              '$script');
    });
  }
}
