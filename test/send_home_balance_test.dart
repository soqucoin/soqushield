// After a send, the figure Home shows is the holdings less the amount and
// the fee, taken off once.
//
// Home shows WalletState.displayBalance, which is balance + pendingBalance. A
// refresh writes the indexer's pair: the confirmed figure, which still counts
// a coin that a transaction in the mempool spends, and the unconfirmed
// figure, what the mempool moves. With the indexer down it writes the coin
// tracker's balance, which has the spent coins off already. These cases run
// a real provider against a gateway that answers as the indexer and the node
// do, and read the two figures after a send, across the refresh that follows
// it, through the fast refresh, and after the node fallback.
//
// A refresh runs beside a send. The later cases hold the send at the point
// where its transaction is on the network and the builder has not returned,
// and let a refresh read the balance, the coins or the history there. The
// last ones lose the reply to the broadcast, and send the payment again.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:convert/convert.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/tx_parser.dart';

import 'lite_test_support.dart';

const _shorsPerSoq = 100000000;
const _floor = 0.001;

int _sat(double soq) => (soq * _shorsPerSoq).round();

/// The REST bridge and the RPC endpoint in one, for [address], with tip 777
/// and the floor rate for every `estimatesmartfee`.
///
/// The bridge answers as the indexer does. The confirmed figure is the sum of
/// the confirmed coins, one that a transaction in the mempool spends
/// included. The unconfirmed figure is what the mempool moves: the change it
/// pays [address] less the coins it spends. The unspent list drops a coin
/// once a broadcast spends it and lists the change at height 0. The history
/// stays empty unless [historyListsMempool] is set.
///
/// The node answers `gettxout` as a node does: a confirmed coin until the
/// mempool spends it, and the change of a mempool transaction with no
/// confirmation.
class _Gateway {
  _Gateway(this.address, this.recipient, List<int> coins) {
    for (final sat in coins) {
      confirmed[(parents.pay(sat, '5120${'bb' * 32}'), 0)] = sat;
    }
  }

  final String address;
  final String recipient;
  final parents = TestParents();

  /// The confirmed coins [address] holds: (txid, output) to shors.
  final confirmed = <(String, int), int>{};

  /// The transactions broadcast and not confirmed. Each pays [recipient] at
  /// output 0 and its change, when it keeps one, at output 1.
  final mempool = <ParsedTx>[];

  /// While true the bridge answers every request with a 502.
  bool bridgeDown = false;

  /// While true the node answers every request with a 502.
  bool nodeDown = false;

  /// While true the bridge answers the unspent list alone with a 502.
  bool coinListDown = false;

  /// A payment on its way to [address], in shors, that the balance counts
  /// as unconfirmed.
  int incoming = 0;

  /// The requests received, answered or not.
  int requests = 0;

  /// When set, the next `/api/v2/tip` completes [tipAsked] and waits for
  /// [tipHold].
  Completer<void>? tipHold;
  Completer<void>? tipAsked;

  /// When set, the next `decoderawtransaction` completes [decodeAsked] and
  /// waits for [decodeHold]: the broadcast is on the network and the builder
  /// has not returned.
  Completer<void>? decodeHold;
  Completer<void>? decodeAsked;

  /// When set, the next balance is read as the indexer holds it then,
  /// completes [balanceAsked], and is answered once [balanceHold] completes.
  Completer<void>? balanceHold;
  Completer<void>? balanceAsked;

  /// While true the bridge lists the mempool's transactions in the history
  /// and hands back their bytes.
  bool historyListsMempool = false;

  /// The bytes of each broadcast, by txid.
  final _broadcast = <String, String>{};

  /// When set, the next broadcast enters the mempool, completes
  /// [broadcastAsked] and is answered once [broadcastHold] completes.
  Completer<void>? broadcastHold;
  Completer<void>? broadcastAsked;

  /// When true, the next broadcast enters the mempool and its reply never
  /// arrives.
  bool loseBroadcastReply = false;

  /// A block: every transaction in the mempool confirms.
  void mine() {
    for (final tx in mempool) {
      for (final i in tx.inputs) {
        confirmed.remove((i.prevTxid, i.prevVout));
      }
      for (final (n, o) in tx.outputs.indexed.skip(1)) {
        confirmed[(tx.txid, n)] = o.valueSat;
      }
    }
    mempool.clear();
  }

