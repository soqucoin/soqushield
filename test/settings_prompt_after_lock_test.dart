// The settings screen's prompts answered after the wallet locked change
// nothing and export nothing.
//
// A return past the grace locks the wallet with a prompt of the settings
// screen still pending (the credential for the biometric toggle or for the
// backup export, or the export's share sheet), and the lock routes to the
// lock screen, which disposes the settings screen. The platform keeps the
// prompt, so it can still answer after the lock. That answer neither sets
// the toggle nor exports, and it touches no disposed screen. A prompt that
// never answers leaves no guard up once the screen is gone.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/settings/settings_pilot_screen.dart';
import 'package:soqushield/services/auth_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';

import 'lite_test_support.dart';

const _mnemonicKey = 'soq_mnemonic_v2';
const _password = 'correct horse 42';

/// A device credential that answers when the test says, or at once.
class _Credential extends FakeAuthService {
  _Credential({this.pending = true});
  final bool pending;
  final answer = Completer<AuthOutcome>();
  final enabledCalls = <bool>[];
  Completer<void>? store; // the setting's write, left pending when set
  @override
  Future<bool> isBiometricAvailable() async => true;
  @override
  Future<void> setBiometricEnabled(bool enabled) async {
    enabledCalls.add(enabled);
    final pending = store;
    if (pending != null) await pending.future;
  }
  @override
  Future<AuthOutcome> authenticate() {
    prompts++;
    return pending ? answer.future : Future.value(AuthOutcome.success);
  }
}

