// A wipe leaves the wallet notifier on the primary wallet's slot, whichever
// wallet was open.
//
// The Settings wipe goes on to the welcome screen with the same notifier,
// and the create or restore that follows stores its phrase through it. A
// device with no wallet list opens the primary slot at launch, so that is
// where the phrase has to be:
//
//   1. a wipe with an added wallet open, then a restore or a create, on
//      Android and on iOS (only Android keeps the presence mark);
//   2. a wipe that fails after the secrets are deleted, the wipe that
//      completes, then a restore;
//   3. a launch that holds with an added wallet open, then the wipe and the
//      restore the hold's text asks for;
//   4. control: a wipe with the primary wallet open, then a restore;
//   5. control: an added wallet that is open and not wiped refuses a create
//      and a restore, and no stored key changes.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_record.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/tx_history_service.dart';

import 'lite_test_support.dart';

final _a = '${List.filled(23, 'abandon').join(' ')} art';
final _b = '${List.filled(23, 'zoo').join(' ')} vote';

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

/// Lets a balance refresh that was started and not awaited meet its refused
/// request, so none is in flight at the next step. No assertion waits on it.
Future<void> _settle() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

/// A launch: a new container, so a new notifier and new services, loaded.
Future<ProviderContainer> _launch() async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  await _settle();
  return c;
}

/// A device with wallet A at the primary keys and a second wallet added,
/// launched with the added wallet open when [addedOpen], the primary wallet
/// otherwise. Returns that launch and the added wallet's id.
Future<(ProviderContainer, String)> _twoWallets(
    {required bool addedOpen}) async {
  final first = await _launch();
  final n = first.read(walletProvider.notifier);
  await n.restoreFromMnemonic(_a);
  final added = (await n.createAdditionalWallet(name: 'Second'))!;
  if (addedOpen) await SecureStorageService().setActiveWallet(added.id);
  await _settle();
  first.dispose();

  final c = await _launch();
  expect(c.read(walletProvider).hasWallet, isTrue);
  expect(c.read(walletProvider.notifier).openWalletId,
      addedOpen ? added.id : WalletRecord.primaryId);
  return (c, added.id);
}

String _primaryPhraseKey() =>
    SecureStorageService().mnemonicKeyFor(WalletRecord.primaryId);

/// What a wipe followed by [onboard] has to leave: the phrase [onboard]
/// returns at the primary keys, readable in the same run, and the wallet
/// open at the next launch. [c] is disposed.
Future<void> _expectOnboardsAtPrimary(
  ProviderContainer c,
  Future<String> Function(WalletNotifier n) onboard,
) async {
  final n = c.read(walletProvider.notifier);
  final slotAfterWipe = n.openWalletId;
  final historyAfterWipe = TxHistoryService.walletId;
  secureStorageCalls.clear();

  final phrase = await onboard(n);
  await _settle();
  final shown = c.read(walletProvider);
  final readInTheSameRun = await n.openWalletStorage().readMnemonic();
  final primaryPhrase = secureStore[_primaryPhraseKey()];
  final underAnAddedId =
      secureStorageCalls.where((call) => call.contains('soq_w_')).toList();
  c.dispose();

  final next = await _launch();
  addTearDown(next.dispose);
  final reopened = next.read(walletProvider);

  expect(shown.error, isNull);
  expect(shown.hasWallet, isTrue);
  expect(primaryPhrase, phrase,
      reason: 'the next launch reads the phrase at the primary keys');
  expect(underAnAddedId, isEmpty,
      reason: 'no secret and no coin set is read, written or deleted under '
          'the id of a wallet the wipe removed');
  expect(readInTheSameRun, phrase,
      reason: 'the recovery phrase screen and a send read the open slot');
  expect(reopened.storeHeld, isFalse);
  expect(reopened.address, shown.address,
      reason: 'the next launch opens the wallet this run showed');
  expect(slotAfterWipe, WalletRecord.primaryId,
      reason: 'the wipe itself leaves the secrets on the primary slot');
  expect(historyAfterWipe, WalletRecord.primaryId,
      reason: 'and the history with them');
}