  Set<(String, int)> get _spent => {
        for (final tx in mempool)
          for (final i in tx.inputs) (i.prevTxid, i.prevVout),
      };

  int get _unconfirmed => mempool.fold<int>(
      0,
      (s, tx) =>
          s +
          tx.outputs.skip(1).fold<int>(0, (v, o) => v + o.valueSat) -
          tx.inputs.fold<int>(
              0, (v, i) => v + (confirmed[(i.prevTxid, i.prevVout)] ?? 0)));

  http.Response _ok(Object body) => http.Response(jsonEncode(body), 200);
  http.Response _result(Object? result) =>
      _ok({'result': result, 'error': null});

  http.Client get client => MockClient((req) async {
        requests++;
        if (req.method == 'POST') {
          if (nodeDown) return http.Response('bad gateway', 502);
          return answerRpc(req, (body) async {
            final params = body['params'] as List;
            switch (body['method']) {
              case 'estimatesmartfee':
                return _result({'feerate': _floor});
              case 'getblockcount':
                return _result(777);
              case 'getrawtransaction':
                return _ok(parents.answer(params));
              case 'sendrawtransaction':
                final tx = TxParser.parse(params.first as String);
                // A node takes a transaction once, and answers -27 to bytes
                // it holds already.
                final held = _broadcast.containsKey(tx.txid);
                if (!held) {
                  mempool.add(tx);
                  _broadcast[tx.txid] = params.first as String;
                }
                final broadcastHeld = broadcastHold;
                if (broadcastHeld != null) {
                  broadcastHold = null;
                  broadcastAsked?.complete();
                  await broadcastHeld.future;
                }
                if (loseBroadcastReply) {
                  loseBroadcastReply = false;
                  throw http.ClientException(
                      'Connection closed before full header was received');
                }
                if (held) {
                  return http.Response(
                      jsonEncode({
                        'result': null,
                        'error': {
                          'code': -27,
                          'message': 'transaction already in mempool',
                        },
                      }),
                      500);
                }
                return _result(tx.txid);
              case 'decoderawtransaction':
                final decodeHeld = decodeHold;
                if (decodeHeld != null) {
                  decodeHold = null;
                  decodeAsked?.complete();
                  await decodeHeld.future;
                }
                final tx = TxParser.parse(params.first as String);
                return _result({
                  'txid': tx.txid,
                  'vin': [
                    for (final i in tx.inputs)
                      {'txid': i.prevTxid, 'vout': i.prevVout},
                  ],
                  'vout': [
                    for (final (n, o) in tx.outputs.indexed)
                      {
                        'value': o.valueSat / _shorsPerSoq,
                        'n': n,
                        'scriptPubKey': {
                          'hex': hex.encode(o.scriptPubKey),
                          'addresses': [n == 0 ? recipient : address],
                        },
                      },
                  ],
                });
              case 'gettxout':
                final coin = (params[0] as String, params[1] as int);
                if (confirmed.containsKey(coin) && !_spent.contains(coin)) {
                  return _result({
                    'confirmations': 678,
                    'value': confirmed[coin]! / _shorsPerSoq,
                  });
                }
                for (final tx in mempool) {
                  if (tx.txid == coin.$1 &&
                      coin.$2 > 0 &&
                      coin.$2 < tx.outputs.length) {
                    return _result({
                      'confirmations': 0,
                      'value': tx.outputs[coin.$2].valueSat / _shorsPerSoq,
                    });
                  }
                }
                return _result(null);
              default:
                return _result(null);
            }
          });
        }
        if (bridgeDown) return http.Response('bad gateway', 502);
        final p = req.url.path;
        if (p == '/api/v2/multi-balance/$address') {
          final sat = confirmed.values.fold<int>(0, (s, v) => s + v);
          final answer = _ok({
            'soq': {
              'confirmed': sat,
              'unconfirmed': _unconfirmed + incoming,
              'confirmed_soq': sat / _shorsPerSoq,
              'unconfirmed_soq': (_unconfirmed + incoming) / _shorsPerSoq,
            }
          });
          final balanceHeld = balanceHold;
          if (balanceHeld != null) {
            balanceHold = null;
            balanceAsked?.complete();
            await balanceHeld.future;
          }
          return answer;
        }
        if (p == '/api/v2/tip') {
          final hold = tipHold;
          if (hold != null) {
            tipHold = null;
            tipAsked?.complete();
            await hold.future;
          }
          return _ok({'height': 777});
        }
        if (p == '/api/v2/utxos/$address') {
          if (coinListDown) return http.Response('bad gateway', 502);
          final spent = _spent;
          return _ok({
            'utxos': [
              for (final coin in confirmed.entries)
                if (!spent.contains(coin.key))
                  {
                    'txid': coin.key.$1,
                    'vout': coin.key.$2,
                    'value_soq': coin.value / _shorsPerSoq,
                    'value': coin.value,
                    'height': 100,
                  },
              for (final tx in mempool)
                for (final (n, o) in tx.outputs.indexed.skip(1))
                  {
                    'txid': tx.txid,
                    'vout': n,
                    'value_soq': o.valueSat / _shorsPerSoq,
                    'value': o.valueSat,
                    'height': 0,
                  },
            ]
          });
        }
        if (p == '/api/v2/history/$address' && historyListsMempool) {
          return _ok({
            'transactions': [
              for (final tx in mempool)
                {'txid': tx.txid, 'height': 0, 'confirmed': false},
            ]
          });
        }
        if (p.startsWith('/api/v2/history/')) return _ok({'transactions': []});
        if (historyListsMempool && p.startsWith('/api/v2/tx/')) {
          final raw = _broadcast[p.substring('/api/v2/tx/'.length)];
          if (raw != null) return _ok({'data': raw});
        }
        return http.Response('not found', 404);
      });
}

