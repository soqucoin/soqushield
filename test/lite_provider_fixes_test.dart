// The six wallet-provider findings of the lite build's automated review, one
// case each, red before its fix:
//   1. a cold start sums only SOQ outputs into the balance (a cached USDSOQ
//      output from a 2.1 upgrade is not SOQ);
//   2. a wipe retires the refresh in flight, so its late reply writes nothing;
//   3. a wipe deletes, by name, the keys earlier builds wrote through a default
//      storage instance (social sign-in, the pending swap);
//   4. the UTXO write loop stops at a switch, so an old network's output never
//      lands in the new partition;
//   5. overlapping switch requests resolve to the last selection;
//   6. a history save lands under the partition selected when it was called.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/tx_history_service.dart';
import 'package:soqushield/services/tx_parser.dart';

import 'lite_test_support.dart';

const _mainnetHosts = {'mainnet-rpc.soqu.org', 'mainnet-api.soqu.org'};

/// One confirmed output in the on-disk UTXO format (Utxo.toJson). A USDSOQ
/// output carries the v7 witness program, which the loader treats as the
/// definitive asset tag.
Map<String, dynamic> _cachedUtxo(String address,
        {required double value, bool usdsoq = false, String txid = 'ab'}) =>
    {
      'txid': txid * 32,
      'vout': 0,
      'value': value,
      'valueSat': (value * 100000000).round(),
      'scriptPubKey': '${usdsoq ? '5720' : '5120'}${'00' * 32}',
      'address': address,
      'height': 100,
      'confirmations': 10,
      'locked': false,
      'assetType': usdsoq ? 1 : 0,
      'visibility': 0,
    };

/// One output in the REST bridge's shape (BalanceService.getUtxos).
Map<String, dynamic> _remoteUtxo(String txid, int vout, double soq) => {
      'txid': txid * 32,
      'vout': vout,
      'value_soq': soq,
      'value': (soq * 100000000).round(),
      'height': 100,
    };

/// Refuses every request the app opens outside a mock client.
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

Future<WalletState> _boot(ProviderContainer c) async {
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  await _settle();
  return c.read(walletProvider);
}