Future<String> _restoreB(WalletNotifier n) async {
  await n.restoreFromMnemonic(_b);
  return _b;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HttpOverrides? previous;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    TxHistoryService.setWallet(WalletRecord.primaryId);
    previous = HttpOverrides.current;
    HttpOverrides.global = _RefusingOverrides();
  });

  tearDown(() {
    HttpOverrides.global = previous;
    debugDefaultTargetPlatformOverride = null;
    TxHistoryService.setWallet(WalletRecord.primaryId);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('${platform.name}: after a wipe with an added wallet open, a restore '
        'stores its phrase at the primary keys', () async {
      debugDefaultTargetPlatformOverride = platform;
      final (c, _) = await _twoWallets(addedOpen: true);
      await c.read(walletProvider.notifier).wipeWallet();

      await _expectOnboardsAtPrimary(c, _restoreB);
    });

    test('${platform.name}: after a wipe with an added wallet open, a create '
        'stores its phrase at the primary keys', () async {
      debugDefaultTargetPlatformOverride = platform;
      final (c, _) = await _twoWallets(addedOpen: true);
      await c.read(walletProvider.notifier).wipeWallet();

      await _expectOnboardsAtPrimary(c, (n) async {
        await n.createWallet('New');
        return c.read(walletProvider).seedPhrase!.mnemonic;
      });
    });
  }

  test('a wipe that fails after the secrets are deleted stores nothing, and '
      'the wipe that completes leaves the primary slot', () async {
    final (c, _) = await _twoWallets(addedOpen: true);
    final n = c.read(walletProvider.notifier);
    // The first delete after the store is emptied.
    secureStorageDeleteFailures
        .add(SecureStorageService.legacyDefaultKeys.first);
    await expectLater(n.wipeWallet(), throwsA(isA<PlatformException>()));
    expect(secureStore, isEmpty);
    expect(c.read(walletProvider).hasWallet, isTrue);

    await n.restoreFromMnemonic(_b);
    await n.createWallet('New');
    expect(secureStore, isEmpty,
        reason: 'a create and a restore are refused until a wipe completes');

    await n.wipeWallet();
    await _expectOnboardsAtPrimary(c, _restoreB);
  });

  test('a launch that holds with an added wallet open, then the wipe and the '
      'restore its text asks for, stores the phrase at the primary keys',
      () async {
    final (opened, addedId) = await _twoWallets(addedOpen: true);
    opened.dispose();
    // A load that throws after the pointer named the added wallet.
    secureStorageReadFailures
        .add(WalletRecord.scopeKey(addedId, 'soq_network_v2'));
    final held = await _launch();
    expect(held.read(walletProvider).storeHeld, isTrue);
    expect(held.read(walletProvider.notifier).openWalletId, addedId);
    await held.read(walletProvider.notifier).wipeWallet();

    await _expectOnboardsAtPrimary(held, _restoreB);
  });

  test('control: after a wipe with the primary wallet open, a restore stores '
      'its phrase at the primary keys', () async {
    final (c, _) = await _twoWallets(addedOpen: false);
    await c.read(walletProvider.notifier).wipeWallet();

    await _expectOnboardsAtPrimary(c, _restoreB);
  });

  test('control: an added wallet that is open and not wiped refuses a create '
      'and a restore, and no stored key changes', () async {
    final (c, addedId) = await _twoWallets(addedOpen: true);
    addTearDown(c.dispose);
    final n = c.read(walletProvider.notifier);
    final before = Map.of(secureStore);

    await n.createWallet('New');
    expect(c.read(walletProvider).error, kWalletAlreadyOnDevice);
    await n.restoreFromMnemonic(_b);
    expect(c.read(walletProvider).error, kWalletAlreadyOnDevice);

    expect(secureStore, before);
    expect(n.openWalletId, addedId);
  });
}