/// The fast refresh's timer, held: it ticks when the case fires it.
class _HeldTimer implements Timer {
  _HeldTimer(this._onTick);

  final void Function(Timer) _onTick;
  bool _active = true;

  void fire() {
    if (_active) _onTick(this);
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// Refuses every request the app opens outside the mock client.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
      as Map<String, dynamic>;
  final mnemonic = kat['mnemonic'] as String;
  String mainnetAddress(int account) => (kat['vectors'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((v) =>
          v['network'] == 'mainnet' &&
          v['accountIndex'] == account)['address'] as String;
  final address = mainnetAddress(0);
  // Another wallet's address: the amount leaves this one.
  final recipient = mainnetAddress(1);

  late ProviderContainer container;
  late _Gateway gateway;

  WalletState state() => container.read(walletProvider);
  WalletNotifier wallet() => container.read(walletProvider.notifier);

  /// Waits until the gateway has gone a full turn of the event queue with no
  /// new request: every refresh under way has run to its end.
  Future<void> settled() async {
    int seen;
    do {
      seen = gateway.requests;
      await pumpEventQueue();
    } while (gateway.requests != seen);
  }

  /// Opens the wallet on a gateway holding [coins], confirmed, in shors.
  Future<void> open(List<int> coins) async {
    gateway = _Gateway(address, recipient, coins);
    // The services create their HTTP clients when the provider is built.
    container = http.runWithClient(() {
      final c = ProviderContainer();
      c.read(walletProvider);
      return c;
    }, () => gateway.client);
    for (var i = 0; i < 400; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final s = state();
      if (!s.isLoading && s.blockHeight > 0) break;
    }
    await settled();
  }

  /// Sends [amount] SOQ to [recipient] at the quote the screen would draw,
  /// and returns what the send takes: the amount and that fee, in shors.
  Future<int> send(double amount) async {
    await wallet().refreshFeeRate();
    final quote = wallet().quoteFee(amountSat: _sat(amount))!;
    await wallet().sendTransaction(
      toAddress: recipient,
      amountSat: _sat(amount),
      feePerKb: quote.feePerKb,
      maxFeeSat: quote.feeSat,
    );
    return _sat(amount) + quote.feeSat;
  }

  /// Sends as [send] does and holds the fast refresh the send starts: a tick
  /// every 5 s, twelve of them. Returns what the send takes and the timer.
  Future<(int, _HeldTimer)> sendHoldingFastRefresh(double amount) async {
    _HeldTimer? fast;
    final out = await runZoned(
      () => send(amount),
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, onTick) =>
            period == const Duration(seconds: 5)
                ? fast = _HeldTimer(onTick)
                : parent.createPeriodicTimer(zone, period, onTick),
      ),
    );
    return (out, fast!);
  }

  /// Fires the twelve ticks of [fast], lets the refresh each one starts run
  /// to its end, and expects Home to show [sat] shors after every one.
  Future<void> expectThroughFastRefresh(_HeldTimer fast, int sat) async {
    for (var tick = 1; tick <= 12; tick++) {
      fast.fire();
      await settled();
      final s = state();
      expect(_sat(s.displayBalance), sat,
          reason: 'tick $tick: balance ${s.balance}, pending '
              '${s.pendingBalance}: Home shows ${s.displayBalance}');
    }
    expect(fast.isActive, isFalse, reason: 'the fast refresh has ended');
  }

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    secureStore['soq_mnemonic_v2'] = mnemonic;
    secureStore['soq_address_v2'] = address;
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = SoqNetwork.mainnet.name;
    secureStore['soq_mainnet_switch_v1'] = 'kept';
  });

  tearDown(() async {
    await wallet().wipeWallet();
    container.dispose();
    HttpOverrides.global = null;
  });

  test('after a send the home figure is the holdings less the amount and '
      'the fee, once', () async {
    await open([10 * _shorsPerSoq]);
    expect(state().displayBalance, 10.0);

    final out = await send(1.0);

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('the first refresh after a send moves neither figure', () async {
    await open([10 * _shorsPerSoq]);
    final out = await send(1.0);
    final sent = state();

    // The indexer holds the send in its mempool: the coin still counts as
    // confirmed, and the unconfirmed figure is the change less the coin.
    await wallet().refreshBalance();

    final s = state();
    expect(_sat(s.balance), 10 * _shorsPerSoq);
    expect(_sat(s.pendingBalance), -out);
    expect(_sat(sent.balance), _sat(s.balance),
        reason: 'the send screen reads this figure: the refresh must not '
            'move it back');
    expect(_sat(sent.pendingBalance), _sat(s.pendingBalance),
        reason: 'the SETTLING line reads this figure');
  });

  test('a second send before the first confirms takes both off the home '
      'figure', () async {
    await open([10 * _shorsPerSoq, 5 * _shorsPerSoq]);
    final first = await send(1.0);
    await wallet().refreshBalance();

    // The first send's change is unconfirmed, so this one spends the other
    // coin.
    final second = await send(2.0);

    final s = state();
    expect(_sat(s.displayBalance), 15 * _shorsPerSoq - first - second,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('control: a refresh that read the balance before the send and ends '
      'after it leaves the home figure where the send put it', () async {
    await open([10 * _shorsPerSoq]);

    // The refresh has the balance, from before the send, and waits for the
    // tip. It ends after the send's write, and nothing at its end may drop
    // the pending figure, the only place the send is taken off.
    final hold = gateway.tipHold = Completer<void>();
    final asked = gateway.tipAsked = Completer<void>();
    final refresh = wallet().refreshBalance();
    await asked.future;

    final out = await send(1.0);
    hold.complete();
    await refresh;

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('with no backend answering after the send, the home figure stays '
      'where the send put it, through the fast refresh and past its end',
      () async {
    await open([10 * _shorsPerSoq]);
    final (out, fast) = await sendHoldingFastRefresh(1.0);
    gateway.bridgeDown = true;
    gateway.nodeDown = true;

    await expectThroughFastRefresh(fast, 10 * _shorsPerSoq - out);
  });

  test('a send still unconfirmed when the fast refresh ends stays off the '
      'home figure', () async {
    await open([10 * _shorsPerSoq]);
    final (out, fast) = await sendHoldingFastRefresh(1.0);

    // Every tick but the last asks the indexer, which holds the send in its
    // mempool.
    await expectThroughFastRefresh(fast, 10 * _shorsPerSoq - out);
  });

  test('with the balance service down after the send, the node fallback '
      'leaves the home figure where the send put it, before the send '
      'confirms and after', () async {
    await open([10 * _shorsPerSoq]);
    final out = await send(1.0);
    gateway.bridgeDown = true;

    // The node holds the send in its mempool. The tracker has dropped the
    // coin it spent and holds its change, unconfirmed.
    await wallet().refreshBalance();
    var s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');

    gateway.mine();
    await wallet().refreshBalance();
    s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
    expect(_sat(s.pendingBalance), 0, reason: 'nothing is left to settle');
  });

  test('a refresh whose balance answered and whose coin list failed keeps '
      'the balance service\'s figures, a payment on its way in among them',
      () async {
    await open([10 * _shorsPerSoq]);
    // 5 SOQ on its way in. The balance counts it. The tracker learns a coin
    // from the coin list, which fails, so the node fallback runs without it.
    gateway.incoming = 5 * _shorsPerSoq;
    gateway.coinListDown = true;

    await wallet().refreshBalance();
    final s = state();
    expect(_sat(s.displayBalance), 15 * _shorsPerSoq,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
    expect(_sat(s.pendingBalance), 5 * _shorsPerSoq);
  });

  test('the same refresh after a send leaves the home figure where the send '
      'put it', () async {
    await open([10 * _shorsPerSoq]);
    final out = await send(1.0);
    gateway.coinListDown = true;

    await wallet().refreshBalance();
    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  /// Starts a send of [amount] SOQ and returns once its transaction is on
  /// the network and the builder waits for the decoder: the send, to await,
  /// and what releases it.
  Future<(Future<int>, Completer<void>)> sendHeldAfterBroadcast(
      double amount) async {
    final hold = gateway.decodeHold = Completer<void>();
    final asked = gateway.decodeAsked = Completer<void>();
    final sending = send(amount);
    await asked.future;
    expect(gateway.mempool, hasLength(1), reason: 'the broadcast is out');
    return (sending, hold);
  }

  test('a refresh that reads the balance after the broadcast and before the '
      'send returns leaves the send taken off once', () async {
    await open([10 * _shorsPerSoq]);
    final (sending, hold) = await sendHeldAfterBroadcast(1.0);

    // The indexer holds the send in its mempool, and its pair has the send
    // off already. The history does not list it, so the send, when it
    // returns, takes itself off.
    await wallet().refreshBalance();
    hold.complete();
    final out = await sending;

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('with the balance service down, a refresh that falls back to the node '
      'after the broadcast and before the send returns leaves the send '
      'taken off once', () async {
    await open([10 * _shorsPerSoq]);
    final (sending, hold) = await sendHeldAfterBroadcast(1.0);

    // The node holds the send in its mempool: the tracker drops the coin it
    // spent, and the change is not recorded yet.
    gateway.bridgeDown = true;
    await wallet().refreshBalance();
    hold.complete();
    final out = await sending;

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('a refresh that read the balance before the send and lists the send '
      'in the history before the send returns leaves the send taken off '
      'once, in one row', () async {
    await open([10 * _shorsPerSoq]);
    gateway.historyListsMempool = true;

    // The refresh has the balance, from before the send, and waits for the
    // tip.
    final tipHold = gateway.tipHold = Completer<void>();
    final tipAsked = gateway.tipAsked = Completer<void>();
    final refresh = wallet().refreshBalance();
    await tipAsked.future;

    // The send is on the network. The refresh goes on, finds it in the
    // history and lists it, and ends before the send returns.
    final (sending, hold) = await sendHeldAfterBroadcast(1.0);
    final txid = gateway.mempool.single.txid;
    tipHold.complete();
    await refresh;
    expect(state().recentTransactions.map((t) => t.txid), contains(txid),
        reason: 'the history sync listed the send');

    hold.complete();
    final out = await sending;

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
    final rows = s.recentTransactions.where((t) => t.txid == txid).toList();
    expect(rows, hasLength(1));
    expect(rows.single.type, TxType.sent);
    expect(rows.single.amount, 1.0);
  });

  test('a balance asked before the send and answered after it leaves the '
      'home figure where the send put it', () async {
    await open([10 * _shorsPerSoq]);

    // The indexer reads the balance before the send, and its answer is on
    // its way while the send is made.
    final hold = gateway.balanceHold = Completer<void>();
    final asked = gateway.balanceAsked = Completer<void>();
    final refresh = wallet().refreshBalance();
    await asked.future;

    final out = await send(1.0);
    hold.complete();
    await refresh;

    final s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
  });

  test('control: the refresh after such a send writes the indexer\'s pair '
      'again', () async {
    await open([10 * _shorsPerSoq]);
    final (sending, hold) = await sendHeldAfterBroadcast(1.0);
    await wallet().refreshBalance();
    hold.complete();
    final out = await sending;

    // 5 SOQ on its way in, which only the indexer's pair counts.
    gateway.incoming = 5 * _shorsPerSoq;
    await wallet().refreshBalance();

    final s = state();
    expect(_sat(s.balance), 10 * _shorsPerSoq);
    expect(_sat(s.pendingBalance), 5 * _shorsPerSoq - out);
  });

  /// What a send of [amount] SOQ takes, in shors, at the quote the screen
  /// would draw now, and the send itself at that quote, to make and to make
  /// again.
  Future<(int, Future<String> Function())> quoted(double amount) async {
    await wallet().refreshFeeRate();
    final quote = wallet().quoteFee(amountSat: _sat(amount))!;
    return (
      _sat(amount) + quote.feeSat,
      () => wallet().sendTransaction(
            toAddress: recipient,
            amountSat: _sat(amount),
            feePerKb: quote.feePerKb,
            maxFeeSat: quote.feeSat,
          ),
    );
  }

  /// Home shows [sat] shors, and the history holds [txid] once, as a send
  /// of [amount] SOQ.
  void expectOnce(int sat, String txid, double amount) {
    final s = state();
    expect(_sat(s.displayBalance), sat,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
    final rows = s.recentTransactions.where((t) => t.txid == txid).toList();
    expect(rows, hasLength(1));
    expect(rows.single.type, TxType.sent);
    expect(rows.single.amount, amount);
  }

  test('a broadcast whose reply is lost, read and listed by a refresh while '
      'its send was under way, is off the home figure once: after the send '
      'that failed, and after the payment is sent again', () async {
    await open([10 * _shorsPerSoq]);
    gateway.historyListsMempool = true;
    final (out, sendOnce) = await quoted(1.0);

    // The transaction is on the network and the node has not answered. A
    // refresh reads the balance, which counts it, and lists it.
    gateway.loseBroadcastReply = true;
    final hold = gateway.broadcastHold = Completer<void>();
    final asked = gateway.broadcastAsked = Completer<void>();
    final failed = expectLater(
        sendOnce(), throwsA(isA<BroadcastReplyLostException>()));
    await asked.future;
    final txid = gateway.mempool.single.txid;
    await wallet().refreshBalance();
    expect(state().recentTransactions.map((t) => t.txid), contains(txid),
        reason: 'the history sync listed the send');

    // The reply is lost: the send fails and takes nothing off itself.
    hold.complete();
    await failed;
    await settled();
    expectOnce(10 * _shorsPerSoq - out, txid, 1.0);

    // The same payment again: the builder hands back the broadcast on
    // record, and nothing is sent or taken off a second time.
    expect(await sendOnce(), txid);
    await settled();
    expect(gateway.mempool, hasLength(1));
    expectOnce(10 * _shorsPerSoq - out, txid, 1.0);
  });

  test('a broadcast whose reply is lost, counted by a refresh before the '
      'payment is sent again and listed while that send is under way, is '
      'off the home figure once', () async {
    await open([10 * _shorsPerSoq]);
    final (out, sendOnce) = await quoted(1.0);

    gateway.loseBroadcastReply = true;
    await expectLater(
        sendOnce(), throwsA(isA<BroadcastReplyLostException>()));
    final txid = gateway.mempool.single.txid;

    // A refresh reads the balance, which counts the transaction. The
    // history does not list it yet.
    await wallet().refreshBalance();
    var s = state();
    expect(_sat(s.displayBalance), 10 * _shorsPerSoq - out,
        reason: 'balance ${s.balance}, pending ${s.pendingBalance}: Home '
            'shows ${s.displayBalance}');
    expect(s.recentTransactions.map((t) => t.txid), isNot(contains(txid)));

    // The same payment again, held where the builder sends the bytes on
    // record a second time. A refresh lists the transaction now.
    gateway.historyListsMempool = true;
    final hold = gateway.broadcastHold = Completer<void>();
    final asked = gateway.broadcastAsked = Completer<void>();
    final again = sendOnce();
    await asked.future;
    await wallet().refreshBalance();
    s = state();
    expect(s.recentTransactions.map((t) => t.txid), contains(txid),
        reason: 'the history sync listed the send');

    hold.complete();
    expect(await again, txid);
    await settled();
    expect(gateway.mempool, hasLength(1));
    expectOnce(10 * _shorsPerSoq - out, txid, 1.0);
  });

  test('control: a broadcast whose reply is lost, sent again before any '
      'refresh, is off the home figure once', () async {
    await open([10 * _shorsPerSoq]);
    final (out, sendOnce) = await quoted(1.0);

    gateway.loseBroadcastReply = true;
    await expectLater(
        sendOnce(), throwsA(isA<BroadcastReplyLostException>()));
    final txid = gateway.mempool.single.txid;
    expect(state().displayBalance, 10.0,
        reason: 'a send whose reply is lost takes nothing off itself');

    expect(await sendOnce(), txid);
    expect(gateway.mempool, hasLength(1));
    expectOnce(10 * _shorsPerSoq - out, txid, 1.0);
  });
}
