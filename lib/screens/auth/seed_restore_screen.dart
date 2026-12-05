// Restore from the 24 words on the instrument language.
//
// Twenty-four numbered fields on one screen, a paste action, one lit primary
// button once every field holds a word. The validation, the screen-lock
// requirement and the restore path are the 2.1.0 screen's, unchanged.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/auth_provider.dart';
import '../../providers/session_provider.dart';
import '../../providers/wallet_provider.dart';
import '../../services/backup_service.dart';
import '../../services/key_service.dart';
import '../../services/screen_capture.dart';
import '../../services/secure_storage_service.dart';
import '../../theme/instrument.dart';
import '../../widgets/seed_word_grid.dart';

/// Seed phrase restore screen — allows the user to enter their
/// 24-word mnemonic to restore a wallet on a new device.
class SeedRestoreScreen extends ConsumerStatefulWidget {
  const SeedRestoreScreen({super.key});

  @override
  ConsumerState<SeedRestoreScreen> createState() => _SeedRestoreScreenState();
}

class _SeedRestoreScreenState extends ConsumerState<SeedRestoreScreen> {
  final List<TextEditingController> _controllers =
      List.generate(24, (_) => TextEditingController());
  final List<FocusNode> _focusNodes = List.generate(24, (_) => FocusNode());
  final _keyService = KeyService();
  bool _restoring = false;
  String? _error;

  /// ⛔ The recovery phrase is NOT covered by the owner's screenshot setting.
  ///
  /// Someone turns screenshots on to share a balance or a receive code; that
  /// decision must not silently extend to the one screen whose contents ARE
  /// the wallet. A phrase screenshotted once lives in the camera roll, and
  /// from there in whatever cloud backs the camera roll up, for good. So this
  /// screen re-asserts protection while it is visible and hands the owner's
  /// setting back when it leaves. The shield is taken as the state is
  /// created, so a preference that loads or changes while the phrase is on
  /// screen is held until it leaves.
  final CaptureShield _shield = ScreenCapture.shield();

  @override
  void initState() {
    super.initState();
    // The focused cell lights its hairline: repaint on every focus move.
    for (final f in _focusNodes) {
      f.addListener(_onFocusChange);
    }
  }

