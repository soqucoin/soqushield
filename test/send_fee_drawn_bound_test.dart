// The fee a send is held to is the fee the send screen drew last for the
// amount on it.
//
// Each Send screen asks the wallet for a fee rate when it opens, and a rate
// request may take up to 30 s (lib/services/rpc_service.dart). A screen the
// person has left can still have a request in flight when the next one
// opens.
//
// Case 1 runs the real screen over a wallet double that keeps one rate,
// written by whichever request answers last. A rate landing after the fee
// was drawn changes the figure on screen and refuses that tap; the next tap
// approves the figure then shown. Case 2 runs the real wallet over a gateway
// that answers two rate requests in the other order: the answer to the
// earlier request does not replace the answer to the later one.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

/// A wallet that keeps one rate, written by each rate request when it
/// answers, and prices every quote at it. A one-input send is 3.8 kB here.
class _OneRateWallet extends MockWalletNotifier {
  _OneRateWallet()
    : super(
        WalletState(
          balance: 100000,
          blockHeight: 100,
          keys: WalletKeys(
            publicKey: Uint8List(WalletKeys.pubKeySize),
            address: _address,
            derivationPath: "m/44'/21329'/0'/0/0",
            accountIndex: 0,
            createdAt: DateTime(2026, 1, 1),
          ),
          network: SoqNetwork.mainnet,
          backupConfirmed: true,
          isInitialized: true,
        ),
      );

  double? _feePerKb;
  final requests = <Completer<double>>[];
  final approvals = <(double, int)>[];

  @override
  Future<double> refreshFeeRate() async {
    final c = Completer<double>();
    requests.add(c);
    return _feePerKb = await c.future;
  }

