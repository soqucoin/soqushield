// What the send screen says about a send whose broadcast got no reply.
//
// A reply that never came does not mean nothing was sent: the screen says
// the send may have gone through, that the wallet checks it before any other
// send, and that a retry sends the same transaction. A network error before
// anything was broadcast keeps its own message. A record the wallet cannot
// settle yet, or cannot read, says what the wallet is doing about it.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:soqushield/models/pending_broadcast.dart';
import 'package:soqushield/models/utxo.dart';
import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/send/send_pilot_screen.dart';
import 'package:soqushield/services/rpc_service.dart';
import 'package:soqushield/services/tx_builder.dart';
import 'package:soqushield/services/utxo_service.dart';
import 'package:soqushield/theme/instrument.dart';

import 'lite_test_support.dart';

const _address =
    'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn';
const _shorsPerSoq = 100000000;

const _lostReply = 'The send may have gone through. The wallet checks it '
    'before any other send, and a retry sends the same transaction.';
const _networkError = 'Network error — check your connection and try again';

/// Where the connection drops, or what the broadcast is answered.
enum _Drop { beforeBroadcast, afterBroadcast, broadcastRateLimited }

Future<void> _tapSend(WidgetTester tester, MockWalletNotifier wallet) async {
  SharedPreferences.setMockInitialValues({});
  await tester.pumpWidget(ProviderScope(
    overrides: [
      authProvider
          .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
      authServiceProvider.overrideWithValue(FakeAuthService()),
      sessionProvider.overrideWith(MockSessionNotifier.new),
      quietDisplayPrefs,
      quietPrice,
      walletProvider.overrideWith(() => wallet),
    ],
    child: const MaterialApp(home: SendPilotScreen()),
  ));
  await tester.pump();
  await tester.enterText(find.byType(TextField).at(1), _address);
  await tester.enterText(find.byType(TextField).at(0), '1');
  await tester.pump();

  final send = find.widgetWithText(InstrumentButton, 'SEND SOQ');
  await tester.ensureVisible(send);
  await tester.pump();
  await tester.tap(send);
  await tester.runAsync(() => Future<void>.delayed(
      const Duration(milliseconds: 300)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _leave(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
  await tester.pump(const Duration(minutes: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSecureStorageMock);

  testWidgets('a broadcast whose reply is lost says the send may have gone '
      'through', (tester) async {
    await _tapSend(tester, _BuilderWallet(_Drop.afterBroadcast));

    expect(find.text('TRANSACTION FAILED'), findsOneWidget);
    expect(find.text(_lostReply), findsOneWidget);
    await _leave(tester);
  });

  testWidgets('a broadcast refused past the rate limit, whose record stays, '
      'says the send may have gone through', (tester) async {
    await _tapSend(tester, _BuilderWallet(_Drop.broadcastRateLimited));

    expect(find.text('TRANSACTION FAILED'), findsOneWidget);
    expect(find.text(_lostReply), findsOneWidget);
    await _leave(tester);
  });

  testWidgets('a network error before the broadcast keeps its own message',
      (tester) async {
    await _tapSend(tester, _BuilderWallet(_Drop.beforeBroadcast));

    expect(find.text('TRANSACTION FAILED'), findsOneWidget);
    expect(find.text(_networkError), findsOneWidget);
    await _leave(tester);
  });

  testWidgets('an earlier send not yet settled says when it is ruled out, '
      'and what clears it when its coins stay unspent', (tester) async {
    await _tapSend(
        tester,
        _ThrowingWallet(BroadcastUnsettledException(
            PendingBroadcast(
              hex: 'aa',
              txid: 'b' * 64,
              toAddress: _address,
              amountSat: _shorsPerSoq,
              createdAt: DateTime(2026, 12, 3),
            ),
            'Missing inputs')));

    expect(
        find.text('The send you tried before is neither confirmed nor ruled '
            'out yet, and no new send goes out until it is. Check Activity. '
            'If another transaction spends its coins, the earlier send is '
            'ruled out once that one is 288 blocks deep, about five hours. '
            'If the network refused the send and its coins stay unspent, the '
            'wallet cannot rule it out. Wiping the wallet in Settings and '
            'restoring it from its recovery phrase clears it.'),
        findsOneWidget);
    await _leave(tester);
  });

  testWidgets('a record of the last send that cannot be decoded says what '
      'stops the send', (tester) async {
    await _tapSend(
        tester,
        _ThrowingWallet(const SendJournalException(
            'the record of the last send could not be decoded: '
            'FormatException')));

    expect(
        find.text('The record of your last send could not be read, so the '
            'wallet cannot tell whether it went through, and no send goes '
            'out. Check Activity. Restoring the wallet from its recovery '
            'phrase clears the record.'),
        findsOneWidget);
    await _leave(tester);
  });
}

WalletState _state() => WalletState(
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
    );

/// A wallet whose sends throw [error].
class _ThrowingWallet extends MockWalletNotifier {
  _ThrowingWallet(this.error) : super(_state());

  final Object error;

  @override
  Future<double> refreshFeeRate() async => 0.002;

  @override
  FeeQuote? quoteFee({required int amountSat}) => FeeQuote(
        amountSat: amountSat,
        feePerKb: 0.002,
        inputCount: 1,
        feeSat: 1234567,
      );

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) async =>
      throw error;
}

/// A wallet whose sends go through the transaction builder to a gateway
/// whose connection drops at [drop].
class _BuilderWallet extends _ThrowingWallet {
  _BuilderWallet(this.drop) : super(StateError('unused'));

  final _Drop drop;

  @override
  Future<String> sendTransaction({
    required String toAddress,
    required int amountSat,
    double? feePerKb,
    int? maxFeeSat,
  }) async {
    final parents = TestParents();
    final coin = parents.pay(100 * _shorsPerSoq, '5120${'bb' * 32}');
    final client = MockClient((req) => answerRpc(req, (body) async {
          switch (body['method']) {
            case 'getrawtransaction':
              if (drop == _Drop.beforeBroadcast) {
                throw http.ClientException('Connection closed');
              }
              return http.Response(
                  json.encode(parents.answer(body['params'] as List)), 200);
            case 'sendrawtransaction':
              if (drop == _Drop.broadcastRateLimited) {
                return http.Response('Too Many Requests', 429);
              }
              throw http.ClientException('Connection closed');
            default:
              return http.Response(
                  json.encode({'result': null, 'error': null}), 200);
          }
        }));
    final rpc = RpcService(client: client, network: SoqNetwork.mainnet);
    final utxos = UtxoService(rpc, network: SoqNetwork.mainnet);
    await utxos.addUtxo(Utxo(
      txid: coin,
      vout: 0,
      value: 100.0,
      valueSat: 100 * _shorsPerSoq,
      scriptPubKey: '5120${'bb' * 32}',
      address: _address,
      confirmations: 6,
    ));
    return TxBuilder(rpc, utxos).sendTransaction(
      toAddress: toAddress,
      amountSat: amountSat,
      secretKey: Uint8List(WalletKeys.secKeySize),
      publicKey: Uint8List(WalletKeys.pubKeySize),
      myAddress: _address,
      feePerKb: feePerKb,
      maxFeeSat: maxFeeSat,
      confidential: false,
    );
  }
}
