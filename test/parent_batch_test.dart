// The parents of a send's coins are fetched in JSON-RPC batches, and each
// answer is matched to its call by id. A batch answer that does not hold one
// answer for each call is refused, and a parent answered under another
// coin's id fails the hash check, so nothing is signed.

import 'dart:convert';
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
final _spk = '5120${'bb' * 32}';

/// A gateway that answers each batch with the honest answers, then lets
/// [tamper] change the list before it is sent.
class _Gw {
  final parents = TestParents();
  final broadcast = <String>[];
  final batches = <List<String>>[];
  List<dynamic> Function(List<Map<String, dynamic>> answers) tamper =
      (answers) => answers;

  /// A whole-request refusal in place of every answer, as the route sends it.
  http.Response? refusal;

  late final http.Client client = MockClient((req) async {
    if (refusal != null) return refusal!;
    final body = json.decode(req.body);
    if (body is Map<String, dynamic>) {
      if (body['method'] == 'sendrawtransaction') {
        broadcast.add((body['params'] as List).first as String);
      }
      return http.Response(
          json.encode({
            'result': null,
            'error': {'code': -26, 'message': 'stop here'},
            'id': body['id'],
          }),
          200);
    }
    final calls = (body as List).cast<Map<String, dynamic>>();
    batches.add([for (final c in calls) (c['params'] as List).first as String]);
    return http.Response(
        json.encode(tamper([
          for (final c in calls)
            {...parents.answer(c['params'] as List), 'id': c['id']}
        ])),
        200);
  });
}

RpcService _rpc(_Gw gw) =>
    RpcService(client: gw.client, network: SoqNetwork.mainnet);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('getRawTransactionHexes', () {
    test('each call carries its txid as its id, and the answers come back by '
        'txid whatever their order', () async {
      final gw = _Gw()..tamper = (answers) => answers.reversed.toList();
      final a = gw.parents.pay(_k, _spk);
      final b = gw.parents.pay(2 * _k, _spk);
      final hexes = await _rpc(gw).getRawTransactionHexes([a, b]);
      expect(gw.batches, [
        [a, b]
      ]);
      expect(hexes.keys, unorderedEquals([a, b]));
      expect(hexes[a], gw.parents.answer([a])['result']);
      expect(hexes[b], gw.parents.answer([b])['result']);
    });

    test('an answer missing is refused', () async {
      final gw = _Gw()..tamper = (answers) => answers.sublist(1);
      final a = gw.parents.pay(_k, _spk);
      final b = gw.parents.pay(2 * _k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a, b]),
          throwsA(isA<FormatException>()));
    });

    test('an answer to no call is refused', () async {
      final gw = _Gw()
        ..tamper = (answers) => [
              answers.first,
              {...answers.last, 'id': 'c' * 64}
            ];
      final a = gw.parents.pay(_k, _spk);
      final b = gw.parents.pay(2 * _k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a, b]),
          throwsA(isA<FormatException>()));
    });

    test('an answer repeated in place of another is refused', () async {
      final gw = _Gw()..tamper = (answers) => [answers.first, answers.first];
      final a = gw.parents.pay(_k, _spk);
      final b = gw.parents.pay(2 * _k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a, b]),
          throwsA(isA<FormatException>()));
    });

    test('an answer with no id or an id that is not text is refused',
        () async {
      for (final id in [null, 7]) {
        final gw = _Gw()
          ..tamper = (answers) => [
                {...answers.first, 'id': id}
              ];
        final a = gw.parents.pay(_k, _spk);
        await expectLater(_rpc(gw).getRawTransactionHexes([a]),
            throwsA(isA<FormatException>()),
            reason: 'id $id');
      }
    });

    test('a call the node refuses throws its error', () async {
      final gw = _Gw();
      final a = gw.parents.pay(_k, _spk);
      await expectLater(
          _rpc(gw).getRawTransactionHexes([a, 'd' * 64]),
          throwsA(isA<RpcException>().having((e) => e.code, 'code', -5)));
    });

    test('an error that is not an object is refused', () async {
      final gw = _Gw()
        ..tamper = (answers) => [
              {...answers.first, 'error': 'no'}
            ];
      final a = gw.parents.pay(_k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a]),
          throwsA(isA<FormatException>()));
    });

    test('a batch refused whole with 429 throws the route\'s error', () async {
      final gw = _Gw()
        ..refusal = http.Response(
            json.encode({
              'jsonrpc': '1.0',
              'result': null,
              'error': {'code': -429, 'message': 'Rate limit exceeded'},
              'id': null,
            }),
            429);
      final a = gw.parents.pay(_k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a]),
          throwsA(isA<RpcException>().having((e) => e.code, 'code', -429)));
    });

    test('a 429 with no JSON throws its status', () async {
      final gw = _Gw()..refusal = http.Response('<html>429</html>', 429);
      final a = gw.parents.pay(_k, _spk);
      await expectLater(_rpc(gw).getRawTransactionHexes([a]),
          throwsA(isA<RpcException>().having((e) => e.code, 'code', 429)));
    });

    test('no call, more than ten, or a txid twice is not sent', () async {
      final gw = _Gw();
      final rpc = _rpc(gw);
      final eleven = [for (var i = 0; i < 11; i++) gw.parents.pay(_k, _spk)];
      for (final txids in [
        <String>[],
        eleven,
        [eleven.first, eleven.first],
      ]) {
        expect(() => rpc.getRawTransactionHexes(txids), throwsArgumentError);
      }
      expect(gw.batches, isEmpty);
    });
  });

  group('the builder', () {
    final (pk, sk) = DilithiumNative.instance
        .keypairFromSeed(Uint8List(32)..fillRange(0, 32, 7));

    Future<Object?> send(_Gw gw, List<int> coinsSat, double amount) async {
      final rpc = _rpc(gw);
      final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
      for (final sat in coinsSat) {
        await utxos.addUtxo(Utxo(
          txid: gw.parents.pay(sat, _spk),
          vout: 0,
          value: sat / _k,
          valueSat: sat,
          scriptPubKey: _spk,
          address: _address,
          confirmations: 6,
        ));
      }
      try {
        await TxBuilder(rpc, utxos).sendTransaction(
          toAddress: _address,
          amountSat: (amount * _k).round(),
          secretKey: sk,
          publicKey: pk,
          myAddress: _address,
          feePerKb: 0.001,
          maxFeeSat: 10 * _k,
        );
        return null;
      } catch (e) {
        return e;
      }
    }

    test('two parents answered under each other\'s ids are not signed',
        () async {
      final gw = _Gw()
        ..tamper = (answers) => [
              {...answers[0], 'id': answers[1]['id']},
              {...answers[1], 'id': answers[0]['id']},
            ];
      final e = await send(gw, [5 * _k, 6 * _k], 10.0);
      expect(e, isA<InputValueMismatchException>());
      expect(gw.broadcast, isEmpty);
    });

    test('a batch with an answer missing is not signed', () async {
      final gw = _Gw()
        ..tamper =
            (answers) => answers.length > 1 ? answers.sublist(1) : answers;
      final e = await send(gw, [5 * _k, 6 * _k], 10.0);
      expect(e, isA<FormatException>());
      expect(gw.broadcast, isEmpty);
    });

    test('25 parents go in batches of ten, each parent once', () async {
      final gw = _Gw();
      final e = await send(gw, List.filled(25, _k), 24.0);
      expect(gw.batches.map((b) => b.length), [10, 10, 5]);
      expect(gw.batches.expand((b) => b).toSet(), hasLength(25));
      expect(gw.broadcast, hasLength(1), reason: '$e');
    });
  });
}
