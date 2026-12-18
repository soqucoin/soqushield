// The record of a broadcast whose reply was lost, as the wallet's refresh
// settles it.
//
// The refresh is not serialised with sends or switches: it reads the record,
// waits on the indexer, and acts on what it read. What it does must leave a
// record the network may still hold for the next send, act only on the
// record it read and in the partition it read it from, and drop a record
// only once its transaction can no longer confirm.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hashlib/hashlib.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/key_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/utxo_service.dart';

import 'lite_test_support.dart';

const _shorsPerSoq = 100000000;
const _mainnetKey = 'soq_pending_broadcast_mainnet';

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

/// A transaction with one input, [prevTxid]:[vout], paying [valueSat] to a
/// script of no wallet here; its bytes and its id.
({String hex, String txid}) _spending(String prevTxid, int vout, int valueSat) {
  Uint8List le(int v, int bytes) => Uint8List.sublistView(
      ByteData(8)..setInt64(0, v, Endian.little), 0, bytes);
  final spk = hex.decode('5120${'cc' * 32}');
  final raw = (BytesBuilder()
        ..add(le(2, 4))
        ..add([1])
        ..add(hex.decode(prevTxid).reversed.toList())
        ..add(le(vout, 4))
        ..add([0])
        ..add(le(0xFFFFFFFF, 4))
        ..add([1])
        ..add(le(valueSat, 8))
        ..add([spk.length, ...spk])
        ..add(le(0, 4)))
      .toBytes();
  return (
    hex: hex.encode(raw),
    txid: hex.encode(
        sha256.convert(sha256.convert(raw).bytes).bytes.reversed.toList()),
  );
}

/// An honest gateway and indexer: relays what it is given, refuses a
/// double spend, lists only unspent coins, serves every relayed transaction
/// by id, and each coin's parent to `getrawtransaction`. The reply to one
/// broadcast, the first by default, is lost.
class _Gateway {
  _Gateway(this.address);
  final String address;