/// Waits until the mocked storage has seen [call], or fails.
Future<void> _untilCall(String call) async {
  for (var i = 0; i < 400; i++) {
    if (secureStorageCalls.contains(call)) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('the storage never saw "$call"');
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
  final stagenetAddress = address('stagenet');

  late ProviderContainer container;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    container = ProviderContainer();
  });

  tearDown(() async {
    for (final hold in secureStorageWriteHolds.values) {
      if (!hold.isCompleted) hold.complete();
    }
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
    // The one-time move to Mainnet is decided for these existing installs.
    secureStore['soq_mainnet_switch_v1'] = 'kept';
  }

  /// The REST bridge for both networks: 42 SOQ confirmed on mainnet, 0 on
  /// stagenet, tip 777, [mainnetUtxos] for the mainnet address, nothing else.
  /// The mainnet balance reply waits on [holdMainnetBalance] when given, the
  /// first history request on [holdMainnetHistory] and the first raw
  /// transaction request on [holdRaw]. Node calls go to [rpc] when given and
  /// are refused otherwise.
  MockClient client({
    Completer<void>? holdMainnetBalance,
    List<Map<String, dynamic>> mainnetUtxos = const [],
    List<Map<String, dynamic>> mainnetHistory = const [],
    Completer<void>? holdMainnetHistory,
    Completer<void>? holdRaw,
    Future<http.Response> Function(Map<String, dynamic> body)? rpc,
    List<Uri>? requests,
    Map<String, String> rawTxs = const {},
  }) {
    http.Response ok(Map<String, dynamic> m) => http.Response(jsonEncode(m), 200);
    var historyHeldOnce = false;
    var rawHeldOnce = false;
    Map<String, dynamic> soq(double v) => {
          'soq': {
            'confirmed': (v * 100000000).round(),
            'unconfirmed': 0,
            'confirmed_soq': v,
            'unconfirmed_soq': 0.0,
          }
        };
    return MockClient((req) async {
      requests?.add(req.url);
      final p = req.url.path;
      if (req.method != 'GET') {
        if (rpc == null) return http.Response('rpc refused', 400);
        return answerRpc(req, rpc);
      }
      if (p == '/api/v2/multi-balance/$mainnetAddress') {
        if (holdMainnetBalance != null) await holdMainnetBalance.future;
        return ok(soq(42.0));
      }
      if (p == '/api/v2/multi-balance/$stagenetAddress') return ok(soq(0.0));
      if (p == '/api/v2/tip') return ok({'height': 777});
      if (p == '/api/v2/utxos/$mainnetAddress') return ok({'utxos': mainnetUtxos});
      if (p.startsWith('/api/v2/utxos/')) return ok({'utxos': []});
      if (p == '/api/v2/history/$mainnetAddress') {
        // Only the FIRST history request waits: the sync it holds is the
        // one a later sync must neither join across a switch nor wait on.
        if (holdMainnetHistory != null && !historyHeldOnce) {
          historyHeldOnce = true;
          await holdMainnetHistory.future;
        }
        return ok({'transactions': mainnetHistory});
      }
      if (p.startsWith('/api/v2/history/')) return ok({'transactions': []});
      if (p.startsWith('/api/v2/tx/')) {
        if (holdRaw != null && !rawHeldOnce) {
          // Only the FIRST raw request waits, as the history request above.
          rawHeldOnce = true;
          await holdRaw.future;
        }
        final raw = rawTxs[p.substring('/api/v2/tx/'.length)];
        return raw == null ? http.Response('not found', 404) : ok({'data': raw});
      }
      return http.Response('not found', 404);
    });
  }

  /// The services create their HTTP clients when the provider is built, so
  /// the build happens inside the mock client's zone.
  Future<void> bootWith(MockClient c) async {
    container.dispose();
    container = await http.runWithClient(() async {
      final pc = ProviderContainer();
      pc.read(walletProvider);
      return pc;
    }, () => c);
    await _boot(container);
  }

  test('1. a cold start counts only the SOQ outputs of the cached set', () async {
    storeWallet(SoqNetwork.stagenet, stagenetAddress);
    secureStore['soq_utxo_set_stagenet'] = jsonEncode([
      _cachedUtxo(stagenetAddress, value: 5.0),
      _cachedUtxo(stagenetAddress, value: 7.0, usdsoq: true, txid: 'cd'),
    ]);
    final s = await _boot(container);
    expect(s.balance, 5.0,
        reason: 'a cached USDSOQ output from the 2.1 build is not SOQ');
  });

  test('2. a wipe retires the refresh in flight; its late reply writes nothing',
      () async {
    final hold = Completer<void>();
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client(holdMainnetBalance: hold));
    await container.read(walletProvider.notifier).wipeWallet();
    expect(container.read(walletProvider).hasWallet, isFalse);
    hold.complete();
    await _settle();
    final s = container.read(walletProvider);
    expect(s.balance, 0, reason: 'the held balance must not land after the wipe');
    expect(s.blockHeight, 0, reason: 'nor the chain tip');
    expect(s.recentTransactions, isEmpty);
    expect(secureStore, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('soqshield_tx_history_')),
        isEmpty);
  });

  test('2b. a wipe and a restore retire the refresh in flight; the replaced '
      'wallet\'s coins do not come back', () async {
    // ⛔ Stopping the timers does not cancel a reply already awaited. The
    // balance for wallet A is held across the change of wallet; when it
    // lands, the rest of that refresh runs — getUtxos for A's address, then
    // a write of A's outputs into the partition the restored wallet now
    // reads, unless the generation advanced. The change of wallet is a wipe
    // and then a restore: a restore on a device that holds a wallet writes
    // nothing (onboarding_overwrite_test.dart).
    final hold = Completer<void>();
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client(
      holdMainnetBalance: hold,
      mainnetUtxos: [_remoteUtxo('ef', 0, 5.0)],
    ));

    // A different wallet takes A's place while A's reply is still held.
    await container.read(walletProvider.notifier).wipeWallet();
    await container.read(walletProvider.notifier).restoreFromMnemonic(
        'legal winner thank year wave sausage worth useful legal winner '
        'thank year wave sausage worth useful legal will');
    expect(secureStore['soq_utxo_set_mainnet'], anyOf(isNull, '[]'),
        reason: 'the wipe cleared the replaced wallet\'s coins');

    hold.complete();
    await _settle();

    expect(secureStore['soq_utxo_set_mainnet'], anyOf(isNull, '[]'),
        reason: "the held refresh belonged to the wallet that was replaced; "
            'its outputs must not be written back');
    expect(container.read(walletProvider).balance, 0,
        reason: 'nor may its 42 SOQ reach the restored wallet');
  });

  test('2c. a wipe and a restore clear the replaced wallet\'s history on '
      'EVERY network', () async {
    // clear() removes only the partition that is open. The replaced wallet's
    // rows on the other network survived, and switching the restored wallet
    // over read them into its Activity feed. The change of wallet is a wipe
    // and then a restore: a restore on a device that holds a wallet writes
    // nothing (onboarding_overwrite_test.dart).
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    SharedPreferences.setMockInitialValues({
      'soqshield_tx_history_mainnet': jsonEncode([
        {'txid': 'aa' * 32, 'type': 1, 'amount': 2.0, 'timestamp': 1700000000000, 'confirmations': 3}
      ]),
      'soqshield_tx_history_stagenet': jsonEncode([
        {'txid': 'bb' * 32, 'type': 1, 'amount': 9.0, 'timestamp': 1700000000000, 'confirmations': 3}
      ]),
    });
    await bootWith(client());

    await container.read(walletProvider.notifier).wipeWallet();
    await container.read(walletProvider.notifier).restoreFromMnemonic(
        'legal winner thank year wave sausage worth useful legal winner '
        'thank year wave sausage worth useful legal will');
    await _settle();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('soqshield_tx_history_mainnet'),
        anyOf(isNull, '[]'), reason: 'the open network');
    expect(prefs.getString('soqshield_tx_history_stagenet'), isNull,
        reason: "the replaced wallet's rows on the network that is not open "
            'are still its rows');
  });

  test('2d. a broadcast whose reply was lost is settled by the refresh when '
      'the indexer has it, with no send and one history row', () async {
    // The person never has to try the send again, and the send screen's
    // balance gate never stands in the way: the refresh finds the
    // transaction at the indexer, marks the record found, and lists the send
    // once. The record stays for a retry, which returns this txid.
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    final parents = TestParents();
    final txid = parents.pay(80 * 100000000, '5120${'cc' * 32}');
    final raw = parents.answer([txid])['result'] as String;
    secureStore['soq_pending_broadcast_mainnet'] = jsonEncode({
      'hex': raw,
      'txid': txid,
      'toAddress': mainnetAddress,
      'amountSat': 8000000000,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });
    await bootWith(client(rawTxs: {txid: raw}));
    await _settle();
    await container.read(walletProvider.notifier).refreshBalance();
    await _settle();

    expect(
        (jsonDecode(secureStore['soq_pending_broadcast_mainnet']!)
            as Map<String, dynamic>)['found'],
        isTrue,
        reason: 'the indexer has the transaction: the record is found');
    final rows = container
        .read(walletProvider)
        .recentTransactions
        .where((t) => t.txid == txid);
    expect(rows, hasLength(1));
    expect(rows.single.amount, 80.0);
  });

  test('2e. a record the indexer does not have stays', () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    secureStore['soq_pending_broadcast_mainnet'] = jsonEncode({
      'hex': 'aa',
      'txid': 'd' * 64,
      'toAddress': mainnetAddress,
      'amountSat': 100000000,
      'createdAt': '2026-12-03T10:00:00.000Z',
      'settled': false,
    });
    await bootWith(client());
    await _settle();

    expect(secureStore['soq_pending_broadcast_mainnet'], isNotNull);
    expect(container.read(walletProvider).recentTransactions, isEmpty);
  });

  group('4. a received transaction is listed once', () {
    // A deposit is discovered by the history sync alone (a send is recorded
    // at broadcast), and the sync asks the indexer for the raw transaction
    // of every unknown id. Here that request is refused, so the sync falls
    // back to the live coin of the deposit, as it does when its budget is
    // spent; the row is the same either way.
    final txid = 'ab' * 32;
    final deposit = _remoteUtxo('ab', 0, 5.0);
    final listed = {'txid': txid, 'height': 700, 'confirmed': true};

    Iterable<WalletTransaction> rows() =>
        container.read(walletProvider).recentTransactions.where((t) => t.txid == txid);

    test('4a. two refreshes in flight list the deposit once', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final history = <Map<String, dynamic>>[];
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: history));
      expect(rows(), isEmpty);
      history.add(listed);

      // The 30-second poll and a pull to refresh, together.
      final n = container.read(walletProvider.notifier);
      await Future.wait([n.refreshBalance(), n.refreshBalance()]);
      await _settle();

      expect(rows(), hasLength(1),
          reason: 'each sync in flight found the deposit new');
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('soqshield_tx_history_mainnet')!) as List;
      expect(saved.where((e) => e['txid'] == txid), hasLength(1));
    });

    test('4b. a history that lists the deposit twice lists it once', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      await bootWith(client(
        mainnetUtxos: [deposit],
        mainnetHistory: [
          {'txid': txid, 'height': 0, 'confirmed': false},
          listed,
        ],
      ));

      expect(rows(), hasLength(1));
    });

    test('4c. a later refresh does not list the deposit again', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: [listed]));
      expect(rows(), hasLength(1));

      await container.read(walletProvider.notifier).refreshBalance();
      await _settle();

      expect(rows(), hasLength(1));
    });

    test('4e. a mempool entry listed before its confirmed twin takes the '
        'confirmed height', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      await bootWith(client(
        mainnetUtxos: [deposit],
        mainnetHistory: [
          {'txid': txid, 'height': 0, 'confirmed': false},
          listed,
        ],
      ));

      expect(rows().single.confirmations, 777 - 700 + 1,
          reason: 'the tip is 777 and the deposit confirmed at 700');
    });

    test('4f. a row discovered from the mempool takes its confirmations '
        'from the height it is listed at later', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final history = <Map<String, dynamic>>[
        {'txid': txid, 'height': 0, 'confirmed': false},
      ];
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: history));
      expect(rows().single.confirmations, 0);

      history[0] = listed;
      await container.read(walletProvider.notifier).refreshBalance();
      await _settle();

      expect(rows(), hasLength(1));
      expect(rows().single.confirmations, 777 - 700 + 1);
    });

    test('4g. a refresh awaited while a sync runs ends when the sync does',
        () async {
      // The Activity screen's spinner awaits the refresh. A caller that
      // finds a sync running joins it rather than returning at once.
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final hold = Completer<void>();
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: [listed],
          holdMainnetHistory: hold));
      // The boot's own sync is held at the history request.
      final n = container.read(walletProvider.notifier);
      var done = false;
      final awaited = n.refreshBalance().then((_) => done = true);
      await _settle(8);
      expect(done, isFalse, reason: 'the sync it joined is still held');
      expect(rows(), isEmpty);

      hold.complete();
      await awaited;
      await _settle();

      expect(done, isTrue);
      expect(rows(), hasLength(1));
    });

    /// Neither the state nor any saved partition holds the deposit.
    Future<void> expectNothingListed() async {
      expect(container.read(walletProvider).recentTransactions, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys()) {
        final v = prefs.get(k);
        if (v is String) expect(v.contains(txid), isFalse, reason: 'key $k');
      }
    }

    test('4h. a sync retired by a network switch neither blocks the next '
        'sync nor writes past its generation', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final hold = Completer<void>();
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: [listed],
          holdMainnetHistory: hold));
      // The boot's own sync is held at the history request.
      await _settle(4);
      expect(rows(), isEmpty);
      final n = container.read(walletProvider.notifier);

      // A new generation: its refresh runs while the old sync is held.
      await n.setNetwork(SoqNetwork.stagenet);
      var done = false;
      final next = n.refreshBalance().then((_) => done = true);
      await _settle();
      expect(done, isTrue,
          reason: 'the held sync of the old generation did not block it');

      // Released while the wallet stays on the other network.
      hold.complete();
      await next;
      await _settle();

      expect(container.read(walletProvider).network, SoqNetwork.stagenet);
      await expectNothingListed();
    });

    test('4k. a sync retired by a network switch while it fetches a raw '
        'transaction writes nothing', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final hold = Completer<void>();
      await bootWith(client(
          mainnetUtxos: [deposit], mainnetHistory: [listed], holdRaw: hold));
      // The boot's own sync has read the history and is held at the raw
      // request for the deposit.
      await container
          .read(walletProvider.notifier)
          .setNetwork(SoqNetwork.stagenet);
      await _settle();

      hold.complete();
      await _settle();

      expect(container.read(walletProvider).network, SoqNetwork.stagenet);
      await expectNothingListed();
    });

    test('4i. a refresh that joins a running sync lists a deposit that '
        'sync read the history too early to see', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final early = 'cd' * 32;
      final utxos = [_remoteUtxo('cd', 0, 3.0)];
      final history = <Map<String, dynamic>>[
        {'txid': early, 'height': 700, 'confirmed': true},
      ];
      final hold = Completer<void>();
      final requests = <Uri>[];
      await bootWith(client(
          mainnetUtxos: utxos,
          mainnetHistory: history,
          holdRaw: hold,
          requests: requests));
      // The boot's own sync has read the history and is held at the raw
      // request for the earlier transaction.
      final n = container.read(walletProvider.notifier);

      // The deposit arrives; the poll, a pull to refresh and the burst all
      // find the boot's sync running.
      utxos.add(deposit);
      history.add({'txid': txid, 'height': 0, 'confirmed': false});
      final joined = Future.wait(
          [n.refreshBalance(), n.refreshBalance(), n.refreshBalance()]);
      await _settle(8);
      hold.complete();
      await joined;

      expect(rows(), hasLength(1),
          reason: 'the refresh the spinner awaited ended without the deposit '
              'its own balance already counts');
      expect(container.read(walletProvider).recentTransactions
          .where((t) => t.txid == early), hasLength(1));
      expect(
          requests.where((u) => u.path == '/api/v2/history/$mainnetAddress'),
          hasLength(2),
          reason: "the boot's pass and one pass for the three that joined");
    });

    test('4j. a row the indexer lists back in the mempool takes 0 '
        'confirmations; a row it does not list keeps its count', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final other = 'cd' * 32;
      final history = <Map<String, dynamic>>[
        listed,
        {'txid': other, 'height': 760, 'confirmed': true},
      ];
      await bootWith(client(
          mainnetUtxos: [deposit, _remoteUtxo('cd', 0, 3.0)],
          mainnetHistory: history));
      expect(rows().single.confirmations, 777 - 700 + 1);
      WalletTransaction otherRow() => container
          .read(walletProvider)
          .recentTransactions
          .singleWhere((t) => t.txid == other);
      expect(otherRow().confirmations, 777 - 760 + 1);

      history
        ..clear()
        ..add({'txid': txid, 'height': 0, 'confirmed': false});
      await container.read(walletProvider.notifier).refreshBalance();
      await _settle();

      expect(rows().single.confirmations, 0,
          reason: 'the indexer lists it in the mempool again');
      expect(otherRow().confirmations, 777 - 760 + 1,
          reason: 'the indexer no longer lists it; nothing says its count '
              'changed');
    });

    test('4l. a send a sync lists while the builder finishes is listed once',
        () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      // The send's id: the hash of the bytes the gateway is asked to
      // broadcast, which is the id the builder hands back.
      late String sendId;
      final recipient = (kat['vectors'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((v) =>
              v['network'] == 'mainnet' && v['accountIndex'] == 1)['address']
          as String;
      // One coin whose parent the node serves, for the builder's check of
      // the value each input spends.
      final parents = TestParents();
      final coinTxid = parents.pay(5 * 100000000, '5120${'bb' * 32}');
      final utxos = <Map<String, dynamic>>[
        {
          'txid': coinTxid,
          'vout': 0,
          'value_soq': 5.0,
          'value': 5 * 100000000,
          'height': 100,
        }
      ];
      final history = <Map<String, dynamic>>[];
      final decoding = Completer<void>();
      final holdDecode = Completer<void>();
      http.Response result(Object? r) =>
          http.Response(jsonEncode({'result': r, 'error': null}), 200);
      await bootWith(client(
        mainnetUtxos: utxos,
        mainnetHistory: history,
        rpc: (body) async {
          switch (body['method']) {
            case 'estimatesmartfee':
              return result({'feerate': 0.001});
            case 'getrawtransaction':
              return http.Response(
                  jsonEncode(parents.answer(body['params'] as List)), 200);
            case 'sendrawtransaction':
              sendId = TxParser.parse(
                      (body['params'] as List).first as String)
                  .txid;
              return result(sendId);
            case 'decoderawtransaction':
              // After the broadcast: the builder's own bookkeeping.
              if (!decoding.isCompleted) decoding.complete();
              await holdDecode.future;
              return result(null);
            default:
              return result(null);
          }
        },
      ));
      Iterable<WalletTransaction> sendRows() => container
          .read(walletProvider)
          .recentTransactions
          .where((t) => t.txid == sendId);

      final n = container.read(walletProvider.notifier);
      final sending = n.sendTransaction(toAddress: recipient, amountSat: 100000000);
      await decoding.future.timeout(const Duration(seconds: 10));

      // Broadcast, and the builder still awaits. The indexer lists the send
      // and its change; a sync runs.
      utxos.add({..._remoteUtxo('ef', 1, 3.99), 'txid': sendId});
      history.add({'txid': sendId, 'height': 0, 'confirmed': false});
      await n.refreshBalance();
      expect(sendRows(), hasLength(1), reason: 'the sync listed the send');

      holdDecode.complete();
      expect(await sending, sendId);

      expect(sendRows(), hasLength(1));
      expect(sendRows().single.type, TxType.sent);
      expect(sendRows().single.amount, 1.0);
      final prefs = await SharedPreferences.getInstance();
      final saved =
          jsonDecode(prefs.getString('soqshield_tx_history_mainnet')!) as List;
      expect(saved.where((e) => e['txid'] == sendId), hasLength(1));
    });

    test('4d. rows an earlier build saved twice load once', () async {
      storeWallet(SoqNetwork.mainnet, mainnetAddress);
      final row = {
        'txid': txid,
        'type': TxType.received.index,
        'amount': 5.0,
        'timestamp': 1764756000000,
        'confirmations': 3,
      };
      SharedPreferences.setMockInitialValues({
        'soqshield_tx_history_mainnet': jsonEncode([row, row]),
      });
      await bootWith(client(mainnetUtxos: [deposit], mainnetHistory: [listed]));

      expect(rows(), hasLength(1));
    });
  });

  test('3. a wipe deletes the default-instance keys of earlier builds by name',
      () async {
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await _boot(container);
    await container.read(walletProvider.notifier).wipeWallet();
    for (final key in const [
      'soq_social_provider',
      'soq_social_user_id',
      'soq_social_email',
      'soq_social_display_name',
      'soq_pending_swap_v1',
      'soq_session_timeout_v1',
      'soq_lock_on_bg_v1',
      'soq_failed_attempts_v1',
      'soq_locked_until_v1',
    ]) {
      expect(secureStorageCalls, contains('delete $key'),
          reason: 'on iOS the wallet\'s deleteAll does not reach an item '
              'written with the default accessibility; it is deleted by name');
    }
    expect(SecureStorageService.sessionKeys,
        containsAll(SessionNotifier.storedKeys),
        reason: 'every key the session notifier stores goes with the wipe');
  });

  test('4. the UTXO write loop stops at a switch; no old output reaches the '
      'new partition', () async {
    final hold = Completer<void>();
    secureStorageWriteHolds['soq_utxo_set_mainnet'] = hold;
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client(mainnetUtxos: [
      _remoteUtxo('aa', 0, 1.0),
      _remoteUtxo('bb', 1, 2.0),
    ]));
    // The first output's write is in flight when the switch lands.
    await _untilCall('write soq_utxo_set_mainnet');
    await container.read(walletProvider.notifier).setNetwork(SoqNetwork.stagenet);
    await _settle();
    hold.complete();
    await _settle();
    final s = container.read(walletProvider);
    expect(s.network, SoqNetwork.stagenet);
    expect(secureStore['soq_utxo_set_stagenet'], isNull,
        reason: 'the second mainnet output must not be written into the '
            'stagenet partition');
    final mainnetSet = jsonDecode(secureStore['soq_utxo_set_mainnet']!) as List;
    expect(mainnetSet.length, 1, reason: 'the held write lands where it began');
    expect(s.balance, 0);
  });

  test('5. overlapping switch requests resolve to the last selection', () async {
    final requests = <Uri>[];
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client(requests: requests));
    final n = container.read(walletProvider.notifier);
    final toStagenet = n.setNetwork(SoqNetwork.stagenet);
    final backToMainnet = n.setNetwork(SoqNetwork.mainnet);
    await Future.wait([toStagenet, backToMainnet]);
    await _settle();
    final s = container.read(walletProvider);
    expect(s.network, SoqNetwork.mainnet, reason: 'the last selection wins');
    expect(s.address, mainnetAddress);
    expect(secureStore['soq_network_v2'], 'mainnet');
    requests.clear();
    await n.refreshBalance();
    expect(requests, isNotEmpty);
    expect(requests.map((u) => u.host).toSet().difference(_mainnetHosts), isEmpty,
        reason: 'every service follows the selection that won');
  });

  test('6. a history save lands under the partition selected when it was called',
      () async {
    TxHistoryService.setNetwork(SoqNetwork.mainnet);
    final row = WalletTransaction(
      txid: 'cd' * 32,
      type: TxType.received,
      amount: 2.0,
      timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      confirmations: 3,
    );
    final save = TxHistoryService.save([row]);
    // The switch lands while the save awaits its preferences handle.
    TxHistoryService.setNetwork(SoqNetwork.stagenet);
    await save;
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('soqshield_tx_history_mainnet'), isNotNull,
        reason: 'the row belongs to the network it was fetched on');
    expect(prefs.getString('soqshield_tx_history_stagenet'), isNull);
  });

  test('7. a switch that fails leaves nothing half-applied: every service '
      'stays on the state\'s network and a later request recovers', () async {
    final requests = <Uri>[];
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client(requests: requests));
    final n = container.read(walletProvider.notifier);
    // storeWallet's first write, mid-switch, is refused once.
    secureStorageWriteFailures.add('soq_mnemonic_v2');
    await expectLater(
        n.setNetwork(SoqNetwork.stagenet), throwsA(isA<PlatformException>()));
    await _settle();
    var s = container.read(walletProvider);
    expect(s.network, SoqNetwork.mainnet);
    expect(s.address, mainnetAddress);
    requests.clear();
    await n.refreshBalance();
    expect(requests, isNotEmpty);
    expect(requests.map((u) => u.host).toSet().difference(_mainnetHosts), isEmpty,
        reason: 'the services returned to mainnet with the state');
    expect(s.blockHeight == 0 || container.read(walletProvider).blockHeight == 777,
        isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('soqshield_tx_history_stagenet'), isNull,
        reason: 'nothing of mainnet reached the stagenet partition');
    await n.setNetwork(SoqNetwork.stagenet);
    await _settle();
    s = container.read(walletProvider);
    expect(s.network, SoqNetwork.stagenet, reason: 'the next request recovers');
    expect(s.address, stagenetAddress);
  });

  test('8. the node fallback\'s verification in flight writes nothing after a '
      'wipe', () async {
    final hold = Completer<void>();
    final methods = <String>[];
    final c = MockClient((req) async {
      if (req.method == 'GET') return http.Response('down', 503);
      final method = (jsonDecode(req.body) as Map)['method'] as String;
      methods.add(method);
      Object? result;
      switch (method) {
        case 'getblockcount':
          result = 777;
        case 'gettxout':
          // A spent output: the verification's prune is the save that must
          // not land after the wipe (a live answer updates nothing once the
          // wipe has emptied the set, so it would never reach the save).
          await hold.future;
          result = null;
        default:
          return http.Response(
              jsonEncode({'result': null, 'error': {'code': -32601, 'message': 'no'}, 'id': 1}),
              200);
      }
      return http.Response(jsonEncode({'result': result, 'error': null, 'id': 1}), 200);
    });
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    secureStore['soq_utxo_set_mainnet'] =
        jsonEncode([_cachedUtxo(mainnetAddress, value: 5.0)]);
    await bootWith(c);
    for (var i = 0; i < 400 && !methods.contains('gettxout'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(methods, contains('gettxout'), reason: 'the verification is in flight');
    await container.read(walletProvider.notifier).wipeWallet();
    final writes = secureStorageCalls.where((k) => k == 'write soq_utxo_set_mainnet').length;
    hold.complete();
    await _settle();
    expect(secureStorageCalls.where((k) => k == 'write soq_utxo_set_mainnet').length,
        writes,
        reason: 'the verification saves nothing after the wipe');
    expect(secureStore, isEmpty);
  });

  test('9. a disposed wallet stops polling; no tick reads a disposed notifier',
      () async {
    // Unmounting the app's ProviderScope disposes the notifier, as the
    // real-flow drive does before it reopens the wallet. A 30-second tick
    // that outlived it would read `state` on a disposed notifier and throw.
    storeWallet(SoqNetwork.mainnet, mainnetAddress);
    await bootWith(client());
    final notifier = container.read(walletProvider.notifier);
    expect(container.read(walletProvider).hasWallet, isTrue);
    expect(notifier.autoRefreshArmed, isTrue,
        reason: 'an open wallet polls');
    container.dispose();
    expect(notifier.autoRefreshArmed, isFalse,
        reason: 'disposing the notifier cancels its polling');
    // A fresh container, booted, for the tear-down's wipe.
    container = ProviderContainer();
    await _boot(container);
  });
}
