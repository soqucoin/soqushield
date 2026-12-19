// The Activity row of a send whose broadcast reply was lost, when a history
// sync lists the transaction before the wallet learns the send went through.
//
// The sync knows the id only as an entry of the address history. When it
// cannot read the raw transaction it lists a receipt of the change coin, and
// when it can it lists a send of the amount with the fee. Two places learn
// later that the id is this wallet's own send: the refresh that finds the
// record's transaction at the indexer, and a different send that settles the
// record first. Each must leave one row for the id, the send's own: type
// sent, the amount sent, at the confirmations and time it was listed with.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/key_service.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _shorsPerSoq = 100000000;
const _mainnetKey = 'soq_pending_broadcast_mainnet';
const _historyKey = 'soqshield_tx_history_mainnet';
const _tip = 777;

class _RefusingHttpClient implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      throw const SocketException('no network in tests');
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RefusingOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RefusingHttpClient();
}

Future<void> _settle([int turns = 40]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<void> _boot(ProviderContainer c) async {
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  await _settle();
}

/// An honest gateway and indexer, after lost_broadcast_refresh_test.dart's:
/// it takes the bytes it is given, answers -27 to bytes it already holds,
/// and lists only unspent coins. The reply to a broadcast it takes is lost.
/// The wallet's coins pay its own script and the indexer serves their
/// parents by id, so a sync that reads a send can tell what it spent.
class _Gateway {
  _Gateway(this.address, this.ownScript);
  final String address;
  final String ownScript;

  final TestParents parents = TestParents();
  late final Map<String, int> coins = {
    for (var i = 1; i <= 3; i++)
      '${parents.pay(100 * _shorsPerSoq, ownScript)}:0': 100 * _shorsPerSoq,
  };
  final Set<String> relayedHex = {};
  final Map<String, String> byTxid = {};
  final Set<String> spent = {};

  /// The address history the indexer lists.
  final List<Map<String, dynamic>> history = [];

  /// How many more raw lookups of an id the indexer answers; after that
  /// each one fails on both hosts. An id not named here is always answered.
  final Map<String, int> rawLookupsLeft = {};

  http.Response _ok(Object m) => http.Response(jsonEncode(m), 200);

  MockClient get client => MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'GET') {
          if (p.startsWith('/api/v2/multi-balance/')) {
            return _ok({
              'soq': {
                'confirmed': 300 * _shorsPerSoq,
                'unconfirmed': 0,
                'confirmed_soq': 300.0,
                'unconfirmed_soq': 0.0,
              }
            });
          }
          if (p == '/api/v2/tip') return _ok({'height': _tip});
          if (p == '/api/v2/utxos/$address') {
            return _ok({
              'utxos': [
                for (final c in coins.entries)
                  if (!spent.contains(c.key))
                    {
                      'txid': c.key.split(':').first,
                      'vout': int.parse(c.key.split(':').last),
                      'value': c.value,
                      'value_soq': c.value / _shorsPerSoq,
                      'height': 100,
                    }
              ]
            });
          }
          if (p.startsWith('/api/v2/utxos/')) return _ok({'utxos': []});
          if (p == '/api/v2/history/$address') {
            return _ok({'transactions': history});
          }
          if (p.startsWith('/api/v2/history/')) {
            return _ok({'transactions': []});
          }
          if (p.startsWith('/api/v2/tx/')) {
            final id = p.substring('/api/v2/tx/'.length);
            final left = rawLookupsLeft[id];
            if (left == 0) return http.Response('not found', 404);
            if (left != null) rawLookupsLeft[id] = left - 1;
            final raw = byTxid[id] ?? parents.answer([id])['result'];
            return raw == null
                ? http.Response('not found', 404)
                : _ok({'data': raw});
          }
          return http.Response('not found', 404);
        }
        return answerRpc(req, (body) async {
          switch (body['method']) {
            case 'estimatesmartfee':
              return _ok({
                'result': {'feerate': 0.001},
                'error': null
              });
            case 'getrawtransaction':
              final answer = parents.answer(body['params'] as List);
              return http.Response(
                  jsonEncode(answer), answer['error'] == null ? 200 : 500);
            case 'sendrawtransaction':
              final raw = (body['params'] as List).first as String;
              if (!relayedHex.add(raw)) {
                return http.Response(
                    jsonEncode({
                      'result': null,
                      'error': {
                        'code': -27,
                        'message': 'transaction already in block chain'
                      },
                    }),
                    500);
              }
              for (final i in TxParser.parse(raw).inputs) {
                spent.add('${i.prevTxid}:${i.prevVout}');
              }
              throw http.ClientException(
                  'Connection closed before full header was received');
            default:
              return _ok({'result': null, 'error': null});
          }
        });
      });
}

