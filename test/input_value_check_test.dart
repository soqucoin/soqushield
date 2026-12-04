// A send signs only coin values its parent transactions hold.
//
// Each input's signature commits to that input's own value only (the witness
// signature hash takes the spent coin's value for the input being signed), so
// the value signed must be the coin's value on chain. The builder reads it
// from the coin's parent transaction, checked against the coin's txid, and
// signs nothing when the value the gateway reported differs.
import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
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
const _spkHex = '5120bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Uint8List _sha256d(List<int> x) =>
    Uint8List.fromList(sha256.convert(sha256.convert(x).bytes).bytes);

Uint8List _le(int v, int n) {
  final d = ByteData(8)..setInt64(0, v, Endian.little);
  return Uint8List.sublistView(d, 0, n);
}

/// A parent transaction, serialized here and not by the app: version 2, one
/// input spending a made-up outpoint [seed], and one output per value in
/// [valuesSat] paying [_spkHex].
class _Parent {
  final String hexTx;
  final String txid;
  _Parent._(this.hexTx, this.txid);
  factory _Parent(int seed, List<int> valuesSat) {
    final spk = hex.decode(_spkHex);
    final b = BytesBuilder()
      ..add(_le(2, 4))
      ..add([1])
      ..add(Uint8List(32)..fillRange(0, 32, seed))
      ..add(_le(0, 4))
      ..add([0])
      ..add(_le(0xFFFFFFFF, 4))
      ..add([valuesSat.length]);
    for (final v in valuesSat) {
      b
        ..add(_le(v, 8))
        ..add([spk.length, ...spk]);
    }
    b.add(_le(0, 4));
    final raw = b.toBytes();
    return _Parent._(
        hex.encode(raw), hex.encode(_sha256d(raw).reversed.toList()));
  }
}

/// What the gateway answers `getrawtransaction` with, by txid.
final _served = <String, String>{};
final _broadcast = <String>[];

http.Client _gateway() => MockClient((req) async {
      final body = json.decode(req.body) as Map<String, dynamic>;
      final params = body['params'] as List;
      switch (body['method']) {
        case 'sendrawtransaction':
          _broadcast.add(params.first as String);
          return http.Response(
              json.encode({
                'result': null,
                'error': {'code': -26, 'message': 'rejected'}
              }),
              200);
        case 'getrawtransaction':
          final raw = _served[params.first as String];
          return http.Response(
              json.encode(raw == null
                  ? {
                      'result': null,
                      'error': {
                        'code': -5,
                        'message': 'No such mempool or blockchain transaction'
                      }
                    }
                  : {'result': raw, 'error': null}),
              200);
      }
      return http.Response(json.encode({'result': null, 'error': null}), 200);
    });

/// A wallet whose tracker holds coin i at outpoint [outpoints] i with the
/// value the gateway reported, [reportedSat] i.
Future<TxBuilder> _wallet(
    List<(String, int)> outpoints, List<int> reportedSat) async {
  final rpc = RpcService(client: _gateway(), network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (var i = 0; i < reportedSat.length; i++) {
    await utxos.addUtxo(Utxo(
      txid: outpoints[i].$1,
      vout: outpoints[i].$2,
      value: reportedSat[i] / _k,
      valueSat: reportedSat[i],
      scriptPubKey: _spkHex,
      address: _address,
      confirmations: 6,
    ));
  }
  return TxBuilder(rpc, utxos);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const a = 6 * _k, b = 5 * _k, under = _k ~/ 2;
  final native = DilithiumNative.instance;
  final (pk, sk) = native.keypairFromSeed(Uint8List(32)..fillRange(0, 32, 7));
  late _Parent pa, pb;
  late List<(String, int)> coins;

  setUp(() {
    installSecureStorageMock();
    _broadcast.clear();
    _served.clear();
    pa = _Parent(1, [a]);
    pb = _Parent(2, [b]);
    _served[pa.txid] = pa.hexTx;
    _served[pb.txid] = pb.hexTx;
    coins = [(pa.txid, 0), (pb.txid, 0)];
  });

  Future<Object?> send(List<(String, int)> outpoints, List<int> reported,
      {int? maxFeeSat}) async {
    try {
      await (await _wallet(outpoints, reported)).sendTransaction(
        toAddress: _address,
        amountSoq: 10.0,
        secretKey: sk,
        publicKey: pk,
        myAddress: _address,
        feePerKb: 0.001,
        maxFeeSat: maxFeeSat,
      );
      return null;
    } catch (e) {
      return e;
    }
  }

  test('two sends, each with one coin reported low, are not signed', () async {
    final quote = (await _wallet(coins, [a, b]))
        .quoteSoqFee(amountSat: 10 * _k, feePerKb: 0.001)!;
    await send(coins, [a - under, b], maxFeeSat: quote.feeSat);
    await send(coins, [a, b - under], maxFeeSat: quote.feeSat);
    expect(_broadcast, isEmpty,
        reason: 'a coin reported at another value than its parent '
            'transaction holds is never signed for');
  });

  test('a coin reported high is not signed for', () async {
    await send(coins, [a + under, b]);
    expect(_broadcast, isEmpty);
  });

  test('a parent that does not hash to the coin txid is not taken', () async {
    // The gateway answers for coin A with another transaction that pays the
    // low value it reported.
    _served[pa.txid] = _Parent(3, [a - under]).hexTx;
    await send(coins, [a - under, b]);
    expect(_broadcast, isEmpty);
  });

  test('a coin whose output index is not in its parent is not signed for',
      () async {
    await send([(pa.txid, 1), (pb.txid, 0)], [a, b]);
    expect(_broadcast, isEmpty);
  });

  test('a coin whose parent the gateway does not serve is not signed for',
      () async {
    _served.remove(pb.txid);
    await send(coins, [a, b]);
    expect(_broadcast, isEmpty);
  });

  test('control: coins reported at their true values are signed', () async {
    // The parent of coin B also pays an output before it, so the value is
    // read from the coin's own output index.
    final pb2 = _Parent(4, [7 * _k, b]);
    _served[pb2.txid] = pb2.hexTx;
    await send([(pa.txid, 0), (pb2.txid, 1)], [a, b]);
    expect(_broadcast, hasLength(1),
        reason: 'the send is signed and offered to the gateway');
  });
}