  final TestParents parents = TestParents();
  late final Map<String, int> coins = {
    for (var i = 1; i <= 3; i++)
      '${parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}')}:0': 100 * _shorsPerSoq,
  };
  final List<ParsedTx> relayed = [];
  final Set<String> relayedHex = {};
  final Map<String, String> byTxid = {};
  final Set<String> spent = {};
  int broadcasts = 0;

  /// Which broadcast's reply is lost.
  int lostReply = 1;

  /// The chain tip and the address history the indexer serves.
  int tip = 777;
  final List<Map<String, dynamic>> history = [];

  /// When set, an indexer lookup of a transaction waits on it.
  Completer<void>? holdTxLookup;

  /// Bytes the node refuses for policy, with the code and message it
  /// answers. They are never relayed.
  final Map<String, (int, String)> refused = {};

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
          if (p == '/api/v2/tip') return _ok({'height': tip});
          if (p == '/api/v2/utxos/$address') {
            return _ok({
              'utxos': [
                for (final c in coins.entries)
                  if (!spent.contains(c.key))
                    {
                      'txid': c.key.split(':').first,
                      'vout': 0,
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
            if (holdTxLookup != null && req.url.host.startsWith('mainnet')) {
              await holdTxLookup!.future;
            }
            final raw = byTxid[id];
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
              broadcasts++;
              final raw = (body['params'] as List).first as String;
              final refusal = refused[raw];
              if (refusal != null) return _refusal(refusal.$1, refusal.$2);
              if (relayedHex.contains(raw)) {
                return _refusal(-27, 'transaction already in mempool');
              }
              final tx = TxParser.parse(raw);
              final spends = [
                for (final i in tx.inputs) '${i.prevTxid}:${i.prevVout}'
              ];
              if (spends.any(spent.contains)) {
                return _refusal(-26, 'txn-mempool-conflict');
              }
              spent.addAll(spends);
              relayedHex.add(raw);
              relayed.add(tx);
              if (broadcasts == lostReply) {
                throw http.ClientException(
                    'Connection closed before full header was received');
              }
              return _ok({'result': 'f' * 64, 'error': null});
            default:
              return _ok({'result': null, 'error': null});
          }
        });
      });

  static http.Response _refusal(int code, String message) => http.Response(
      json.encode({
        'result': null,
        'error': {'code': code, 'message': message},
      }),
      500);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final mnemonic = kat['mnemonic'] as String;
  String address(String network) => (kat['vectors'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((v) =>
          v['network'] == network && v['accountIndex'] == 0)['address'] as String;
  final mainnetAddress = address('mainnet');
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

  void storeWallet(SoqNetwork network, String addr) {
    secureStore['soq_mnemonic_v2'] = mnemonic;
    secureStore['soq_address_v2'] = addr;
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = network.name;
    secureStore['soq_mainnet_switch_v1'] = 'kept';
  }

  Future<void> bootWith(MockClient c) async {
    container.dispose();
    container = await http.runWithClient(() async {
      final pc = ProviderContainer();
      pc.read(walletProvider);
      return pc;
    }, () => c);
    await _boot(container);
  }

  int paidTo(_Gateway gw, String to) {
    final script = hex.encode(TxBuilder(
            RpcService(network: SoqNetwork.mainnet),
            UtxoService(RpcService(network: SoqNetwork.mainnet),
                network: SoqNetwork.mainnet))
        .scriptPubKeyForAddress(to));
    var paid = 0;
    for (final tx in gw.relayed) {
      for (final o in tx.outputs) {
        if (hex.encode(o.scriptPubKey) == script) paid += o.valueSat;
      }
    }
    return paid;
  }

  Map<String, dynamic>? stored(String key) => secureStore[key] == null
      ? null
      : jsonDecode(secureStore[key]!) as Map<String, dynamic>;

  test('after a lost reply the refresh finds the send at the indexer, and '
      'the retry the screen asks for pays the recipient once', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress);
    await bootWith(gw.client);
    final notifier = container.read(walletProvider.notifier);

    Object? first;
    try {
      await notifier.sendTransaction(toAddress: recipient, amountSat: 50 * _shorsPerSoq);
    } catch (e) {
      first = e;
    }
    expect('$first', contains('Network error'));
    expect(gw.relayed, hasLength(1));

    // The indexer has the relayed transaction (as ElectrumX does from its
    // mempool), and the next poll runs.
    final record = stored(_mainnetKey)!;
    gw.byTxid[record['txid'] as String] = record['hex'] as String;
    await notifier.refreshBalance();
    await _settle();
    expect(stored(_mainnetKey)?['found'], isTrue,
        reason: 'the refresh marked the record found');

    // The person taps Send again, as the screen told them.
    Object? second;
    try {
      await notifier.sendTransaction(toAddress: recipient, amountSat: 50 * _shorsPerSoq);
    } catch (e) {
      second = e;
    }

    expect(paidTo(gw, recipient), 50 * _shorsPerSoq,
        reason: 'second send returned ${second ?? 'success'}; the recipient '
            'is paid by ${gw.relayed.length} transactions');
  });

  test('a network switch while the refresh looks up the mainnet record '
      'leaves the stagenet record and the stagenet history alone', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress);
    final mainTx = _spending('c' * 64, 0, 80 * _shorsPerSoq);
    final mainTxid = mainTx.txid;
    gw.byTxid[mainTxid] = mainTx.hex;
    secureStore[_mainnetKey] = jsonEncode({
      'hex': mainTx.hex,
      'txid': mainTxid,
      'toAddress': mainnetAddress,
      'amountSat': 8000000000,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });
    // A stagenet send whose reply was lost; the stagenet indexer does not
    // have it yet.
    final stagenetRecord = jsonEncode({
      'hex': 'bb',
      'txid': 'e' * 64,
      'toAddress': address('stagenet'),
      'amountSat': 100000000,
      'createdAt': '2026-12-03T11:00:00.000Z',
      'settled': false,
    });
    secureStore['soq_pending_broadcast_stagenet'] = stagenetRecord;
    gw.holdTxLookup = Completer<void>();

    unawaited(bootWith(gw.client));
    await _settle(80); // the boot refresh is held in the mainnet lookup

    await container.read(walletProvider.notifier).setNetwork(SoqNetwork.stagenet);
    await _settle();
    expect(secureStore['soq_pending_broadcast_stagenet'], stagenetRecord,
        reason: 'precondition: the stagenet refresh kept its record');

    gw.holdTxLookup!.complete();
    await _settle();

    expect(secureStore['soq_pending_broadcast_stagenet'], stagenetRecord,
        reason: 'the mainnet settlement must not delete the stagenet record');
    expect(
        container
            .read(walletProvider)
            .recentTransactions
            .where((t) => t.txid == mainTxid),
        isEmpty,
        reason: 'nor list the mainnet send in the stagenet history');
  });

  test('a send that writes a new record while the refresh looks up the old '
      'one keeps its record when the lookup answers', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress);
    // An earlier send whose reply was lost, on the network: the node knows
    // its bytes, and the indexer serves it once the held lookup is let go.
    final oldTx = _spending('c' * 64, 0, 80 * _shorsPerSoq);
    final oldTxid = oldTx.txid;
    gw.relayedHex.add(oldTx.hex);
    gw.byTxid[oldTxid] = oldTx.hex;
    secureStore[_mainnetKey] = jsonEncode({
      'hex': oldTx.hex,
      'txid': oldTxid,
      'toAddress': mainnetAddress,
      'amountSat': 8000000000,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });
    gw.lostReply = 2; // the reply to the new send's broadcast
    gw.holdTxLookup = Completer<void>();

    unawaited(bootWith(gw.client));
    await _settle(80); // the boot refresh is held in its lookup of the old send
    final notifier = container.read(walletProvider.notifier);

    // The send settles the old record itself (the node has it), and is not
    // made; the person sends again, and that reply is lost.
    Object? first;
    try {
      await notifier.sendTransaction(toAddress: recipient, amountSat: 50 * _shorsPerSoq);
    } catch (e) {
      first = e;
    }
    expect('$first', contains('EarlierSendSettled'));
    Object? second;
    try {
      await notifier.sendTransaction(toAddress: recipient, amountSat: 50 * _shorsPerSoq);
    } catch (e) {
      second = e;
    }
    expect('$second', contains('Network error'));
    final newRecord = stored(_mainnetKey)!;
    expect(newRecord['txid'], isNot(oldTxid));

    gw.holdTxLookup!.complete();
    await _settle();

    expect(stored(_mainnetKey)?['txid'], newRecord['txid'],
        reason: 'the refresh settled the old send; the new record stays');
    expect(stored(_mainnetKey)?['found'], isNot(true));
  });

  group('a record the indexer does not have, whose input another '
      'transaction spends', () {
    // The record spends a coin of the wallet; another transaction, from a
    // second device, spent that coin first and is in the address history.
    late _Gateway gw;
    late ({String hex, String txid}) record;

    Future<void> bootWithConflict(int conflictConfirmations) async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      gw = _Gateway(mainnetAddress)..tip = 1000;
      final coin = gw.coins.keys.first;
      final coinTxid = coin.split(':').first;
      gw.spent.add(coin);
      record = _spending(coinTxid, 0, 50 * _shorsPerSoq);
      final other = _spending(coinTxid, 0, 99 * _shorsPerSoq);
      gw.byTxid[other.txid] = other.hex;
      gw.history.add({
        'txid': other.txid,
        'height': gw.tip - conflictConfirmations + 1,
        'confirmed': true,
      });
      secureStore[_mainnetKey] = jsonEncode({
        'hex': record.hex,
        'txid': record.txid,
        'toAddress': recipient,
        'amountSat': 50 * _shorsPerSoq,
        'createdAt': '2026-12-03T10:00:00.000Z',
        'settled': false,
      });
      await bootWith(gw.client);
      await _settle();
    }

    test('goes once that transaction is 288 blocks deep', () async {
      await bootWithConflict(288);
      expect(secureStore[_mainnetKey], isNull,
          reason: 'its transaction can no longer confirm');
    });

    test('stays when the history id serves bytes of another transaction',
        () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      gw = _Gateway(mainnetAddress)..tip = 1000;
      final coin = gw.coins.keys.first;
      gw.spent.add(coin);
      record = _spending(coin.split(':').first, 0, 50 * _shorsPerSoq);
      // A deep history entry whose bytes are the record's own transaction.
      final id = 'e' * 64;
      gw.byTxid[id] = record.hex;
      gw.history.add({'txid': id, 'height': 1, 'confirmed': true});
      secureStore[_mainnetKey] = jsonEncode({
        'hex': record.hex,
        'txid': record.txid,
        'toAddress': recipient,
        'amountSat': 50 * _shorsPerSoq,
        'createdAt': '2026-12-03T10:00:00.000Z',
        'settled': false,
      });
      await bootWith(gw.client);
      await _settle();

      expect(stored(_mainnetKey)?['txid'], record.txid);
    });

    test('goes past ten entries the indexer cannot serve, on a later refresh',
        () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      gw = _Gateway(mainnetAddress)..tip = 1000;
      final coin = gw.coins.keys.first;
      final coinTxid = coin.split(':').first;
      gw.spent.add(coin);
      record = _spending(coinTxid, 0, 50 * _shorsPerSoq);
      for (var i = 0; i < 10; i++) {
        gw.history.add({
          'txid': (i + 1).toRadixString(16).padLeft(64, 'f'),
          'height': 600 + i,
          'confirmed': true,
        });
      }
      final other = _spending(coinTxid, 0, 99 * _shorsPerSoq);
      gw.byTxid[other.txid] = other.hex;
      gw.history.add({'txid': other.txid, 'height': 700, 'confirmed': true});
      // Already listed in Activity, so the history sync does not fetch it.
      SharedPreferences.setMockInitialValues({
        'soqshield_tx_history_mainnet': jsonEncode([
          {
            'txid': other.txid,
            'type': 1,
            'amount': 99.0,
            'timestamp': 0,
            'confirmations': 301,
          }
        ]),
      });
      secureStore[_mainnetKey] = jsonEncode({
        'hex': record.hex,
        'txid': record.txid,
        'toAddress': recipient,
        'amountSat': 50 * _shorsPerSoq,
        'createdAt': '2026-12-03T10:00:00.000Z',
        'settled': false,
      });
      await bootWith(gw.client);
      await _settle();
      await container.read(walletProvider.notifier).refreshBalance();
      await _settle();

      expect(secureStore[_mainnetKey], isNull);
    });

    test('stays while that transaction is less than 288 blocks deep',
        () async {
      await bootWithConflict(287);
      expect(stored(_mainnetKey)?['txid'], record.txid);
    });
  });

  test('bytes the indexer serves under the record\'s txid that are another '
      'transaction leave the record unfound', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress);
    final record = _spending('c' * 64, 0, 80 * _shorsPerSoq);
    gw.byTxid[record.txid] = _spending('d' * 64, 0, 80 * _shorsPerSoq).hex;
    secureStore[_mainnetKey] = jsonEncode({
      'hex': record.hex,
      'txid': record.txid,
      'toAddress': recipient,
      'amountSat': 80 * _shorsPerSoq,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });

    await bootWith(gw.client);
    await _settle();

    expect(stored(_mainnetKey)?['txid'], record.txid);
    expect(stored(_mainnetKey)?['found'], isNot(true));
  });

  test('a record whose transaction is at the indexer, unconfirmed, stays',
      () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress)..tip = 1000;
    final coin = gw.coins.keys.first;
    gw.spent.add(coin);
    final record = _spending(coin.split(':').first, 0, 50 * _shorsPerSoq);
    gw.byTxid[record.txid] = record.hex;
    gw.history.add({'txid': record.txid, 'height': 0, 'confirmed': false});
    secureStore[_mainnetKey] = jsonEncode({
      'hex': record.hex,
      'txid': record.txid,
      'toAddress': recipient,
      'amountSat': 50 * _shorsPerSoq,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });

    await bootWith(gw.client);
    await _settle();

    expect(stored(_mainnetKey)?['txid'], record.txid);
  });

  test('a record the node refuses for policy, whose coins stay unspent, '
      'stays after a refresh and holds back the next send', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final gw = _Gateway(mainnetAddress);
    final coin = gw.coins.keys.first;
    final record = _spending(coin.split(':').first, 0, 50 * _shorsPerSoq);
    gw.refused[record.hex] = (-26, 'min relay fee not met');
    secureStore[_mainnetKey] = jsonEncode({
      'hex': record.hex,
      'txid': record.txid,
      'toAddress': recipient,
      'amountSat': 50 * _shorsPerSoq,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });

    await bootWith(gw.client);
    final notifier = container.read(walletProvider.notifier);
    await notifier.refreshBalance();
    await _settle();
    expect(stored(_mainnetKey)?['txid'], record.txid,
        reason: 'no transaction spends its coins, so nothing rules it out');

    await expectLater(
        notifier.sendTransaction(toAddress: recipient, amountSat: 10 * _shorsPerSoq),
        throwsA(isA<BroadcastUnsettledException>()
            .having((e) => e.reason, 'reason', 'min relay fee not met')));
    expect(gw.relayed, isEmpty);
    expect(stored(_mainnetKey)?['txid'], record.txid);
  });
}
