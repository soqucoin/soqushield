// The record of a broadcast: it is written before the request and read
// before any send, it fails closed, and an earlier send the node refuses
// without a word of blocks a fresh one.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:soqushield/models/pending_broadcast.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/models/wallet_record.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;
final _journalKey =
    WalletRecord.scopeKey(WalletRecord.primaryId, 'soq_pending_broadcast_mainnet');

/// What the node answers a second broadcast of bytes it refused the first
/// time, and whether it can hand the transaction back by id.
enum _Then { missingInputs, undecodable, noAnswer }

/// A gateway whose first broadcast gets no reply. Whether the bytes were
/// relayed then, and what the node says of them afterwards, is the case.
class _Gateway {
  _Gateway({required this.relayFirst, required this.then});

  final bool relayFirst;
  final _Then then;
  final List<ParsedTx> relayed = [];
  final List<String> relayedHex = [];
  final Set<String> _spent = {};
  String? _firstHex;
  int broadcasts = 0;

  /// The parents of the wallet's coins, served to `getrawtransaction`.
  final TestParents parents = TestParents();

  http.Client get client => rpcMock((body) async {
        switch (body['method']) {
          case 'estimatesmartfee':
            return http.Response(
                json.encode({'result': {'feerate': 0.001}, 'error': null}),
                200);
          case 'sendrawtransaction':
            broadcasts++;
            final raw = (body['params'] as List).first as String;
            if (broadcasts == 1) {
              _firstHex = raw;
              if (relayFirst) {
                final tx = TxParser.parse(raw);
                _spent.addAll(
                    tx.inputs.map((i) => '${i.prevTxid}:${i.prevVout}'));
                relayed.add(tx);
                relayedHex.add(raw);
              }
              throw http.ClientException('Connection closed');
            }
            if (raw == _firstHex) {
              // The earlier bytes again.
              switch (then) {
                case _Then.missingInputs:
                  return _refusal(-25, 'Missing inputs');
                case _Then.undecodable:
                  return _refusal(-22, 'TX decode failed');
                case _Then.noAnswer:
                  throw http.ClientException('Connection closed');
              }
            }
            final tx = TxParser.parse(raw);
            final spends = tx.inputs.map((i) => '${i.prevTxid}:${i.prevVout}');
            if (spends.any(_spent.contains)) {
              return _refusal(-26, 'txn-mempool-conflict');
            }
            _spent.addAll(spends);
            relayed.add(tx);
            relayedHex.add(raw);
            return http.Response(
                json.encode({'result': 'f' * 64, 'error': null}), 200);
          case 'getrawtransaction':
            final answer = parents.answer(body['params'] as List);
            return http.Response(
                json.encode(answer), answer['error'] == null ? 200 : 500);
          default:
            return http.Response(
                json.encode({'result': null, 'error': null}), 200);
        }
      });

  static http.Response _refusal(int code, String message) => http.Response(
      json.encode({
        'result': null,
        'error': {'code': code, 'message': message},
      }),
      500);
}

class _Wallet {
  _Wallet(this.gateway)
      : rpc = RpcService(client: gateway.client, network: SoqNetwork.mainnet) {
    utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    builder = TxBuilder(rpc, utxos);
  }

  final _Gateway gateway;
  final RpcService rpc;
  late final UtxoService utxos;
  late final TxBuilder builder;

