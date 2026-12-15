// Two sends spliced into one, against the check of each coin's value on its
// parent transaction; the gateway serves each coin's true parent.
//
// The bound holds each send to the fee computed from the coin values the
// gateway reports. Each input's signature commits to that input's own value
// only (the witness signature hash takes `amount` for the input being signed).
// Two sends of the same payment, each refused at broadcast and each with one
// coin's value reported low by the same amount, sign the same inputs and the
// same outputs. One input's signature from each then makes a transaction whose
// signatures all verify against the coins' true values and which pays more fee
// than the figure shown. The test passes when no such pair can be produced.
import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:hashlib/hashlib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

final _broadcast = <String>[];
late TestParents _parents;

http.Client _gateway() => rpcMock((body) async {
      if (body['method'] == 'getrawtransaction') {
        return http.Response(
            json.encode(_parents.answer(body['params'] as List)), 200);
      }
      if (body['method'] == 'sendrawtransaction') {
        _broadcast.add((body['params'] as List).first as String);
        return http.Response(
            json.encode({
              'result': null,
              'error': {'code': -26, 'message': 'rejected'}
            }),
            200);
      }
      return http.Response(json.encode({'result': null, 'error': null}), 200);
    });

late List<String> _coinTxids;
String _txid(int i) => _coinTxids[i - 1];

Future<TxBuilder> _wallet(List<int> reportedSat) async {
  final rpc = RpcService(client: _gateway(), network: SoqNetwork.mainnet);
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (var i = 0; i < reportedSat.length; i++) {
    await utxos.addUtxo(Utxo(
      txid: _txid(i + 1),
      vout: 0,
      value: reportedSat[i] / _k,
      valueSat: reportedSat[i],
      scriptPubKey: _spkHex,
      address: _address,
      confirmations: 6,
    ));
  }
  return TxBuilder(rpc, utxos);
}

// ── An independent reading of a segwit transaction ──
class _Reader {
  final Uint8List b;
  int p = 0;
  _Reader(this.b);
  Uint8List take(int n) => Uint8List.sublistView(b, p, p += n);
  int u8() => b[p++];
  int u32() => ByteData.sublistView(take(4)).getUint32(0, Endian.little);
  int i64() => ByteData.sublistView(take(8)).getInt64(0, Endian.little);
  int varint() {
    final f = u8();
    if (f < 0xfd) return f;
    if (f == 0xfd) return ByteData.sublistView(take(2)).getUint16(0, Endian.little);
    return u32();
  }
}

class _Tx {
  final List<Uint8List> outpoints = []; // 36 bytes each
  final List<Uint8List> outputs = []; // serialized CTxOut each
  final List<int> outputValues = [];
  final List<List<Uint8List>> witness = [];
  _Tx(String rawHex) {
    final r = _Reader(Uint8List.fromList(hex.decode(rawHex)));
    expect(r.u32(), 2);
    expect([r.u8(), r.u8()], [0, 1], reason: 'segwit marker and flag');
    final nIn = r.varint();
    for (var i = 0; i < nIn; i++) {
      outpoints.add(Uint8List.fromList(r.take(36)));
      r.take(r.varint());
      expect(r.u32(), 0xFFFFFFFF);
    }
    final nOut = r.varint();
    for (var i = 0; i < nOut; i++) {
      final start = r.p;
      outputValues.add(r.i64());
      r.take(r.varint());
      outputs.add(Uint8List.fromList(r.b.sublist(start, r.p)));
    }
    for (var i = 0; i < nIn; i++) {
      final n = r.varint();
      witness.add([for (var j = 0; j < n; j++) Uint8List.fromList(r.take(r.varint()))]);
    }
    expect(r.u32(), 0);
    expect(r.p, r.b.length);
  }
}

Uint8List _sha256d(List<int> x) =>
    Uint8List.fromList(sha256.convert(sha256.convert(x).bytes).bytes);

Uint8List _le(int v, int n) {
  final d = ByteData(8)..setInt64(0, v, Endian.little);
  return Uint8List.sublistView(d, 0, n);
}

