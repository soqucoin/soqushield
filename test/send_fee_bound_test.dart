// The fee a send pays, against the fee the send screen showed.
//
// The send screen asks the gateway for a rate once, when it opens, and shows
// rate x 7.6 kB as the network fee (send_pilot_screen.dart,
// _fetchEstimatedFees). The provider then calls the builder with no rate
// (wallet_provider.dart, _sendLocked), and the builder asks the gateway a
// second time and prices the transaction's own size (tx_builder.dart,
// _estimateFee and feeFor). These tests put one gateway in front of both
// requests and compare the fee of the broadcast transaction with the figure
// the screen showed.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _koinu = 100000000;

/// A gateway that gives each `estimatesmartfee` request the next entry of
/// [answers] (the last entry repeats) and keeps what it is asked to broadcast.
/// An entry is a rate in SOQ/kB, or null for an HTTP 500 with no body.
class _Gateway {
  _Gateway(this.answers);

  final List<double?> answers;
  final parents = TestParents();
  int feeRequests = 0;
  String? broadcast;

  http.Client get client => MockClient((req) async {
        final body = json.decode(req.body) as Map<String, dynamic>;
        switch (body['method']) {
          case 'estimatesmartfee':
            final i = feeRequests < answers.length
                ? feeRequests
                : answers.length - 1;
            feeRequests++;
            final rate = answers[i];
            if (rate == null) return http.Response('', 500);
            return http.Response(
                json.encode({
                  'result': {'feerate': rate},
                  'error': null,
                }),
                200);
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
      });
}

/// The fee the send screen shows, in koinu, as `_fetchEstimatedFees` computes
/// it: rate x 7.6 kB, and 0.005 SOQ when that is 0.0001 SOQ or less or when
/// the request fails.
Future<int> _screenQuote(http.Client gateway) async {
  final rpc = RpcService(client: gateway, network: SoqNetwork.mainnet);
  var shown = 0.005;
  try {
    final standardFee = await rpc.estimateSmartFee(6) * 7.6;
    if (standardFee > 0.0001) shown = standardFee;
  } catch (_) {
    // The screen keeps its 0.005 SOQ figure.
  }
  return (shown * _koinu).round();
}

/// Sends [amountSoq] from a wallet of [coins] confirmed coins of [coinSat]
/// each, the way `_sendLocked` does, with no rate of its own. Returns the fee
/// of the transaction the gateway was asked to broadcast, in koinu, or null
/// when the builder refused and nothing was broadcast.
Future<int?> _feeOfSend(
  _Gateway gateway, {
  required int coins,
  required int coinSat,
  required double amountSoq,
}) async {
  final rpc = RpcService(client: gateway.client, network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (var i = 0; i < coins; i++) {
    await utxos.addUtxo(Utxo(
      txid: gateway.parents.pay(coinSat, '5120${'bb' * 32}'),
      vout: 0,
      value: coinSat / _koinu,
      valueSat: coinSat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
    ));
  }
  try {
    await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: _address,
      amountSoq: amountSoq,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      assetType: AssetType.soq,
      confidential: false,
    );
  } catch (_) {
    // A refusal is an accepted outcome, as long as nothing was broadcast.
  }
  final raw = gateway.broadcast;
  if (raw == null) return null;
  final tx = TxParser.parse(raw);
  final outSat = tx.outputs.fold<int>(0, (sum, o) => sum + o.valueSat);
  return tx.inputs.length * coinSat - outSat;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('one coin and one rate: the send pays no more than the quote',
      () async {
    final gateway = _Gateway([0.001]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 1, coinSat: 10000 * _koinu, amountSoq: 1.0);

    expect(quoted, 760000);
    expect(paid, isNotNull);
    expect(paid, lessThanOrEqualTo(quoted));
  });

  test(
      'a higher rate on the second request does not raise the fee above '
      'the quote', () async {
    // The screen's request gets the relay floor, the builder's gets
    // 2,600 SOQ/kB. The wallet holds one coin of 10,000 SOQ and sends 1 SOQ.
    final gateway = _Gateway([0.001, 2600.0]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 1, coinSat: 10000 * _koinu, amountSoq: 1.0);

    expect(quoted, 760000);
    expect(gateway.feeRequests, 2);
    expect(paid == null || paid <= quoted, isTrue,
        reason: 'the screen showed a fee of $quoted koinu and the broadcast '
            'transaction pays $paid koinu');
  });

  test(
      'a rate given only to the second request does not raise the fee above '
      'the fallback quote', () async {
    // The screen's request fails, so it shows its 0.005 SOQ figure; the
    // builder's request then gets 2,600 SOQ/kB.
    final gateway = _Gateway([null, 2600.0]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 1, coinSat: 10000 * _koinu, amountSoq: 1.0);

    expect(quoted, 500000);
    expect(paid == null || paid <= quoted, isTrue,
        reason: 'the screen showed a fee of $quoted koinu and the broadcast '
            'transaction pays $paid koinu');
  });

  test('ten inputs and one rate: the send pays no more than the quote',
      () async {
    // Both requests get the relay floor. The wallet holds ten coins of
    // 0.5 SOQ and sends 4.9 SOQ, which takes all ten.
    final gateway = _Gateway([0.001]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 10, coinSat: _koinu ~/ 2, amountSoq: 4.9);

    expect(quoted, 760000);
    expect(paid == null || paid <= quoted, isTrue,
        reason: 'the screen showed a fee of $quoted koinu and the broadcast '
            'transaction pays $paid koinu');
  });
}
