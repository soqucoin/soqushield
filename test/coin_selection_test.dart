// Coin selection against a fee that grows with the input count.
//
// An input signed with ML-DSA-44 is about 976 virtual bytes, about 976,000
// shors of fee at the least rate a send is priced at, so the fee is a
// FUNCTION of how many coins are chosen. Selection
// used to price a guessed two inputs and the builder then re-priced the real
// count without re-selecting, so a send needing three or more inputs could
// come up short against its own fee and be refused while the wallet plainly
// held the money.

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

/// The least rate a send is priced at, in shors per kB of virtual size:
/// what a fee is never allowed below.
const _floorPerKb = 1000000;

/// What [inputCount] inputs and [outputCount] outputs cost at the floor:
/// their virtual size, a quarter of the weight rounded up, and one byte of
/// margin.
int _feeAtFloor(int inputCount, int outputCount) {
  final weight = 4 * (10 + 41 * inputCount + 43 * outputCount) +
      2 +
      3741 * inputCount;
  return _floorPerKb * ((weight + 3) ~/ 4 + 1) ~/ 1000;
}

/// The parents of the coins [_wallet] and [_add] make.
final _parents = TestParents();

/// A node that quotes the least rate and accepts whatever it is handed.
/// [broadcast] captures the raw hex the builder actually sent.
RpcService _rpc({void Function(String hex)? broadcast}) => RpcService(
      client: rpcMock((body) async {
        switch (body['method']) {
          case 'estimatesmartfee':
            return http.Response(
                json.encode({'result': {'feerate': 0.01}, 'error': null}), 200);
          case 'getrawtransaction':
            return http.Response(
                json.encode(_parents.answer(body['params'] as List)), 200);
          case 'sendrawtransaction':
            broadcast?.call((body['params'] as List).first as String);
            return http.Response(
                json.encode({'result': 'f' * 64, 'error': null}), 200);
          default:
            // decoderawtransaction and friends — the builder treats a failure
            // here as non-fatal bookkeeping.
            return http.Response(
                json.encode({'result': null, 'error': null}), 200);
        }
      }),
      network: SoqNetwork.mainnet,
    );

/// A wallet of [count] confirmed SOQ coins worth [valueSat] each.
Future<UtxoService> _wallet(RpcService rpc, int count, int valueSat) async {
  final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
  for (var i = 0; i < count; i++) {
    await utxos.addUtxo(Utxo(
      txid: _parents.pay(valueSat, '5120${'bb' * 32}'),
      vout: 0,
      value: valueSat / 100000000,
      valueSat: valueSat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
    ));
  }
  return utxos;
}

/// Adds [count] confirmed coins of [valueSat] in [asset] to [utxos].
Future<void> _add(UtxoService utxos, int count, int valueSat, AssetType asset,
    {int seed = 0}) async {
  for (var i = 0; i < count; i++) {
    await utxos.addUtxo(Utxo(
      txid: _parents.pay(valueSat, '5120${'bb' * 32}'),
      vout: 0,
      value: valueSat / 100000000,
      valueSat: valueSat,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
      assetType: asset,
    ));
  }
}

/// The fee bound a send screen that quoted these many-input sends would
/// pass. These cases are about which coins are taken, so it is wide.
const int _shownFeeSat = 10 * 100000000;

Future<String> _sendUsdsoq(TxBuilder b, double amount) => b.sendTransaction(
      toAddress: _address,
      amountSat: (amount * 100000000).round(),
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      maxFeeSat: _shownFeeSat,
      assetType: AssetType.usdsoq,
    );