/// The witness signature hash, laid out as the node lays it out: version,
/// hashPrevouts, hashSequence, outpoint, scriptCode, the spent coin's value,
/// sequence, hashOutputs, lock time, SIGHASH_ALL.
Uint8List _sighash(_Tx tx, int nIn, int valueSat) {
  final spk = hex.decode(_spkHex);
  final pre = BytesBuilder()
    ..add(_le(2, 4))
    ..add(_sha256d([for (final o in tx.outpoints) ...o]))
    ..add(_sha256d([for (final _ in tx.outpoints) ..._le(0xFFFFFFFF, 4)]))
    ..add(tx.outpoints[nIn])
    ..add([spk.length, ...spk])
    ..add(_le(valueSat, 8))
    ..add(_le(0xFFFFFFFF, 4))
    ..add(_sha256d([for (final o in tx.outputs) ...o]))
    ..add(_le(0, 4))
    ..add(_le(1, 4));
  return _sha256d(pre.toBytes());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    installSecureStorageMock();
    _broadcast.clear();
    _parents = TestParents();
  });

  test('two refused sends cannot be spliced into one that pays more fee than '
      'the figure shown', () async {
    const a = 6 * _k, b = 5 * _k, under = _k ~/ 2;
    _coinTxids = [_parents.pay(a, _spkHex), _parents.pay(b, _spkHex)];
    final native = DilithiumNative.instance;
    final (pk, sk) = native.keypairFromSeed(Uint8List(32)..fillRange(0, 32, 7));

    final quote = (await _wallet([a, b]))
        .quoteSoqFee(amountSat: 10 * _k, feePerKb: 0.001)!;

    Future<void> send(List<int> reported) async {
      try {
        await (await _wallet(reported)).sendTransaction(
          toAddress: _address,
          amountSat: 10 * _k,
          secretKey: sk,
          publicKey: pk,
          myAddress: _address,
          feePerKb: 0.001,
          maxFeeSat: quote.feeSat,
        );
      } catch (_) {}
    }

    await send([a - under, b]); // first try: coin A reported low, refused
    await send([a, b - under]); // the retry: coin B reported low, refused
    // After the change: neither send with a misreported coin is signed, so
    // no pair exists to splice.
    expect(_broadcast, isEmpty,
        reason: 'a send with a coin reported off its parent was signed');

    // Control: two sends at the true values both sign, with the same inputs
    // and outputs; their splice verifies and pays exactly the quote.
    await send([a, b]);
    await send([a, b]);
    expect(_broadcast, hasLength(2), reason: 'control: both sends signed');

    final t1 = _Tx(_broadcast[0]), t2 = _Tx(_broadcast[1]);
    final iA = t1.outpoints.indexWhere((o) => hex.encode(o.sublist(0, 32)) ==
        hex.encode(hex.decode(_txid(1)).reversed.toList()));
    final iB = 1 - iA;
    expect(hex.encode([for (final o in t2.outpoints) ...o]),
        hex.encode([for (final o in t1.outpoints) ...o]));
    expect(t2.outputValues, t1.outputValues);

    // The spliced transaction: A's signature from the retry, B's from the first.
    final spliced = t1..witness[iA] = t2.witness[iA];
    final trueValue = {iA: a, iB: b};
    for (final i in [iA, iB]) {
      final sigWithType = spliced.witness[i][0];
      final sig = Uint8List.sublistView(sigWithType, 0, sigWithType.length - 1);
      expect(native.verify(sig, _sighash(spliced, i, trueValue[i]!), pk), isTrue,
          reason: 'input $i verifies against its true value');
      expect(native.verify(sig, _sighash(spliced, i, trueValue[i]! - under), pk),
          isFalse,
          reason: 'control: input $i does not verify against another value');
    }

    final paid = a + b - spliced.outputValues.fold<int>(0, (s, v) => s + v);
    expect(paid, lessThanOrEqualTo(quote.feeSat),
        reason: 'the screen showed a fee of ${quote.feeSat} koinu and the '
            'spliced transaction pays $paid koinu');
  });
}
