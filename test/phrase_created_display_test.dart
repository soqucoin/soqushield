// The recovery phrase screen shows a newly created wallet's words without the
// device credential once: on the display that follows its creation. Leaving
// that display, or a lock while it is open, ends it; the next reveal asks.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/auth/seed_backup_screen.dart';

import 'lite_test_support.dart';

const _panel = 'Tap to reveal recovery phrase';

Future<void> _settle(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tapReveal(WidgetTester t) async {
  expect(find.text(_panel), findsOneWidget);
  await t.tap(find.text(_panel));
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(ProviderContainer, FakeAuthService, String)> created(
      WidgetTester t) async {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    final credential = FakeAuthService();
    final c = ProviderContainer(overrides: [
      authProvider
          .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
      authServiceProvider.overrideWithValue(credential),
    ]);
    await t.runAsync(() async {
      c.read(walletProvider);
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (!c.read(walletProvider).isLoading) break;
      }
      await c.read(authProvider.future);
      await c.read(walletProvider.notifier).createWallet('Test');
    });
    return (c, credential, c.read(walletProvider).seedPhrase!.words.first);
  }

  Future<void> open(WidgetTester t, ProviderContainer c) async {
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SeedBackupScreen()),
    ));
    await _settle(t);
  }

  Future<void> close(WidgetTester t, ProviderContainer c) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => c.read(walletProvider.notifier).wipeWallet());
    c.dispose();
  }

  testWidgets('the display that follows creation shows the words with no '
      'credential', (t) async {
    final (c, credential, first) = await created(t);
    await open(t, c);
    await _tapReveal(t);
    final shown = find.text(first).evaluate().isNotEmpty;
    await close(t, c);
    expect(shown, isTrue);
    expect(credential.prompts, 0);
  });

  testWidgets('that display left without confirming, the screen opened again: '
      'the reveal asks for the credential', (t) async {
    final (c, credential, first) = await created(t);
    await open(t, c);
    await t.pumpWidget(const SizedBox.shrink()); // the owner leaves
    await open(t, c);
    await _tapReveal(t);
    final shown = find.text(first).evaluate().isNotEmpty;
    final prompts = credential.prompts;
    await close(t, c);
    expect(prompts, 1,
        reason: 'the second display of the stored phrase asked $prompts times');
    expect(shown, isTrue);
  });

  testWidgets('a lock while that display is open hides the words, and the '
      'reveal after the unlock asks for the credential', (t) async {
    final (c, credential, first) = await created(t);
    await open(t, c);
    await _tapReveal(t);
    expect(find.text(first), findsWidgets);

    await t.runAsync(() => c.read(authProvider.notifier).lock());
    await t.pump();
    final shownWhileLocked = find.text(first).evaluate().isNotEmpty;
    c.read(authProvider.notifier).unlock();
    await t.pump();
    final shownAfterUnlock = find.text(first).evaluate().isNotEmpty;

    await _tapReveal(t);
    final shownAfterReveal = find.text(first).evaluate().isNotEmpty;
    final prompts = credential.prompts;
    await close(t, c);
    expect(shownWhileLocked, isFalse, reason: 'the words stayed on screen');
    expect(shownAfterUnlock, isFalse,
        reason: 'the words were on screen after the unlock');
    expect(prompts, 1);
    expect(shownAfterReveal, isTrue);
  });
}
