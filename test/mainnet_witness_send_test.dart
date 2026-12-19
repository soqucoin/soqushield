// The builder's own refusal of a destination at a witness version the network
// does not spend, with a gateway that serves each coin's parent so a send it
// accepts goes on to be signed and broadcast. The validator is checked in
// mainnet_witness_version_test.dart; this checks the send itself, which must
// refuse on its own whatever a screen did or did not check first.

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

const _shorsPerSoq = 100000000;

/// The program craftAddress puts in every address: bytes 0..31.
final _program = hex.encode(List<int>.generate(32, (i) => i));

class _Send {
  ParsedTx? broadcast;
  Object? error;
}

/// Sends 1 SOQ from one 10 SOQ coin to a version [version] address on
/// [network], through a gateway that answers the parent check.
Future<_Send> _send(SoqNetwork network, int version) async {
  final parents = TestParents();
  final out = _Send();
  final client = rpcMock((body) async {
    switch (body['method']) {
      case 'estimatesmartfee':
        return http.Response(
            json.encode({
              'result': {'feerate': 0.001},
              'error': null,
            }),
            200);
      case 'getrawtransaction':
        return http.Response(
            json.encode(parents.answer(body['params'] as List)), 200);
      case 'sendrawtransaction':
        out.broadcast =
            TxParser.parse((body['params'] as List).first as String);
        return http.Response(
            json.encode({'result': 'f' * 64, 'error': null}), 200);
      default:
        return http.Response(
            json.encode({'result': null, 'error': null}), 200);
    }
  });
  final rpc = RpcService(client: client, network: network);
  final utxos = UtxoService(rpc, network: network);
  final own = craftAddress(network.hrp, 1);
  final spk = '5120${'bb' * 32}';
  await utxos.addUtxo(Utxo(
    txid: parents.pay(10 * _shorsPerSoq, spk),
    vout: 0,
    value: 10.0,
    valueSat: 10 * _shorsPerSoq,
    scriptPubKey: spk,
    address: own,
    confirmations: 6,
  ));
  try {
    await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: craftAddress(network.hrp, version),
      amountSat: 100000000,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: own,
      assetType: AssetType.soq,
      confidential: false,
    );
  } catch (e) {
    out.error = e;
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  /// The script a version [v] address pays to: OP_v PUSH32 program.
  String scriptOf(int v) => '${(0x50 + v).toRadixString(16)}20$_program';

  // Each network's set, sent to through the same gateway: an accepted
  // version is broadcast paying exactly the 1 SOQ asked, so a refusal
  // below is the builder's and not the gateway's.
  for (final (network, version) in [
    (SoqNetwork.mainnet, 1),
    (SoqNetwork.stagenet, 1),
    (SoqNetwork.stagenet, 5),
    (SoqNetwork.stagenet, 7),
  ]) {
    test('a ${network.name} send to a version $version address pays it',
        () async {
      final send = await _send(network, version);
      expect(send.error, isNull);
      final first = send.broadcast!.outputs.first;
      expect(hex.encode(first.scriptPubKey), scriptOf(version));
      expect(first.valueSat, _shorsPerSoq);
    });
  }

  for (final version in [5, 7]) {
    test('a mainnet send to a version $version address is refused and '
        'broadcasts nothing', () async {
      final send = await _send(SoqNetwork.mainnet, version);
      expect(send.broadcast, isNull);
      expect(send.error, isA<ArgumentError>());
      expect('${send.error}', contains('witness v$version'));
    });
  }
}