Future<String> _send(TxBuilder b, double amountSoq) => b.sendTransaction(
      toAddress: _address,
      amountSat: (amountSoq * 100000000).round(),
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      maxFeeSat: _shownFeeSat,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  group('a wallet of many small coins can spend', () {
    test('2.0 SOQ across 100 coins of 0.02 sends 0.25 SOQ', () async {
      // The shape that was refused as short of funds: largest-first needs 25
      // inputs, whose real fee is ~0.245 SOQ. 0.25 + 0.245 = 0.495 SOQ out
      // of 2.0 held. 25 inputs are the most one transaction takes
      // (TxBuilder.maxTxLaneWeight); test/send_input_cap_test.dart holds a
      // send that needs more.
      String? raw;
      final rpc = _rpc(broadcast: (h) => raw = h);
      final utxos = await _wallet(rpc, 100, 2000000); // 0.02 SOQ each
      expect(utxos.soqBalance, closeTo(2.0, 1e-9));

      final txid = await _send(TxBuilder(rpc, utxos), 0.25);
      expect(txid, TxParser.parse(raw!).txid);
      expect(TxParser.parse(raw!).inputs, hasLength(25));
    });

    test('3.0 SOQ across 60 coins of 0.05 sends 1.0 SOQ', () async {
      // A second shape the old code refused: it priced two inputs, stopped
      // early, and came up short against the fee of the inputs it had taken.
      // 25 inputs cover it.
      String? raw;
      final rpc = _rpc(broadcast: (h) => raw = h);
      final utxos = await _wallet(rpc, 60, 5000000); // 0.05 SOQ each
      final txid = await _send(TxBuilder(rpc, utxos), 1.0);
      expect(txid, TxParser.parse(raw!).txid);
    });

    test('the common case — few large coins — is unchanged', () async {
      String? raw;
      final rpc = _rpc(broadcast: (h) => raw = h);
      final utxos = await _wallet(rpc, 5, 100000000); // 1 SOQ each
      final txid = await _send(TxBuilder(rpc, utxos), 3.5);
      expect(txid, TxParser.parse(raw!).txid);
    });
  });

  group('the fee the transaction pays is the fee selection priced for', () {
    test('a multi-input send deducts exactly its own fee', () async {
      String? raw;
      final rpc = _rpc(broadcast: (h) => raw = h);
      // Coins of 0.1 SOQ: the 12 this send takes leave 8,187,000 shors,
      // change the builder pays out. Coins of 0.05 SOQ would leave 496,000,
      // under 0.01 SOQ, which stays in the fee.
      final utxos = await _wallet(rpc, 60, 10000000);
      await _send(TxBuilder(rpc, utxos), 1.0);

      // Read the broadcast transaction back with the app's own parser: the
      // fee is what went in minus what came out, and it must equal the fee
      // function evaluated at the REAL input count.
      final tx = TxParser.parse(raw!);
      expect(tx.inputs, hasLength(12));
      final inSat = tx.inputs.length * 10000000;
      final outSat =
          tx.outputs.fold<int>(0, (sum, o) => sum + o.valueSat);
      final feePaid = inSat - outSat;

      expect(feePaid, _feeAtFloor(tx.inputs.length, tx.outputs.length),
          reason: 'the deducted fee must match the priced fee exactly');
      // Recipient + change, and the recipient gets exactly what was asked.
      expect(tx.outputs.length, 2);
      expect(tx.outputs.first.valueSat, 100000000);
      expect(outSat, inSat - feePaid);
    });
  });

  group('a refusal is honest about what is there', () {
    test('a genuinely short wallet reports its real balance', () async {
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 3, 100000000); // 3.0 SOQ
      await expectLater(
        _send(TxBuilder(rpc, utxos), 10.0),
        throwsA(isA<InsufficientFundsException>()
            .having((e) => e.available, 'available', closeTo(3.0, 1e-9))
            .having((e) => e.requested, 'requested', 10.0)),
      );
    });

    test('the figure is the wallet balance, not a partial selection total',
        () async {
      // The old message reported the running total of the coins it had picked
      // up before giving up — "0.21 SOQ available" on a 1.0 SOQ wallet — which
      // sent people hunting for funds that were never missing.
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 100, 1000000); // 1.0 SOQ
      try {
        await _send(TxBuilder(rpc, utxos), 5.0);
        fail('expected a refusal');
      } on InsufficientFundsException catch (e) {
        expect(e.available, closeTo(1.0, 1e-9));
      }
    });

    test('coins worth less than their own input fee refuse, and terminate',
        () async {
      // Each 0.001 SOQ coin costs ~0.0098 SOQ of fee to spend, so adding
      // coins makes the shortfall WIDEN. Selection must stop, not spin.
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 200, 100000); // 0.001 SOQ each = 0.2 SOQ
      await expectLater(
        _send(TxBuilder(rpc, utxos), 0.1),
        throwsA(isA<InsufficientFundsException>()),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('a USDSOQ send prices its SOQ fee for the COMBINED input count', () {
    test('many USDSOQ inputs make the SOQ side select more fee coins',
        () async {
      // 3 USDSOQ coins of 0.4 fund a 1.0 USDSOQ send. Those three inputs cost
      // fee on the SOQ side even though they carry none of their own, so the
      // SOQ selection has to price 3 + its own count. A callback that dropped
      // u.length would price one SOQ input (~0.0112 SOQ), take a single
      // 0.03 coin, and leave the transaction under-funded against its real
      // size: five inputs cost ~0.0502 SOQ.
      const soqCoin = 3000000; // 0.03 SOQ
      String? raw;
      final rpc = _rpc(broadcast: (h) => raw = h);
      final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
      await _add(utxos, 3, 40000000, AssetType.usdsoq);
      await _add(utxos, 20, soqCoin, AssetType.soq, seed: 100);

      await _sendUsdsoq(TxBuilder(rpc, utxos), 1.0);
      expect(raw, isNotNull);

      final tx = TxParser.parse(raw!);
      final soqFeeInputs = tx.inputs.length - 3;
      expect(soqFeeInputs, 2,
          reason: 'one SOQ coin of 0.03 cannot pay the fee for a transaction '
              'that already carries three USDSOQ inputs');

      // The fee actually paid covers the REAL input count, and the USDSOQ
      // value is CONSERVED: the fee comes off the SOQ side only, never out of
      // the amount the recipient was promised.
      final inSat = 3 * 40000000 + soqFeeInputs * soqCoin;
      final outSat = tx.outputs.fold<int>(0, (sum, o) => sum + o.valueSat);
      expect(inSat - outSat,
          greaterThanOrEqualTo(
              _feeAtFloor(tx.inputs.length, tx.outputs.length)),
          reason: 'the SOQ side must fund the COMBINED input count');
      expect(tx.outputs.first.valueSat, 100000000,
          reason: 'the USDSOQ recipient gets exactly the amount approved');
    });

    test('the refusal prices the input count that actually failed', () async {
      // One USDSOQ input plus two SOQ coins of 0.005: the three-input fee is
      // above what the SOQ side holds, so selection fails. The message must
      // name the fee for three inputs, not for a guessed one.
      final rpc = _rpc();
      final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
      await _add(utxos, 1, 100000000, AssetType.usdsoq);
      await _add(utxos, 2, 500000, AssetType.soq, seed: 100);

      await expectLater(
        _sendUsdsoq(TxBuilder(rpc, utxos), 1.0),
        throwsA(isA<InsufficientFundsException>().having(
          (e) => e.requested,
          'requested',
          closeTo(_feeAtFloor(3, 3) / 100000000, 0.0000001),
        )),
      );
    });
  });

  group('UtxoService.selectUtxosForVariableFee', () {
    test('stops at the first count that covers amount + its own fee', () async {
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 10, 100000000); // 1 SOQ each

      final sel = utxos.selectUtxosForVariableFee(
          250000000, (n) => _feeAtFloor(n, 2)); // 2.5 SOQ
      expect(sel, isNotNull);
      final total = Utxo.totalValueSat(sel!);
      expect(total, greaterThanOrEqualTo(250000000 + _feeAtFloor(sel.length, 2)));
      // One coin fewer would not have covered it.
      expect(total - 100000000,
          lessThan(250000000 + _feeAtFloor(sel.length - 1, 2)));
    });

    test('a reserved coin is not offered to a second selection', () async {
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 4, 100000000);
      final first = utxos.selectUtxosForVariableFee(
          100000000, (n) => _feeAtFloor(n, 2))!;
      utxos.reserveUtxos(first);

      final second = utxos.selectUtxosForVariableFee(
          100000000, (n) => _feeAtFloor(n, 2));
      for (final u in second ?? const <Utxo>[]) {
        expect(first.map((f) => f.outpoint), isNot(contains(u.outpoint)));
      }
    });

    test('the fixed-fee overload still behaves as before', () async {
      final rpc = _rpc();
      final utxos = await _wallet(rpc, 5, 100000000);
      final sel = utxos.selectUtxos(250000000, 50000000);
      expect(Utxo.totalValueSat(sel!), greaterThanOrEqualTo(300000000));
    });
  });
}
