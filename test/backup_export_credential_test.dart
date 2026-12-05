// The encrypted backup carries the recovery phrase. Its export asks for the
// device credential once, before the phrase is read, and a credential that
// is refused, cancelled, unavailable or that fails exports nothing.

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

/// A device credential that ends with [outcome], or throws when it is null.
class _Credential extends FakeAuthService {
  _Credential(this.outcome);
  final AuthOutcome? outcome;
  @override
  Future<AuthOutcome> authenticate() async {
    prompts++;
    final o = outcome;
    if (o == null) throw StateError('the prompt failed');
    return o;
  }
}

/// The open wallet's storage is the primary wallet's, as on a device with one.
class _StoredWallet extends MockWalletNotifier {
  _StoredWallet(super.s);
  @override
  SecureStorageService openWalletStorage() => SecureStorageService();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final shared = <MethodCall>[];
  final clipboard = <String>[];
  late Directory temp;

  setUp(() {
    installSecureStorageMock();
    SharedPreferences.setMockInitialValues({});
    secureStore[_mnemonicKey] = List.filled(24, 'abandon').join(' ');
    shared.clear();
    clipboard.clear();
    temp = Directory.systemTemp.createTempSync('export_credential');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'), (call) async {
      shared.add(call);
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

  Future<void> export(WidgetTester t, FakeAuthService credential) async {
    t.view.physicalSize = const Size(430, 3000);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        authProvider
            .overrideWith(() => MockAuthNotifier(AuthStatus.authenticated)),
        authServiceProvider.overrideWithValue(credential),
        sessionProvider.overrideWith(MockSessionNotifier.new),
        quietDisplayPrefs,
        walletProvider.overrideWith(() => _StoredWallet(WalletState(
              keys: WalletKeys(
                publicKey: Uint8List(WalletKeys.pubKeySize),
                address: 'sq1p3j6nd46xrh8vl8ac86x8sm4dlynv95ckpyn5y4d46kte8js05k2qarf5vn',
                derivationPath: "m/44'/21329'/0'/0/0",
                accountIndex: 0,
                createdAt: DateTime(2026, 1, 1),
              ),
              network: SoqNetwork.mainnet,
              backupConfirmed: true,
              isInitialized: true,
            ))),
      ],
      child: const MaterialApp(home: SettingsPilotScreen()),
    ));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    await t.tap(find.text('Encrypted backup'));
    await t.pumpAndSettle();
    final fields = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField));
    await t.enterText(fields.at(0), _password);
    await t.enterText(fields.at(1), _password);
    secureStorageCalls.clear();
    await t.tap(find.text('EXPORT'));
    // The key derivation and the hand-off run on real time.
    bool refused() => find
        .text('Authentication required to export a backup')
        .evaluate()
        .isNotEmpty;
    for (var i = 0;
        i < 100 && shared.isEmpty && clipboard.isEmpty && !refused();
        i++) {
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

  final refusals = <String, AuthOutcome?>{
    'refused or cancelled': AuthOutcome.failed,
    'unavailable': AuthOutcome.unavailable,
    'no credential on the device': AuthOutcome.noCredential,
    'a prompt that fails': null,
  };
  for (final MapEntry(key: name, value: outcome) in refusals.entries) {
    testWidgets('a credential $name: the phrase is not read and nothing is '
        'exported', (t) async {
      final credential = _Credential(outcome);
      await export(t, credential);
      final reads = secureStorageCalls.where((c) => c == 'read $_mnemonicKey');
      await tearDownTree(t);
      expect(reads, isEmpty, reason: 'the mnemonic was read');
      expect(shared, isEmpty, reason: 'a backup file was shared');
      expect(clipboard.where((c) => c.startsWith('soqbackup:')), isEmpty,
          reason: 'a backup was copied to the clipboard');
      expect(credential.prompts, 1);
    });
  }

  testWidgets('a credential that passes: one prompt, then the backup file',
      (t) async {
    final credential = _Credential(AuthOutcome.success);
    await export(t, credential);
    await tearDownTree(t);
    expect(shared, hasLength(1));
    expect(shared.single.method, 'shareFiles');
    expect('${shared.single.arguments}', contains('.soqbackup'));
    expect(credential.prompts, 1);
  });
}