/// A 50 SOQ send whose reply was lost, as the history sync listed it.
typedef _Listed = ({
  _Gateway gw,
  WalletNotifier notifier,
  String txid,
  WalletTransaction row,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final mnemonic = kat['mnemonic'] as String;
  final mainnetAddress = (kat['vectors'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((v) =>
          v['network'] == 'mainnet' && v['accountIndex'] == 0)['address']
      as String;
  final recipient = KeyService().deriveAddress(
      Uint8List(WalletKeys.pubKeySize)..fillRange(0, 32, 7),
      SoqNetwork.mainnet);

  late ProviderContainer container;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    container = ProviderContainer();
  });

  tearDown(() async {
    await container.read(walletProvider.notifier).wipeWallet();
    container.dispose();
    HttpOverrides.global = null;
  });

  Future<void> bootWith(MockClient c) async {
    secureStore['soq_mnemonic_v2'] = mnemonic;
    secureStore['soq_address_v2'] = mainnetAddress;
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = SoqNetwork.mainnet.name;
    secureStore['soq_mainnet_switch_v1'] = 'kept';
    container.dispose();
    container = await http.runWithClient(() async {
      final pc = ProviderContainer();
      pc.read(walletProvider);
      return pc;
    }, () => c);
    await _boot(container);
  }

  Map<String, dynamic>? record() => secureStore[_mainnetKey] == null
      ? null
      : jsonDecode(secureStore[_mainnetKey]!) as Map<String, dynamic>;

  List<WalletTransaction> rows() =>
      container.read(walletProvider).recentTransactions;

  WalletTransaction rowOf(String txid) =>
      rows().singleWhere((t) => t.txid == txid);

  Future<Map<String, dynamic>> savedRowOf(String txid) async {
    final prefs = await SharedPreferences.getInstance();
    return (jsonDecode(prefs.getString(_historyKey)!) as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((e) => e['txid'] == txid);
  }

  /// Boots the wallet, makes a 50 SOQ send whose reply is lost, confirms it
  /// eight blocks deep, and runs the refresh in which the history sync lists
  /// it. The indexer answers [rawLookups] raw lookups of the send in that
  /// refresh. With 0 the sync lists a receipt of the change coin. With 1 the
  /// sync reads the transaction and lists a send of the amount with the fee,
  /// and the refresh's own lookup, which comes after the sync, fails. Either
  /// way the record stays, not found. With [deposit], a 5 SOQ payment from
  /// elsewhere is in the history as well.
  Future<_Listed> listedBySync(
      {required int rawLookups, bool deposit = false}) async {
    final ownScript = hex.encode(TxBuilder(
            RpcService(network: SoqNetwork.mainnet),
            UtxoService(RpcService(network: SoqNetwork.mainnet),
                network: SoqNetwork.mainnet))
        .scriptPubKeyForAddress(mainnetAddress));
    final gw = _Gateway(mainnetAddress, ownScript);
    if (deposit) {
      final id = gw.parents.pay(5 * _shorsPerSoq, ownScript);
      gw.coins['$id:0'] = 5 * _shorsPerSoq;
      gw.history.add({'txid': id, 'height': 700, 'confirmed': true});
    }
    await bootWith(gw.client);
    final notifier = container.read(walletProvider.notifier);

    await expectLater(
        notifier.sendTransaction(toAddress: recipient, amountSat: 50 * 100000000),
        throwsA(isA<BroadcastReplyLostException>()));
    final txid = record()!['txid'] as String;
    final raw = record()!['hex'] as String;
    final tx = TxParser.parse(raw);
    final changeAt =
        tx.outputs.indexWhere((o) => hex.encode(o.scriptPubKey) == ownScript);
    final changeSat = tx.outputs[changeAt].valueSat;
    final spentSat = tx.inputs.fold<int>(
        0, (sum, i) => sum + gw.coins['${i.prevTxid}:${i.prevVout}']!);
    final feeSat = spentSat - 50 * _shorsPerSoq - changeSat;
    expect(feeSat, greaterThan(0));

    gw.byTxid[txid] = raw;
    gw.coins['$txid:$changeAt'] = changeSat;
    gw.history.add({'txid': txid, 'height': _tip - 7, 'confirmed': true});
    gw.rawLookupsLeft[txid] = rawLookups;
    await notifier.refreshBalance();
    await _settle();

    expect(record()?['txid'], txid);
    expect(record()?['found'], isNot(true),
        reason: 'the refresh could not read the transaction');
    final row = rowOf(txid);
    expect(row.confirmations, 8);
    if (rawLookups == 0) {
      expect(row.type, TxType.received);
      expect(row.amount, changeSat / _shorsPerSoq);
    } else {
      expect(row.type, TxType.sent);
      expect(row.amount, (50 * _shorsPerSoq + feeSat) / _shorsPerSoq);
    }
    return (gw: gw, notifier: notifier, txid: txid, row: row);
  }

  /// The indexer serves the send, and the next refresh finds it there.
  Future<void> foundByRefresh(_Listed listed) async {
    listed.gw.rawLookupsLeft.remove(listed.txid);
    await listed.notifier.refreshBalance();
    await _settle();
    expect(record()?['txid'], listed.txid);
    expect(record()?['found'], isTrue,
        reason: 'the refresh marked the record found');
  }

  /// A different send: the builder sends the record's bytes again first,
  /// the node already holds them, and this send is not made.
  Future<void> settledByDifferentSend(_Listed listed) async {
    await expectLater(
        listed.notifier.sendTransaction(toAddress: recipient, amountSat: 10 * 100000000),
        throwsA(isA<EarlierSendSettledException>()));
    expect(record(), isNull, reason: 'the builder settled the record');
    expect(listed.gw.relayedHex, hasLength(1),
        reason: 'no second transaction was made');
  }

  /// The one row of the send is its own, where the sync listed it.
  Future<void> expectOwnRow(_Listed listed) async {
    final row = rowOf(listed.txid);
    expect(row.type, TxType.sent,
        reason: 'listed as ${row.type.name} ${row.amount}');
    expect(row.amount, 50.0);
    expect(row.confirmations, listed.row.confirmations);
    expect(row.timestamp, listed.row.timestamp);
    final saved = await savedRowOf(listed.txid);
    expect(saved['type'], TxType.sent.index);
    expect(saved['amount'], 50.0);
  }

  /// What must hold whatever the row of the send reads: no row is added,
  /// dropped or moved, each keeps its confirmations and time, and the
  /// deposit, which is no send of this wallet, stays the receipt it is.
  void expectRowsKept(_Listed listed, List<WalletTransaction> before) {
    final after = rows();
    expect(after.map((t) => t.txid), before.map((t) => t.txid));
    expect(after.map((t) => t.confirmations),
        before.map((t) => t.confirmations));
    expect(after.map((t) => t.timestamp), before.map((t) => t.timestamp));
    final deposit = after.singleWhere((t) => t.txid != listed.txid);
    expect(deposit.type, TxType.received);
    expect(deposit.amount, 5.0);
  }

  group('the refresh finds a lost-reply send at the indexer', () {
    test('a row the sync listed as a receipt of the change becomes the '
        'send\'s own row', () async {
      final listed = await listedBySync(rawLookups: 0);
      await foundByRefresh(listed);
      await expectOwnRow(listed);
    });

    test('a row the sync listed with the fee in its amount reads the amount '
        'sent', () async {
      final listed = await listedBySync(rawLookups: 1);
      await foundByRefresh(listed);
      await expectOwnRow(listed);
    });

    test('control: a deposit stays a receipt, and every row keeps its place, '
        'confirmations and time', () async {
      final listed = await listedBySync(rawLookups: 0, deposit: true);
      final before = rows();
      expect(before, hasLength(2));
      await foundByRefresh(listed);
      expectRowsKept(listed, before);
    });
  });

  group('a different send settles a lost-reply send', () {
    test('a row the sync listed as a receipt of the change becomes the '
        'send\'s own row', () async {
      final listed = await listedBySync(rawLookups: 0);
      await settledByDifferentSend(listed);
      await expectOwnRow(listed);
    });

    test('a row the sync listed with the fee in its amount reads the amount '
        'sent', () async {
      final listed = await listedBySync(rawLookups: 1);
      await settledByDifferentSend(listed);
      await expectOwnRow(listed);
    });

    test('control: a deposit stays a receipt, and every row keeps its place, '
        'confirmations and time', () async {
      final listed = await listedBySync(rawLookups: 0, deposit: true);
      final before = rows();
      expect(before, hasLength(2));
      await settledByDifferentSend(listed);
      expectRowsKept(listed, before);
    });
  });
}