/// The open wallet's storage is the primary wallet's, as on a device with one.
class _StoredWallet extends MockWalletNotifier {
  _StoredWallet()
      : super(WalletState(
          keys: WalletKeys(
            publicKey: Uint8List(WalletKeys.pubKeySize),
            address:
                'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
            derivationPath: "m/44'/21329'/0'/0/0",
            accountIndex: 0,
            createdAt: DateTime(2026, 1, 1),
          ),
          network: SoqNetwork.mainnet,
          backupConfirmed: true,
          isInitialized: true,
        ));
  @override
  SecureStorageService openWalletStorage() => SecureStorageService();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final shared = <MethodCall>[];
  final clipboard = <String>[];
  Completer<Object?>? sheet; // the share sheet, left up when set
  late Directory temp;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    secureStore[_mnemonicKey] = List.filled(24, 'abandon').join(' ');
    shared.clear();
    clipboard.clear();
    sheet = null;
    temp = Directory.systemTemp.createTempSync('settings_after_lock');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'), (call) async {
      shared.add(call);
      final up = sheet;
      if (up != null) await up.future;
      return 'dev.fluttercommunity.plus/share/unavailable';
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => temp.path);
    messenger.setMockMessageHandler(
        'dev.flutter.pigeon.path_provider_android.PathProviderApi.getTemporaryPath',
        (_) async => const StandardMessageCodec().encodeMessage([temp.path]));
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add('${(call.arguments as Map)['text']}');
      }
      return null;
    });
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  /// Opens the settings screen under [show]; [realSession] keeps the
  /// session rule itself in place of the double.
  Future<ProviderContainer> open(WidgetTester t, _Credential credential,
      {ValueNotifier<bool>? show, bool realSession = false}) async {
    t.view.physicalSize = const Size(430, 3000);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final on = show ?? ValueNotifier(true);
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(credential),
        if (!realSession) sessionProvider.overrideWith(MockSessionNotifier.new),
        quietDisplayPrefs,
        walletProvider.overrideWith(_StoredWallet.new),
      ],
      child: MaterialApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: on,
          builder: (context, s, child) =>
              s ? const SettingsPilotScreen() : const SizedBox.shrink(),
        ),
      ),
    ));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    return ProviderScope.containerOf(
        t.element(find.byType(SettingsPilotScreen)));
  }

  Future<void> tapExport(WidgetTester t) async {
    await t.tap(find.text('Encrypted backup'));
    await t.pumpAndSettle();
    final fields = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField));
    await t.enterText(fields.at(0), _password);
    await t.enterText(fields.at(1), _password);
    await t.tap(find.text('EXPORT'));
    await t.pump();
  }

  /// Lets the key derivation and the hand-off run on real time.
  Future<void> settle(WidgetTester t, {bool Function()? until}) async {
    for (var i = 0; i < 60 && !(until?.call() ?? false); i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump();
    }
    await t.pump(const Duration(seconds: 1));
  }

  Future<void> tearDownTree(WidgetTester t) async {
    await t.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await t.pump(const Duration(minutes: 1));
  }

  testWidgets('a biometric toggle answered after the screen is gone sets '
      'nothing and throws nothing', (t) async {
    final credential = _Credential();
    final show = ValueNotifier(true);
    await open(t, credential, show: show);
    await t.tap(find.text('Biometric lock'));
    await t.pump();
    expect(credential.prompts, 1);

    show.value = false; // the lock routes away
    await t.pump();
    credential.answer.complete(AuthOutcome.success);
    await settle(t);

    expect(t.takeException(), isNull);
    expect(credential.enabledCalls, isEmpty);
    await tearDownTree(t);
  });

  testWidgets('a biometric toggle answered under a locked wallet sets '
      'nothing', (t) async {
    final credential = _Credential();
    final container = await open(t, credential);
    await t.tap(find.text('Biometric lock'));
    await t.pump();
    expect(credential.prompts, 1);

    await container.read(authProvider.notifier).lock();
    credential.answer.complete(AuthOutcome.success);
    await settle(t);

    expect(credential.enabledCalls, isEmpty);
    await tearDownTree(t);
  });

  testWidgets('an export credential answered after the screen is gone '
      'exports nothing and throws nothing', (t) async {
    final credential = _Credential();
    final show = ValueNotifier(true);
    await open(t, credential, show: show);
    await tapExport(t);
    expect(credential.prompts, 1);

    show.value = false;
    await t.pump();
    credential.answer.complete(AuthOutcome.success);
    await settle(t);

    expect(t.takeException(), isNull);
    expect(shared, isEmpty);
    expect(clipboard, isEmpty);
    await tearDownTree(t);
  });

  testWidgets('an export credential answered under a locked wallet exports '
      'nothing', (t) async {
    final credential = _Credential();
    final container = await open(t, credential);
    await tapExport(t);
    expect(credential.prompts, 1);

    await container.read(authProvider.notifier).lock();
    credential.answer.complete(AuthOutcome.success);
    await settle(t);

    expect(shared, isEmpty);
    expect(clipboard, isEmpty);
    await tearDownTree(t);
  });

  testWidgets('a share sheet that closes after the screen is gone throws '
      'nothing', (t) async {
    final credential = _Credential(pending: false);
    final show = ValueNotifier(true);
    sheet = Completer<Object?>();
    await open(t, credential, show: show);
    await tapExport(t);
    await settle(t, until: () => shared.isNotEmpty);
    expect(shared, hasLength(1), reason: 'the sheet is up');

    show.value = false;
    await t.pump();
    sheet!.complete(null);
    await settle(t);

    expect(t.takeException(), isNull);
    await tearDownTree(t);
  });

  testWidgets('a biometric setting written after the screen is gone throws '
      'nothing', (t) async {
    final credential = _Credential(pending: false)..store = Completer<void>();
    final show = ValueNotifier(true);
    await open(t, credential, show: show);
    await t.tap(find.text('Biometric lock'));
    await t.pump();
    expect(credential.enabledCalls, [true], reason: 'the write is under way');

    show.value = false;
    await t.pump();
    credential.store!.complete();
    await settle(t);

    expect(t.takeException(), isNull);
    await tearDownTree(t);
  });

  testWidgets('a settings screen gone with its share sheet never closed '
      'leaves no guard up', (t) async {
    final credential = _Credential(pending: false);
    final show = ValueNotifier(true);
    sheet = Completer<Object?>();
    final container = await open(t, credential, show: show, realSession: true);
    final session = container.read(sessionProvider.notifier);
    await session.setTimeoutMinutes(0); // the background rule alone
    await t.pump();
    await tapExport(t);
    await settle(t, until: () => shared.isNotEmpty);
    expect(shared, hasLength(1), reason: 'the sheet is up');

    show.value = false;
    await t.pump();
    session.onAppBackground();
    session.onAppForeground();
    expect(container.read(authProvider).value, AuthStatus.locked,
        reason: 'the gone screen left its share sheet guard up');
    await tearDownTree(t);
  });

  testWidgets('a settings screen gone with its prompt never answered leaves '
      'no guard up', (t) async {
    final credential = _Credential();
    final show = ValueNotifier(true);
    final container = await open(t, credential, show: show, realSession: true);
    final session = container.read(sessionProvider.notifier);
    await session.setTimeoutMinutes(0); // the background rule alone
    await t.pump();
    await t.tap(find.text('Biometric lock'));
    await t.pump();
    expect(credential.prompts, 1);

    show.value = false;
    await t.pump();
    session.onAppBackground();
    session.onAppForeground();
    expect(container.read(authProvider).value, AuthStatus.locked,
        reason: 'the gone screen left its prompt guard up');
    await tearDownTree(t);
  });
}