  @override
  FeeQuote? quoteFee({required int amountSat}) {
    final rate = _feePerKb;
    if (rate == null) return null;
    return FeeQuote(
      amountSat: amountSat,
      feePerKb: rate,
      inputCount: 1,
      feeSat: (rate * 3.8 * _shorsPerSoq).round(),
    );
  }

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    approvals.add((feePerKb!, maxFeeSat!));
    return 'ab' * 32;
  }
}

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a rate that lands after the fee was drawn changes the figure '
      'and refuses that tap; the next tap approves the figure shown', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final wallet = _OneRateWallet();
    final screen = ValueNotifier<int>(1);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(
            () => MockAuthNotifier(AuthStatus.authenticated),
          ),
          authServiceProvider.overrideWithValue(FakeAuthService()),
          sessionProvider.overrideWith(MockSessionNotifier.new),
          quietDisplayPrefs,
          quietPrice,
          walletProvider.overrideWith(() => wallet),
        ],
        child: MaterialApp(
          home: ValueListenableBuilder<int>(
            valueListenable: screen,
            builder: (_, n, _) => n == 0
                ? const SizedBox.shrink()
                : SendPilotScreen(key: ValueKey(n)),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      wallet.requests,
      hasLength(1),
      reason: 'the first Send screen asked for a rate',
    );

    // The person leaves Send before that request answers, and comes back.
    screen.value = 0;
    await tester.pump();
    screen.value = 2;
    await tester.pump();
    await tester.pump();
    expect(
      wallet.requests,
      hasLength(2),
      reason: 'the second Send screen asked for a rate of its own',
    );

    // The second screen's own request answers: the relay floor.
    wallet.requests[1].complete(0.001);
    await tester.pump();
    await tester.pump();

    await tester.enterText(find.byType(TextField).at(1), _address);
    await tester.enterText(find.byType(TextField).at(0), '1');
    await tester.pump();
    expect(
      find.textContaining('FEE ~0.003800 SOQ'),
      findsOneWidget,
      reason: 'the fee on the screen: 3.8 kB at the floor',
    );

    // The first screen's request answers now, a thousand times the floor.
    // Nothing rebuilds the screen that is up.
    wallet.requests[0].complete(1.0);
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      find.textContaining('FEE ~0.003800 SOQ'),
      findsOneWidget,
      reason: 'the screen still shows the fee it showed',
    );

    final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
    await tester.ensureVisible(send);
    await tester.pump();
    expect(
      find.textContaining('FEE ~0.003800 SOQ'),
      findsOneWidget,
      reason: 'and shows it at the tap',
    );
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(
      wallet.approvals,
      isEmpty,
      reason:
          'the screen showed 0.0038 SOQ at the tap and the send was bound to '
          '${wallet.approvals.isEmpty ? 'nothing' : wallet.approvals.single.$2 / _shorsPerSoq} SOQ',
    );
    expect(
      find.textContaining('network fee changed'),
      findsOneWidget,
      reason: 'the tap is refused with a line saying why',
    );
    expect(
      find.textContaining('FEE ~3.80 SOQ'),
      findsOneWidget,
      reason: 'the screen draws the fee the wallet now quotes',
    );

    // The next tap approves the figure now on screen.
    await tester.pump(const Duration(seconds: 5));
    await tester.ensureVisible(send);
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(wallet.approvals, [(1.0, 380000000)]);

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(minutes: 1));
  });

  test('the wallet: the answer to an earlier rate request does not replace '
      'the answer to a later one', () async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    HttpOverrides.global = _RefusingOverrides();
    addTearDown(() => HttpOverrides.global = null);

    final kat =
        jsonDecode(File('test/derivation.kat.json').readAsStringSync())
            as Map<String, dynamic>;
    final address =
        (kat['vectors'] as List).cast<Map<String, dynamic>>().firstWhere(
              (v) => v['network'] == 'mainnet' && v['accountIndex'] == 0,
            )['address']
            as String;
    secureStore['soq_mnemonic_v2'] = kat['mnemonic'] as String;
    secureStore['soq_address_v2'] = address;
    secureStore['soq_deriv_path_v2'] = "m/44'/21329'/0'/0/0";
    secureStore['soq_account_index_v2'] = '0';
    secureStore['soq_backup_confirmed_v2'] = 'true';
    secureStore['soq_network_v2'] = SoqNetwork.mainnet.name;
    secureStore['soq_mainnet_switch_v1'] = 'kept';

    final parents = TestParents();
    final coin = parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}');
    final rateReplies = <Completer<double>>[];
    http.Response ok(Object m) => http.Response(jsonEncode(m), 200);
    final client = MockClient((req) async {
      final p = req.url.path;
      if (req.method == 'GET') {
        if (p.startsWith('/api/v2/multi-balance/')) {
          return ok({
            'soq': {
              'confirmed': 100 * _shorsPerSoq,
              'unconfirmed': 0,
              'confirmed_soq': 100.0,
              'unconfirmed_soq': 0.0,
            },
          });
        }
        if (p == '/api/v2/tip') return ok({'height': 777});
        if (p == '/api/v2/utxos/$address') {
          return ok({
            'utxos': [
              {
                'txid': coin,
                'vout': 0,
                'value': 100 * _shorsPerSoq,
                'value_soq': 100.0,
                'height': 100,
              },
            ],
          });
        }
        if (p.startsWith('/api/v2/utxos/')) return ok({'utxos': []});
        if (p.startsWith('/api/v2/history/')) return ok({'transactions': []});
        return http.Response('not found', 404);
      }
      return answerRpc(req, (body) async {
        if (body['method'] == 'estimatesmartfee') {
          final c = Completer<double>();
          rateReplies.add(c);
          return ok({
            'result': {'feerate': await c.future},
            'error': null,
          });
        }
        if (body['method'] == 'getrawtransaction') {
          final answer = parents.answer(body['params'] as List);
          return http.Response(
            jsonEncode(answer),
            answer['error'] == null ? 200 : 500,
          );
        }
        return ok({'result': null, 'error': null});
      });
    });

    final container = await http.runWithClient(() async {
      final pc = ProviderContainer();
      pc.read(walletProvider);
      return pc;
    }, () => client);
    addTearDown(container.dispose);
    for (var i = 0; i < 400; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (!container.read(walletProvider).isLoading) break;
    }
    await _settle();
    final notifier = container.read(walletProvider.notifier);

    // The Send screen that was left asks first; the one that is up asks
    // second and is answered first.
    final left = notifier.refreshFeeRate();
    await _settle(2);
    final up = notifier.refreshFeeRate();
    await _settle(2);
    expect(rateReplies, hasLength(2));
    rateReplies[1].complete(0.02);
    expect(await up, 0.02);
    final shown = notifier.quoteFee(amountSat: 50 * _shorsPerSoq)!;

    rateReplies[0].complete(1.0);
    final leftRate = await left;
    final atTap = notifier.quoteFee(amountSat: 50 * _shorsPerSoq)!;

    expect(
      atTap.feeSat,
      shown.feeSat,
      reason:
          'the quote drawn was ${shown.feeSat / _shorsPerSoq} SOQ; the quote '
          'the tap takes is ${atTap.feeSat / _shorsPerSoq} SOQ',
    );
    expect(
      leftRate,
      0.02,
      reason: 'the earlier request returns the rate kept',
    );
  });
}
