// The fee a send pays, against the standing figure of the send screen.
//
// The send screen asks the gateway for a rate once, when it opens. With no
// quote it shows a standing figure: the two-input, two-output transaction
// as the builder prices it at that rate, or at the least rate when the
// request failed (send_pilot_screen.dart, _feeFor). A send that states no
// rate and no bound asks the gateway itself and is held to
// TxBuilder.defaultMaxFeeSat (tx_builder.dart, _estimateFee and
// sendTransaction). These tests put one gateway in front of both requests
// and compare the fee of the broadcast transaction with that figure.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

/// A gateway that gives each `estimatesmartfee` request the next entry of
/// [answers] (the last entry repeats) and keeps what it is asked to broadcast.
/// An entry is a rate in SOQ/kB, or null for an HTTP 500 with no body.
class _Gateway {
  _Gateway(this.answers);

  final List<double?> answers;
  final parents = TestParents();
  int feeRequests = 0;
  String? broadcast;

  http.Client get client => rpcMock((body) async {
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

/// The standing fee the send screen shows, in shors, as `_feeFor` computes
/// it: two inputs and two outputs at the rate, which is never priced under
/// the least rate, and at the least rate when the request fails.
Future<int> _screenQuote(http.Client gateway) async {
  final rpc = RpcService(client: gateway, network: SoqNetwork.mainnet);
  try {
    final rate = await rpc.estimateSmartFee(6);
    return TxBuilder.feeSatFor(
      feeRateSatPerKb: (rate * _shorsPerSoq).round(),
      inputCount: 2,
      outputCount: 2,
    );
  } catch (_) {
    return TxBuilder.defaultMaxFeeSat;
  }
}

/// Sends [amountSoq] from a wallet of [coins] confirmed coins of [coinSat]
/// each, the way `_sendLocked` does, with no rate of its own. Returns the fee
/// of the transaction the gateway was asked to broadcast, in shors, or null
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
      value: coinSat / _shorsPerSoq,
      valueSat: coinSat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
    ));
  }
  try {
    await TxBuilder(rpc, utxos).sendTransaction(
      toAddress: _address,
      amountSat: (amountSoq * _shorsPerSoq).round(),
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
        coins: 1, coinSat: 10000 * _shorsPerSoq, amountSoq: 1.0);

    expect(quoted, 2050000);
    expect(paid, 1074000, reason: 'one input at the least rate');
    expect(paid, lessThanOrEqualTo(quoted));
  });

  test(
      'a higher rate on the second request does not raise the fee above '
      'the quote', () async {
    // The screen's request gets a rate under the least, the builder's gets
    // 2,600 SOQ/kB. The wallet holds one coin of 10,000 SOQ and sends 1 SOQ.
    final gateway = _Gateway([0.001, 2600.0]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 1, coinSat: 10000 * _shorsPerSoq, amountSoq: 1.0);

    expect(quoted, 2050000);
    expect(gateway.feeRequests, 2);
    expect(paid == null || paid <= quoted, isTrue,
        reason: 'the screen showed a fee of $quoted shors and the broadcast '
            'transaction pays $paid shors');
  });

  test(
      'a rate given only to the second request does not raise the fee above '
      'the fallback quote', () async {
    // The screen's request fails, so it shows the figure at the least rate;
    // the builder's request then gets 2,600 SOQ/kB.
    final gateway = _Gateway([null, 2600.0]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 1, coinSat: 10000 * _shorsPerSoq, amountSoq: 1.0);

    expect(quoted, 2050000);
    expect(paid == null || paid <= quoted, isTrue,
        reason: 'the screen showed a fee of $quoted shors and the broadcast '
            'transaction pays $paid shors');
  });

  test('ten inputs and one rate: the send pays no more than the quote',
      () async {
    // Both requests get a rate under the least. The wallet holds ten coins
    // of 0.5 SOQ and sends 4.9 SOQ, which takes all ten.
    final gateway = _Gateway([0.001]);
    final quoted = await _screenQuote(gateway.client);
    final paid = await _feeOfSend(gateway,
        coins: 10, coinSat: _shorsPerSoq ~/ 2, amountSoq: 4.9);

    expect(quoted, 2050000);
    expect(paid, isNull,
        reason: 'ten inputs are 9,860,000 shors, over the bound of a send '
            'that states none');
  });
}