  /// Two confirmed coins of 100 SOQ, each output 0 of a parent the gateway
  /// serves.
  Future<void> fund() async {
    for (var i = 1; i <= 2; i++) {
      await utxos.addUtxo(Utxo(
        txid: gateway.parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}'),
        vout: 0,
        value: 100.0,
        valueSat: 100 * _shorsPerSoq,
        scriptPubKey: '5120${'bb' * 32}',
        address: _address,
        confirmations: 6,
      ));
    }
  }

  /// One tap on Send for 50 SOQ. Returns what the send threw, or null.
  Future<Object?> send() async {
    try {
      await builder.sendTransaction(
        toAddress: _address,
        amountSat: 50 * _shorsPerSoq,
        secretKey: Uint8List(WalletKeys.secKeySize),
        publicKey: Uint8List(WalletKeys.pubKeySize),
        myAddress: _address,
        confidential: false,
      );
      return null;
    } catch (e) {
      return e;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  test('the record is written before the request, and a record that cannot '
      'be written stops the send before any broadcast', () async {
    final wallet = _Wallet(_Gateway(relayFirst: true, then: _Then.noAnswer));
    await wallet.fund();
    secureStorageWriteFailures.add(_journalKey);

    final error = await wallet.send();

    expect(error, isA<SendJournalException>());
    expect(wallet.gateway.broadcasts, 0);
  });

  test('a record that cannot be read stops the send', () async {
    final wallet = _Wallet(_Gateway(relayFirst: true, then: _Then.noAnswer));
    await wallet.fund();
    secureStorageReadFailures.add(_journalKey);

    final error = await wallet.send();

    expect(error, isA<SendJournalException>());
    expect(wallet.gateway.broadcasts, 0);
  });

  test('a lost reply leaves the record in storage, not only in memory',
      () async {
    final wallet = _Wallet(_Gateway(relayFirst: true, then: _Then.noAnswer));
    await wallet.fund();

    await wallet.send();

    final stored = PendingBroadcast.fromJson(
        json.decode(secureStore[_journalKey]!) as Map<String, dynamic>);
    expect(stored.hex, wallet.gateway.relayedHex.single);
    expect(stored.settled, isFalse);
  });

  test('the earlier bytes refused for their inputs, with no word of the '
      'transaction, block a fresh send', () async {
    final wallet =
        _Wallet(_Gateway(relayFirst: true, then: _Then.missingInputs));
    await wallet.fund();
    await wallet.send(); // relayed, reply lost
    // The coin it spent is gone from the live set, as the indexer would show.
    await wallet.utxos.syncFromRemote([wallet.utxos.utxos[1]]);

    final error = await wallet.send();

    expect(error, isA<BroadcastUnsettledException>());
    expect(wallet.gateway.relayed, hasLength(1),
        reason: 'no fresh transaction while the earlier one is unsettled');
    expect(secureStore[_journalKey], isNotNull, reason: 'the record stays');
  });

  test('bytes the node cannot read never entered the network: the record '
      'goes and a fresh send follows', () async {
    final wallet =
        _Wallet(_Gateway(relayFirst: false, then: _Then.undecodable));
    await wallet.fund();
    await wallet.send(); // not relayed, reply lost
    expect(secureStore[_journalKey], isNotNull);

    final error = await wallet.send();

    expect(error, isNull);
    expect(wallet.gateway.relayed, hasLength(1));
    expect(secureStore[_journalKey], isNull);
  });

  test('a record whose delete and tombstone both failed is not read back as '
      'unanswered', () async {
    final rpc = RpcService(
        client: _Gateway(relayFirst: true, then: _Then.noAnswer).client,
        network: SoqNetwork.mainnet);
    final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    final record = PendingBroadcast(
      hex: 'aa',
      txid: 'b' * 64,
      toAddress: _address,
      amountSat: _shorsPerSoq,
      createdAt: DateTime(2026, 12, 3),
    );
    await utxos.setPendingBroadcast(record);
    secureStorageDeleteFailures.add(_journalKey);
    secureStorageWriteFailures.add(_journalKey);

    await utxos.clearPendingBroadcast(record.txid, utxos.pendingScope);
    secureStorageDeleteFailures.clear();
    secureStorageWriteFailures.clear();

    expect(await utxos.pendingBroadcast(), isNull);
    expect(secureStore[_journalKey], isNull,
        reason: 'the next read finishes the delete');
  });

  test('a settled record whose delete failed is a tombstone, never an '
      'unanswered broadcast', () async {
    final rpc = RpcService(
        client: _Gateway(relayFirst: true, then: _Then.noAnswer).client,
        network: SoqNetwork.mainnet);
    final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    final record = PendingBroadcast(
      hex: 'aa',
      txid: 'b' * 64,
      toAddress: _address,
      amountSat: _shorsPerSoq,
      createdAt: DateTime(2026, 12, 3),
    );
    await utxos.setPendingBroadcast(record);
    secureStorageDeleteFailures.add(_journalKey);

    await utxos.clearPendingBroadcast(record.txid, utxos.pendingScope);

    final stored = PendingBroadcast.fromJson(
        json.decode(secureStore[_journalKey]!) as Map<String, dynamic>);
    expect(stored.settled, isTrue);
    final fresh = UtxoService(rpc, network: SoqNetwork.mainnet);
    expect(await fresh.pendingBroadcast(), isNull);
  });

  // A clear whose delete and tombstone both failed is remembered by key and
  // txid. The same send rebuilt (same coins and outputs, a new witness) has
  // the same txid, and its record must not be taken for that clear.
  test('a record written after a clear of the same txid that could not be '
      'written is read back as unanswered', () async {
    final rpc = RpcService(
        client: _Gateway(relayFirst: true, then: _Then.noAnswer).client,
        network: SoqNetwork.mainnet);
    final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    final txid = 'b' * 64;
    PendingBroadcast record(String hex) => PendingBroadcast(
          hex: hex,
          txid: txid,
          toAddress: _address,
          amountSat: 50 * _shorsPerSoq,
          createdAt: DateTime(2026, 12, 4),
        );

    // The clear fails on the delete and on the tombstone, and so does the
    // next read's attempt to finish it.
    await utxos.setPendingBroadcast(record('aa'));
    secureStorageDeleteFailures.add(_journalKey);
    secureStorageWriteFailures.add(_journalKey);
    await utxos.clearPendingBroadcast(txid, utxos.pendingScope);
    secureStorageDeleteFailures.add(_journalKey);
    secureStorageWriteFailures.add(_journalKey);
    expect(await utxos.pendingBroadcast(), isNull);

    // Storage recovers; the rebuilt send is recorded and its reply is lost.
    await utxos.setPendingBroadcast(record('cc'));
    expect((json.decode(secureStore[_journalKey]!) as Map)['hex'], 'cc');

    // A network switch and back drops the copy in memory.
    await utxos.setNetwork(SoqNetwork.stagenet);
    await utxos.setNetwork(SoqNetwork.mainnet);

    final read = await utxos.pendingBroadcast();
    expect(read?.hex, 'cc',
        reason: 'an unanswered broadcast must be settled, not dropped');
    expect(secureStore[_journalKey], isNotNull);
  });
}
