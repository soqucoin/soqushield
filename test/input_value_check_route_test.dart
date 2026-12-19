// The input value check against the public RPC route: the USDSOQ path, txid
// case, request counts against the endpoint's limit, and what runs after the
// deadline.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show sleep;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:soqushield/crypto/dilithium_ffi_bindings.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _k = 100000000;
final _v1 = '5120${'bb' * 32}';
final _v7 = '5720${'bb' * 32}';

/// The public RPC route as its Worker serves it (ops
/// infrastructure/mainnet-rpc-worker/src/index.js): a JSON-RPC batch of up to
/// 10 calls is one request, more is refused with 400, and a request past the
/// limit is refused whole with 429 in one object.
class _Gw {
  final parents = TestParents();
  final broadcast = <String>[];
  final rawRequests = <String>[];
  var completedAfter = 0;

  /// How long each HTTP request takes.
  Duration delay = Duration.zero;

  /// How long each HTTP request blocks the event loop, so that its answer
  /// arrives before any timer can fire.
  Duration busy = Duration.zero;

  /// The public endpoint's limit: 100 requests a minute for each address.
  int? limit;
  int count = 0;

  static http.Response _refuse(int status, String message) => http.Response(
      json.encode({
        'jsonrpc': '1.0',
        'result': null,
        'error': {'code': -status, 'message': message},
        'id': null,
      }),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'});

  Map<String, dynamic> _one(Map<String, dynamic> call) {
    final params = call['params'] as List;
    switch (call['method']) {
      case 'getrawtransaction':
        rawRequests.add(params.first as String);
        return parents.answer(params);
      case 'sendrawtransaction':
        broadcast.add(params.first as String);
        return {
          'result': null,
          'error': {'code': -26, 'message': 'stop here'}
        };
    }
    return {'result': null, 'error': null};
  }

  late final http.Client client = MockClient((req) async {
    count++;
    if (limit != null && count > limit!) {
      return _refuse(429, 'Rate limit exceeded — max 100 requests per minute');
    }
    final body = json.decode(req.body);
    if (body is List && body.length > 10) {
      return _refuse(400, 'Batch requests limited to 10 calls');
    }
    if (busy > Duration.zero) {
      sleep(busy);
    } else {
      await Future<void>.delayed(delay);
    }
    completedAfter++;
    if (body is List) {
      return http.Response(
          json.encode([
            for (final call in body.cast<Map<String, dynamic>>())
              {..._one(call), 'id': call['id']}
          ]),
          200);
    }
    final call = body as Map<String, dynamic>;
    return http.Response(json.encode({..._one(call), 'id': call['id']}), 200);
  });
}

Future<TxBuilder> _builder(_Gw gw, List<Utxo> coins,
    {Duration? deadline}) async {
  final rpc = RpcService(client: gw.client, network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (final c in coins) {
    await utxos.addUtxo(c);
  }
  return deadline == null
      ? TxBuilder(rpc, utxos)
      : TxBuilder(rpc, utxos, inputCheckDeadline: deadline);
}

Utxo _coin(String txid, int vout, int sat,
        {AssetType asset = AssetType.soq}) =>
    Utxo(
      txid: txid,
      vout: vout,
      value: sat / _k,
      valueSat: sat,
      scriptPubKey: asset == AssetType.usdsoq ? _v7 : _v1,
      address: _address,
      confirmations: 6,
      assetType: asset,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final (pk, sk) = DilithiumNative.instance
      .keypairFromSeed(Uint8List(32)..fillRange(0, 32, 7));

  setUp(installSecureStorageMock);

  Future<Object?> send(TxBuilder b, double amount,
      {AssetType asset = AssetType.soq, int? maxFeeSat}) async {
    try {
      await b.sendTransaction(
        toAddress: _address,
        amountSat: (amount * _k).round(),
        secretKey: sk,
        publicKey: pk,
        myAddress: _address,
        feePerKb: 0.001,
        maxFeeSat: maxFeeSat,
        assetType: asset,
      );
      return null;
    } catch (e) {
      return e;
    }
  }

  test('USDSOQ send: a USDSOQ coin reported low is not signed', () async {
    final gw = _Gw();
    final u = gw.parents.pay(10 * _k, _v7);
    final s = gw.parents.pay(1 * _k, _v1);
    final b = await _builder(gw, [
      _coin(u, 0, 10 * _k - 1, asset: AssetType.usdsoq),
      _coin(s, 0, 1 * _k),
    ]);
    final e = await send(b, 5.0, asset: AssetType.usdsoq);
    expect(e, isA<InputValueMismatchException>());
    expect(gw.broadcast, isEmpty);
  });

  test('USDSOQ send: the SOQ fee coin reported low is not signed', () async {
    final gw = _Gw();
    final u = gw.parents.pay(10 * _k, _v7);
    final s = gw.parents.pay(1 * _k, _v1);
    final b = await _builder(gw, [
      _coin(u, 0, 10 * _k, asset: AssetType.usdsoq),
      _coin(s, 0, 1 * _k - 1),
    ]);
    final e = await send(b, 5.0, asset: AssetType.usdsoq);
    expect(e, isA<InputValueMismatchException>());
    expect(gw.broadcast, isEmpty);
  });

  test('USDSOQ send: true values are signed', () async {
    final gw = _Gw();
    final u = gw.parents.pay(10 * _k, _v7);
    final s = gw.parents.pay(1 * _k, _v1);
    final b = await _builder(gw, [
      _coin(u, 0, 10 * _k, asset: AssetType.usdsoq),
      _coin(s, 0, 1 * _k),
    ]);
    final e = await send(b, 5.0, asset: AssetType.usdsoq, maxFeeSat: _k);
    expect(gw.broadcast, hasLength(1), reason: '$e');
  });

  test('a txid reported in upper case is checked and signed', () async {
    final gw = _Gw();
    final t = gw.parents.pay(20 * _k, _v1);
    final b = await _builder(gw, [_coin(t.toUpperCase(), 0, 20 * _k)]);
    final e = await send(b, 5.0);
    expect(e, isA<RpcException>(), reason: 'the -26 the mock gives at broadcast');
    expect(gw.broadcast, hasLength(1));
    expect(gw.rawRequests, [t]);
  });

  // 25 coins are the most one send takes (TxBuilder.maxTxLaneWeight), so 25
  // parents are the most it reads.
  test('25 coins from 25 parents, the most a send takes, are read in three '
      'batches and signed', () async {
    final gw = _Gw();
    final coins = [
      for (var i = 0; i < 120; i++) _coin(gw.parents.pay(_k, _v1), 0, _k)
    ];
    final b = await _builder(gw, coins);
    final e = await send(b, 24.5, maxFeeSat: 10 * _k);
    expect(gw.broadcast, hasLength(1), reason: '$e');
    expect(gw.rawRequests.toSet(), hasLength(25));
    expect(gw.count, 4,
        reason: 'two batches of ten and one of five, then the broadcast');
  });

  test('a send of 25 parents finishes inside the deadline at 300 ms a request',
      () async {
    final gw = _Gw()..delay = const Duration(milliseconds: 300);
    final coins = [
      for (var i = 0; i < 200; i++) _coin(gw.parents.pay(_k, _v1), 0, _k)
    ];
    final b = await _builder(gw, coins);
    final e = await send(b, 24.5, maxFeeSat: 10 * _k);
    expect(gw.broadcast, hasLength(1), reason: '$e');
    expect(gw.rawRequests.toSet(), hasLength(25));
  });

  test('a send that would read 120 parents is refused before it reads one',
      () async {
    final gw = _Gw()..limit = 100;
    final coins = [
      for (var i = 0; i < 120; i++) _coin(gw.parents.pay(_k, _v1), 0, _k)
    ];
    final b = await _builder(gw, coins);
    // 118 SOQ and the fee of spending them take all 120 coins.
    final e = await send(b, 118.0, maxFeeSat: 10 * _k);
    expect(e, isA<TooManyInputsException>());
    expect(gw.count, 0);
    expect(gw.broadcast, isEmpty);
  });

  test('a request in flight at the deadline still completes after it',
      () async {
    // Eleven parents: the first request answers at 300 ms, the second is in
    // flight at the deadline.
    final gw = _Gw()..delay = const Duration(milliseconds: 300);
    final b = await _builder(gw, [
      for (var i = 0; i < 11; i++)
        _coin(gw.parents.pay(_k, _v1), 0, _k)
    ], deadline: const Duration(milliseconds: 450));
    final e = await send(b, 10.5);
    expect(e, isA<TimeoutException>());
    final atThrow = gw.completedAfter;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(gw.count, 2, reason: 'none started after it');
    expect(atThrow, 1);
    expect(gw.completedAfter, 2, reason: 'the second ran on past the deadline');
    expect(gw.broadcast, isEmpty);
  });

  test('a batch that returns after the deadline before its timer fires: '
      'no further batch starts', () async {
    final gw = _Gw()..busy = const Duration(milliseconds: 400);
    final b = await _builder(gw, [
      for (var i = 0; i < 11; i++)
        _coin(gw.parents.pay(_k, _v1), 0, _k)
    ], deadline: const Duration(milliseconds: 300));
    final e = await send(b, 10.0);
    expect(gw.count, 1, reason: 'no second batch after the deadline');
    expect(e, isA<TimeoutException>());
    expect(gw.broadcast, isEmpty);
  });
}
