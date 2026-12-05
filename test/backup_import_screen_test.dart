// The encrypted backup read back on the restore screen: the import installs
// no vault the file carries, the picker and clipboard paths leave no uncaught
// error, and the picker leaves no cached copy of the file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/providers/auth_provider.dart';
import 'package:soqushield/providers/session_provider.dart';
import 'package:soqushield/providers/wallet_provider.dart';
import 'package:soqushield/screens/auth/seed_restore_screen.dart';
import 'package:soqushield/services/backup_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/xmss_key_manager.dart';

import 'lite_test_support.dart';

const _phrase =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon art';
const _password = 'a-long-enough-passphrase';
const _pickerChannel = MethodChannel('miguelruivo.flutter.plugins.filepicker');

Iterable<String> _writesSince(int from) =>
    secureStorageCalls.skip(from).where((c) => !c.startsWith('read'));

/// A version-1 file in the export's layout, holding [_phrase].
Uint8List _backupFile() {
  final salt = Uint8List(32)..fillRange(0, 32, 7);
  final nonce = Uint8List(12)..fillRange(0, 12, 9);
  final key = deriveBackupKey(_password, salt, 1);
  final gcm = GCMBlockCipher(AESEngine())
    ..init(true, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));
  final body = gcm.process(
      Uint8List.fromList(utf8.encode(json.encode({'mnemonic': _phrase}))));
  return Uint8List.fromList([0x53, 0x4f, 0x51, 0x42, 1, ...salt, ...nonce, ...body]);
}

class _RecordingWallet extends Notifier<WalletState> implements WalletNotifier {
  final restores = <String>[];
  @override
  WalletState build() => const WalletState();
  @override
  Future<void> restoreFromMnemonic(String mnemonic) async => restores.add(mnemonic);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The picker's channel calls, by method name.
final List<String> _pickerCalls = [];

Future<void> _pumpRestoreScreen(
    WidgetTester tester, Future<Object?> Function() pickerAnswer,
    {Future<Object?> Function()? clipboardAnswer}) async {
  tester.view.physicalSize = const Size(430, 1400) * 3;
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  _pickerCalls.clear();
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_pickerChannel, (call) async {
    _pickerCalls.add(call.method);
    if (call.method == 'clear') return true;
    return pickerAnswer();
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_pickerChannel, null));
  if (clipboardAnswer != null) {
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return clipboardAnswer();
      return null;
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  }
  await tester.pumpWidget(ProviderScope(
    overrides: [
      authProvider.overrideWith(() => MockAuthNotifier(AuthStatus.locked)),
      authServiceProvider.overrideWithValue(FakeAuthService()),
      sessionProvider.overrideWith(MockSessionNotifier.new),
      quietDisplayPrefs,
      walletProvider.overrideWith(_RecordingWallet.new),
    ],
    child: const MaterialApp(home: SeedRestoreScreen()),
  ));
  await tester.pump();
}

/// Runs [body] and returns every error it left uncaught, in the zone or
/// through FlutterError.
Future<List<Object>> _uncaught(WidgetTester tester, Future<void> Function() body) async {
  final errors = <Object>[];
  final previous = FlutterError.onError;
  FlutterError.onError = (details) => errors.add(details.exception);
  try {
    await runZonedGuarded(body, (e, _) => errors.add(e));
    await tester.pump();
  } finally {
    FlutterError.onError = previous;
  }
  final pending = tester.takeException();
  if (pending != null) errors.add(pending);
  return errors;
}

