// The hold: a launch that cannot open the wallet on a device that may hold
// one shows no onboarding, and nothing is written in its place.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/services/wallet_presence.dart';

import 'lite_test_support.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

Future<ProviderContainer> _launch() async {
  final c = ProviderContainer();
  c.read(walletProvider);
  for (var i = 0; i < 400; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!c.read(walletProvider).isLoading) break;
  }
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test('a launch whose store read fails holds, and an error set later does '
      'not end the hold', () async {
    SharedPreferences.setMockInitialValues({WalletPresence.key: true});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'read' || call.method == 'readAll') {
        throw PlatformException(code: 'test', message: 'store did not open');
      }
      return null;
    });

    final c = await _launch();
    addTearDown(c.dispose);
    expect(c.read(walletProvider).storeHeld, isTrue,
        reason: 'a failed load sent the wallet-holder to onboarding');

    await c
        .read(walletProvider.notifier)
        .importAdditionalWallet(name: 'x', mnemonic: 'not a phrase');
    expect(c.read(walletProvider).storeHeld, isTrue);
  });

  test('a launch whose store shows a wallet and then reads no phrase holds',
      () async {
    final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
        as Map<String, dynamic>;
    // The launch's auth check, the wallet's adoption and the load's presence
    // check read the phrase; the load's own read of it then answers nothing.
    var phraseReads = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      final key = (call.arguments as Map?)?['key'];
      if (call.method == 'read' && key == 'soq_mnemonic_v2') {
        return ++phraseReads <= 3 ? kat['mnemonic'] : null;
      }
      return null;
    });

    final c = await _launch();
    addTearDown(c.dispose);
    expect(phraseReads, 4);
    expect(c.read(walletProvider).storeHeld, isTrue,
        reason: 'the launch sent a wallet-holder to onboarding');
  });

  group('from the hold (mark set, store reads no wallet)', () {
    late ProviderContainer held;

    setUp(() async {
      SharedPreferences.setMockInitialValues({WalletPresence.key: true});
      held = await _launch();
      expect(held.read(walletProvider).storeHeld, isTrue);
      secureStorageCalls.clear();
    });
    tearDown(() => held.dispose());

    List<String> writes() => secureStorageCalls
        .where((c) => !c.startsWith('read') && !c.startsWith('containsKey'))
        .toList();

    test('Restore writes nothing and the hold stays', () async {
      final kat = jsonDecode(File('test/derivation.kat.json').readAsStringSync())
          as Map<String, dynamic>;
      await held
          .read(walletProvider.notifier)
          .restoreFromMnemonic(kat['mnemonic'] as String);
      expect(writes(), isEmpty, reason: 'a restore from the hold wrote');
      expect(secureStore, isEmpty);
      expect(held.read(walletProvider).storeHeld, isTrue);
      expect(held.read(walletProvider).error, kWalletStoreUnreadable);
    });

    test('Add a wallet writes nothing', () async {
      final added = await held
          .read(walletProvider.notifier)
          .createAdditionalWallet(name: 'Second');
      expect(added, isNull);
      expect(writes(), isEmpty, reason: 'an add from the hold wrote');
      expect(held.read(walletProvider).storeHeld, isTrue);
    });
  });
}
