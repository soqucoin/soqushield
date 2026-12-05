// Whether the app can read back the encrypted backup it writes.
//
// Settings, "Encrypted backup", writes the wallet's phrase into a
// password-protected file, and its dialog says of the password "You'll need
// it to restore" (settings_pilot_screen.dart, _showExportDialog). The file is
// read by BackupService.importBackup alone. The first case exports a file from
// a stored wallet and opens it through that function, to show the file itself
// is good. The second lists every Dart file under lib/ and checks that
// something other than the service calls the import, so that a user on a
// device with no wallet has a screen that takes the file.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:soqushield/models/wallet_keys.dart';
import 'package:soqushield/services/backup_service.dart';
import 'package:soqushield/services/secure_storage_service.dart';
import 'package:soqushield/services/xmss_key_manager.dart';

import 'lite_test_support.dart';

const _phrase =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon art';

const _password = 'a-long-enough-passphrase';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the file the export writes opens with its password and holds the '
      'phrase', () async {
    installSecureStorageMock();
    final storage = SecureStorageService();
    await storage.storeWallet(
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
    final backup = BackupService(storage);

    final bytes = (await backup.exportBackup(_password))!;

    expect(await backup.importBackup(bytes, _password), _phrase);
  });

  test('importBackup hands the phrase back and installs nothing', () async {
    installSecureStorageMock();
    final storage = SecureStorageService();
    await storage.storeWallet(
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
    // A device that holds a vault, so the export writes it into the file;
    // the vault is then gone before the file is read back.
    secureStore['xmss_vault_seed_v1'] = 'ab' * 32;
    secureStore['xmss_vault_leaf_index_v1'] = '3';
    secureStore['xmss_vault_tree_depth_v1'] = '4';
    final backup = BackupService(storage);
    final bytes = (await backup.exportBackup(_password))!;
    secureStore.removeWhere((k, _) => k.startsWith('xmss_vault_'));
    expect(await XmssKeyManager().hasVault(), isFalse);
    final callsBefore = secureStorageCalls.length;

    final mnemonic = await backup.importBackup(bytes, _password);

    expect(mnemonic, _phrase);
    expect(secureStorageCalls.skip(callsBefore).where((c) => c.startsWith('write')), isEmpty,
        reason: 'reading a backup writes nothing');
    expect(await XmssKeyManager().hasVault(), isFalse);
  });

  test('a screen or provider of the app reads the backup file back', () {
    final settings =
        File('lib/screens/settings/settings_pilot_screen.dart')
            .readAsStringSync();
    expect(settings.contains('exportBackup('), isTrue,
        reason: 'the export moved; point this test at its new place');

    final callers = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('services/backup_service.dart')) continue;
      if (entity.readAsStringSync().contains('importBackup(')) {
        callers.add(entity.path);
      }
    }

    expect(callers, isNotEmpty,
        reason: 'Settings writes an encrypted backup and says the password '
            'is needed to restore, and no file under lib/ calls the import: '
            'the app has no screen that takes the file');
  });
}