void main() {
  setUp(installSecureStorageMock);

  // F3. The pull request's own case exports from a device with no vault, so
  // the file carries none, and it passes against the import it replaced.
  test('F3: a backup that carries a vault installs no vault on import', () async {
    await SecureStorageService().storeWallet(
      mnemonic: _phrase,
      keys: WalletKeys(
        publicKey: Uint8List(WalletKeys.pubKeySize),
        address: 'sq1test',
        derivationPath: "m/44'/21329'/0'/0/0",
        accountIndex: 0,
        createdAt: DateTime(2026, 1, 1),
      ),
      network: SoqNetwork.mainnet,
    );
    secureStore['xmss_vault_seed_v1'] = 'ab' * 32;
    secureStore['xmss_vault_leaf_index_v1'] = '3';
    secureStore['xmss_vault_tree_depth_v1'] = '4';
    final backup = BackupService(SecureStorageService());
    final file = (await backup.exportBackup(_password))!;
    secureStore.removeWhere((k, _) => k.startsWith('xmss_vault_'));
    expect(await XmssKeyManager().hasVault(), isFalse);
    final from = secureStorageCalls.length;

    expect(await backup.importBackup(file, _password), _phrase);

    expect(_writesSince(from), isEmpty, reason: 'reading a backup writes nothing');
    expect(await XmssKeyManager().hasVault(), isFalse,
        reason: 'the vault the file carries stays in the file');
  });

  // F4. file_picker can answer with an empty list (iOS when the move into the
  // app fails, Android on its clipData branch); `.single` then throws.
  testWidgets('F4: a picker answer with no file leaves no uncaught error',
      (tester) async {
    await _pumpRestoreScreen(tester, () async => <Map>[]);
    final errors = await _uncaught(tester, () async {
      await tester.tap(find.text('OPEN ENCRYPTED BACKUP'));
      await tester.pump();
      await tester.pump();
    });
    expect(errors, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
  });

  // F5. No mounted check after the picker's await: the password dialog is
  // asked for on a screen that has gone.
  testWidgets('F5: the screen gone while the picker is open leaves no uncaught '
      'error', (tester) async {
    final hold = Completer<Object?>();
    await _pumpRestoreScreen(tester, () => hold.future);
    final file = _backupFile();
    final errors = await _uncaught(tester, () async {
      await tester.tap(find.text('OPEN ENCRYPTED BACKUP'));
      await tester.pump();
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      hold.complete([
        {'path': '/x/b.soqbackup', 'name': 'b.soqbackup', 'size': file.length, 'bytes': file}
      ]);
      await tester.pump();
      await tester.pump();
    });
    expect(errors, isEmpty);
  });

  // F6. file_picker copies the picked file into the app's cache (Android
  // cacheDir/file_picker, iOS tmp); nothing clears it.
  testWidgets('F6: the copy of a picked backup is cleared once it is read',
      (tester) async {
    final file = _backupFile();
    await _pumpRestoreScreen(tester, () async => [
          {'path': '/x/b.soqbackup', 'name': 'b.soqbackup', 'size': file.length, 'bytes': file}
        ]);
    await tester.tap(find.text('OPEN ENCRYPTED BACKUP'));
    await tester.pump();
    await tester.pump();
    expect(_pickerCalls, contains('clear'));
  });

  // The export's clipboard form of a backup takes the same way into the
  // password dialog as a picked file; the screen can go while the clipboard
  // read is pending.
  testWidgets('the screen gone during a clipboard read of a backup leaves no '
      'uncaught error', (tester) async {
    final hold = Completer<Object?>();
    await _pumpRestoreScreen(tester, () async => null,
        clipboardAnswer: () => hold.future);
    final text = 'soqbackup:${base64Encode(_backupFile())}';
    final errors = await _uncaught(tester, () async {
      await tester.tap(find.text('PASTE FROM CLIPBOARD'));
      await tester.pump();
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      hold.complete({'text': text});
      await tester.pump();
      await tester.pump();
    });
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  // On Android a copy that fails part way stays in cacheDir/file_picker and
  // the plugin answers with an error.
  testWidgets('a picker error still clears the picker copy', (tester) async {
    await _pumpRestoreScreen(
        tester, () async => throw PlatformException(code: 'unknown_path'));
    await tester.tap(find.text('OPEN ENCRYPTED BACKUP'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Unable to open the file picker'), findsOneWidget);
    expect(_pickerCalls, contains('clear'));
  });
}