  void _onFocusChange() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _shield.release();
    for (final c in _controllers) {
      c.dispose();
    }
    for (final f in _focusNodes) {
      f.removeListener(_onFocusChange);
      f.dispose();
    }
    super.dispose();
  }

  bool get _allFilled =>
      _controllers.every((c) => c.text.trim().isNotEmpty);

  String get _mnemonic =>
      _controllers.map((c) => c.text.trim().toLowerCase()).join(' ');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Instrument.void0,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Back is held while the restore runs, as on the create screen.
            InstrumentTopBar(
                label: 'RESTORE',
                onBack: _restoring ? null : () => context.go('/welcome')),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 12),
                  const InstrumentPageHead(
                    title: 'Restore Wallet',
                    lead: 'Enter your 24-word recovery phrase to restore your '
                        'wallet on this device.',
                    size: 22,
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      InstrumentActionChip(
                        label: 'Paste from clipboard',
                        icon: Icons.content_paste_rounded,
                        onTap: _pasteAll,
                      ),
                      InstrumentActionChip(
                        label: 'Open encrypted backup',
                        icon: Icons.folder_open_rounded,
                        onTap: _openBackupFile,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                child: SeedWordGrid(count: 24, cellBuilder: (_, i) => _cell(i)),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 10, 22, 0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(Icons.error_outline,
                          size: 14, color: Instrument.threat),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_error!,
                          style: const TextStyle(
                              color: Instrument.threat,
                              fontSize: 11.5,
                              height: 1.4)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 22),
              child: _restoring
                  ? const InstrumentBusyButton(label: 'RESTORING')
                  : InstrumentButton(
                      label: 'Restore wallet',
                      icon: Icons.vpn_key_outlined,
                      primary: true,
                      enabled: _allFilled,
                      onTap: _restore,
                    ),
            ),
            const SizedBox(height: 18),
          ],
        ),
      ),
    );
  }

  Widget _cell(int index) => SeedWordCell(
        number: index + 1,
        active: _focusNodes[index].hasFocus,
        child: TextField(
          controller: _controllers[index],
          focusNode: _focusNodes[index],
          onChanged: (_) => setState(() => _error = null),
          onSubmitted: (_) {
            if (index < 23) {
              _focusNodes[index + 1].requestFocus();
            }
          },
          style: SeedWordCell.wordStyle,
          cursorColor: Instrument.signal,
          decoration: const InputDecoration(
            filled: false,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            contentPadding: EdgeInsets.symmetric(horizontal: 2, vertical: 10),
            isDense: true,
          ),
          textInputAction:
              index < 23 ? TextInputAction.next : TextInputAction.done,
          // The words are a secret: no correction, no suggestions, and no
          // keyboard may learn them for its personal dictionary.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
        ),
      );

  /// The prefix the export puts before the backup, base64, on the clipboard
  /// when the share sheet is unavailable (settings_pilot_screen.dart).
  static const _clipboardBackupPrefix = 'soqbackup:';

  Future<void> _pasteAll() async {
    try {
      final data = await Clipboard.getData('text/plain');
      if (!mounted) return;
      if (data?.text == null) return;

      final text = data!.text!.trim();
      if (text.startsWith(_clipboardBackupPrefix)) {
        // The export's clipboard form of the encrypted backup.
        final Uint8List bytes;
        try {
          bytes = base64Decode(text.substring(_clipboardBackupPrefix.length));
        } on FormatException {
          setState(() => _error = 'The clipboard holds a damaged backup');
          return;
        }
        await _fillFromBackup(bytes);
        return;
      }

      final words = text.split(RegExp(r'\s+'));
      if (words.length != 24) {
        setState(() => _error = 'Clipboard must contain exactly 24 words');
        return;
      }

      _fillWords(words);
    } catch (e) {
      if (mounted) setState(() => _error = 'Unable to read clipboard');
    }
  }

  /// The encrypted backup Settings writes (`.soqbackup`), picked from the
  /// device's files. Its phrase goes into the word cells, and the usual
  /// Restore follows, as for a typed phrase.
  Future<void> _openBackupFile() async {
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.pickFiles(withData: true);
    } catch (e) {
      await _clearPickerCopy();
      if (mounted) setState(() => _error = 'Unable to open the file picker');
      return;
    }
    if (picked != null) await _clearPickerCopy();
    if (!mounted) return;
    final files = picked?.files ?? const <PlatformFile>[];
    final bytes = files.isEmpty ? null : files.first.bytes;
    if (bytes == null) return; // nothing picked
    await _fillFromBackup(bytes);
  }

  /// file_picker copies a picked file into the app's cache on Android and its
  /// tmp folder on iOS. The bytes are in memory once the picker returns, so
  /// the copy is removed before the password is asked. A failure to remove
  /// it does not stop the restore.
  Future<void> _clearPickerCopy() async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    try {
      await FilePicker.clearTemporaryFiles();
    } catch (_) {}
  }

  /// Asks for the backup's password, opens [bytes] with it, and puts the
  /// phrase in the word cells. The file is read by BackupService.importBackup,
  /// the one reader of the format the export writes, which stores nothing:
  /// the usual Restore follows, with its checks.
  Future<void> _fillFromBackup(Uint8List bytes) async {
    final password = await _askBackupPassword();
    if (!mounted || password == null || password.isEmpty) return;
    setState(() => _error = null);
    try {
      final mnemonic = await BackupService(SecureStorageService())
          .importBackup(bytes, password);
      if (!mounted) return;
      final words = mnemonic.trim().split(RegExp(r'\s+'));
      if (words.length != 24) {
        setState(() => _error = 'The backup does not hold a 24-word phrase');
        return;
      }
      _fillWords(words);
    } on BackupException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Unable to read the backup');
    }
  }

  void _fillWords(List<String> words) {
    for (var i = 0; i < 24; i++) {
      _controllers[i].text = words[i].toLowerCase();
    }
    setState(() => _error = null);
    if (!kIsWeb) HapticFeedback.mediumImpact();
  }

  /// The password the backup was encrypted with. Null when dismissed.
  Future<String?> _askBackupPassword() {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Instrument.void2,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.zero,
            side: BorderSide(color: Instrument.line.withValues(alpha: 0.6))),
        title: const Text('Encrypted backup',
            style: TextStyle(
                color: Instrument.readout,
                fontSize: 16,
                fontWeight: FontWeight.w500)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Enter the password the backup was made with.',
                style: TextStyle(
                    color: Instrument.faint, fontSize: 12, height: 1.5)),
            const SizedBox(height: 16),
            TextField(
              controller: ctrl,
              obscureText: true,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              cursorColor: Instrument.signal,
              style: const TextStyle(color: Instrument.readout, fontSize: 14),
              onSubmitted: (v) => Navigator.pop(ctx, v),
              decoration: InputDecoration(
                hintText: 'Password',
                hintStyle: TextStyle(color: Instrument.faint, fontSize: 13),
                filled: true,
                fillColor: Instrument.void0,
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.zero,
                    borderSide: BorderSide(
                        color: Instrument.line.withValues(alpha: 0.5))),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.zero,
                    borderSide: BorderSide(
                        color: Instrument.line.withValues(alpha: 0.5))),
                focusedBorder: const OutlineInputBorder(
                    borderRadius: BorderRadius.zero,
                    borderSide: BorderSide(color: Instrument.signal)),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            style: TextButton.styleFrom(
                shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.zero)),
            child: const Text('CANCEL',
                style: TextStyle(
                    color: Instrument.label,
                    fontSize: 11,
                    fontFamily: kMono,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 11 * 0.1)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            style: TextButton.styleFrom(
                shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.zero)),
            child: const Text('OPEN',
                style: TextStyle(
                    color: Instrument.signal,
                    fontSize: 11,
                    fontFamily: kMono,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 11 * 0.1)),
          ),
        ],
      ),
    );
  }

  Future<void> _restore() async {
    final mnemonic = _mnemonic;

    // Validate mnemonic
    if (!_keyService.validateMnemonic(mnemonic)) {
      setState(() => _error = 'Invalid recovery phrase. Check your words and try again.');
      if (!kIsWeb) HapticFeedback.heavyImpact();
      return;
    }

    // Read before the first await: a restore that stored its phrase goes on
    // to the account record and the auth status whether or not the screen
    // is still up, and a screen that has gone cannot read its `ref`.
    final container = ProviderScope.containerOf(context, listen: false);
    final authService = container.read(authServiceProvider);

    // bead agx: the app locks on every launch via the device screen lock.
    // Importing on a device WITHOUT one produces an unopenable wallet after
    // restart — require enrollment before restore.
    if (!await authService.isDeviceAuthAvailable()) {
      if (!mounted) return;
      setState(() => _error = 'Set a screen lock (PIN, pattern or passcode) '
          'in your device settings first — SoquShield uses it to protect '
          'your wallet.');
      if (!kIsWeb) HapticFeedback.heavyImpact();
      return;
    }
    if (!mounted) return;

    setState(() {
      _restoring = true;
      _error = null;
    });
    if (!kIsWeb) HapticFeedback.mediumImpact();

    try {
      await container.read(walletProvider.notifier).restoreFromMnemonic(mnemonic);
      // The notifier reports a failed restore in its state, not by throwing,
      // and the auth status stays as it was. A refused restore stored
      // nothing; one that failed after its store leaves the restored phrase
      // stored. Either way no account record is written.
      final error = container.read(walletProvider).error;
      if (error != null) {
        if (mounted) {
          setState(() {
            _error = error;
            _restoring = false;
          });
        }
        return;
      }

      // The next launch finds the restored wallet by its phrase, not by this
      // record (AuthNotifier._checkAuthState). The record and the status
      // `authenticated` are for this run: without them the wallet is loaded
      // while the status says no account, and no lock acts on it. A failed
      // record write still sets the status, as on the create screen.
      try {
        if (!await authService.hasAccount()) {
          await authService.createAccount('My Wallet');
        }
      } catch (e) {
        debugPrint('Account record write failed: $e');
      }
      await container.read(authProvider.notifier).onAccountCreated();

      if (mounted) {
        context.go('/risk-disclosure');
      } else {
        // The screen has gone, so no risk disclosure follows and no tap may
        // come: the inactivity timer starts here, as a touch would start it.
        container.read(sessionProvider.notifier).recordActivity();
      }
    } catch (e) {
      debugPrint('Restore error: $e');
      if (mounted) {
        setState(() {
          _error = 'Restoration failed: ${e.toString()}';
          _restoring = false;
        });
      }
    }
  }
}
