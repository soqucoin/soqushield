// Recovery phrase (backup) on the instrument language.
//
// The first screen a new holder meets after key generation, and the one
// Settings reopens. The grid is the instrument: all 24 words on one screen,
// numbered, nothing decorative. The copy with the clipboard clear, the
// confirmation and the continue are the 2.1.0 screen's; when the reveal asks
// for the device credential is stated at _onRevealTapped.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/auth_provider.dart';
import '../../providers/session_provider.dart';
import '../../providers/wallet_provider.dart';
import '../../services/screen_capture.dart';
import '../../theme/instrument.dart';
import '../../widgets/seed_word_grid.dart';

/// Seed phrase backup screen — displays the 24-word mnemonic
/// and requires the user to confirm they've written it down.
///
/// SECURITY: This screen should only be shown ONCE after wallet creation.
/// The seed phrase is the ONLY way to recover the wallet.
class SeedBackupScreen extends ConsumerStatefulWidget {
  const SeedBackupScreen({super.key});

  @override
  ConsumerState<SeedBackupScreen> createState() => _SeedBackupScreenState();
}

class _SeedBackupScreenState extends ConsumerState<SeedBackupScreen> {
  bool _revealed = false;
  bool _confirmed = false;
  bool _saving = false;
  List<String> _loadedWords = [];

  /// True while this is the display that follows the wallet's creation: the
  /// words came from [WalletNotifier.takeCreatedPhrase]. A lock ends it.
  bool _createdDisplay = false;

  @override
  void initState() {
    super.initState();
    _loadSeedPhrase();
  }

  @override
  void dispose() {
    // Hand the owner's choice back. Not awaited — dispose cannot be async;
    // ScreenCapture orders the platform calls itself.
    _shield.release();
    // A prompt still up as this screen goes may never answer: its guard
    // comes down here, as the lock screen's does.
    for (final guard in _promptGuards) {
      guard.release();
    }
    _promptGuards.clear();
    super.dispose();
  }

  /// The guards over this screen's pending reveal prompts. A return past the
  /// grace locks the wallet with a prompt still up and the lock disposes
  /// this screen; a prompt that then never answers would hold its guard up
  /// for the rest of the process, and every later departure within the
  /// grace would read as the app's own UI. [dispose] releases them.
  final _promptGuards = <SystemUiGuard>{};

  /// Run [prompt], the app's own system UI, under a guard this screen holds.
  Future<T> _underPrompt<T>(Future<T> Function() prompt) async {
    final guard = ref.read(sessionProvider.notifier).raiseSystemUi();
    _promptGuards.add(guard);
    try {
      return await prompt();
    } finally {
      guard.release();
      _promptGuards.remove(guard);
    }
  }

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

  /// The new wallet's phrase on the display that follows its creation;
  /// otherwise the stored phrase of the open wallet.
  Future<void> _loadSeedPhrase() async {
    final created = ref.read(walletProvider.notifier).takeCreatedPhrase();
    if (created != null) {
      _createdDisplay = true;
      setState(() => _loadedWords = created.words);
      return;
    }

    try {
      final storage = ref.read(walletProvider.notifier).openWalletStorage();
      final mnemonic = await storage.readMnemonic();
      if (mnemonic != null && mnemonic.isNotEmpty) {
        setState(() => _loadedWords = mnemonic.split(' '));
      }
    } catch (e) {
      debugPrint('Failed to reload seed: $e');
    }
  }

  void _back() {
    // ⛔ Never the welcome screen. The wallet whose phrase this is already
    // exists on the device, and the welcome screen offers to create or
    // restore one. Back returns to where the phrase was opened from
    // (Settings and the home push it). The create screen opens it with go,
    // so nothing is under it: Back then goes to the risk disclosure, as
    // Continue does, and from there to the wallet, where the home keeps
    // asking for the backup until it is confirmed.
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/risk-disclosure');
    }
  }

  @override
  Widget build(BuildContext context) {
    // A lock ends the display that follows creation and hides the words: the
    // reveal after the unlock asks for the credential.
    ref.listen(authProvider, (_, next) {
      if (next.value == AuthStatus.locked && (_createdDisplay || _revealed)) {
        setState(() {
          _createdDisplay = false;
          _revealed = false;
        });
      }
    });
    final words = _loadedWords;

    return Scaffold(
      backgroundColor: Instrument.void0,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InstrumentTopBar(label: 'RECOVERY PHRASE', onBack: _back),
            Expanded(
              child: LayoutBuilder(builder: (context, constraints) {
                // A short surface at a large system text size cannot hold
                // the header, a readable grid and the actions at once: the
                // page scrolls and the grid takes its least height. Otherwise
                // the grid takes the room between the header and the actions
                // and scrolls itself only below a 38-point cell. The bound is
                // the height under which the header and the actions, at that
                // text size, leave the grid less than a few rows.
                final pageScrolls = constraints.maxHeight <
                    480 * MediaQuery.textScalerOf(context).scale(1);
                final middle = _revealed
                    ? SeedWordGrid(
                        count: words.length,
                        cellBuilder: (_, i) => SeedWordCell(
                          number: i + 1,
                          child: SeedWord(words[i]),
                        ),
                      )
                    : _revealPanel();
                final body = Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize:
                        pageScrolls ? MainAxisSize.min : MainAxisSize.max,
                    children: [
                      const SizedBox(height: 12),
                      const InstrumentPageHead(
                        title: 'Write down these 24 words in order.',
                        lead: 'This is the ONLY way to recover your wallet.',
                        size: 22,
                      ),
                      const SizedBox(height: 14),
                      _warning(),
                      const SizedBox(height: 14),
                      if (pageScrolls)
                        SizedBox(
                          height: _revealed
                              ? SeedWordGrid.minHeightFor(words.length)
                              : 200,
                          child: middle,
                        )
                      else
                        Expanded(child: middle),
                      if (_revealed) ...[
                        const SizedBox(height: 10),
                        Center(
                          child: InstrumentActionChip(
                            label: 'Copy all',
                            icon: Icons.copy_outlined,
                            onTap: () => _copyAll(words),
                          ),
                        ),
                        const SizedBox(height: 12),
                        _confirmRow(),
                        const SizedBox(height: 12),
                        if (_saving)
                          const InstrumentBusyButton(label: 'SAVING')
                        else
                          InstrumentButton(
                            label: 'Continue',
                            icon: Icons.east_rounded,
                            primary: true,
                            enabled: _confirmed,
                            onTap: _onContinue,
                          ),
                      ],
                      const SizedBox(height: 18),
                    ],
                  ),
                );
                return pageScrolls
                    ? SingleChildScrollView(
                        physics: const BouncingScrollPhysics(), child: body)
                    : body;
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _warning() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.zero,
          border: Border.all(
              color: Instrument.threat.withValues(alpha: 0.45), width: 1),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.warning_amber_rounded,
                  size: 15, color: Instrument.threat),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Never share your recovery phrase. Anyone with these words '
                'can steal your funds.',
                style: TextStyle(
                    color: Instrument.label, fontSize: 11.5, height: 1.4),
              ),
            ),
          ],
        ),
      );

  /// SB-5: gate the reveal behind a fresh device-credential check.
  ///
  /// ⛔ The one reveal without the credential is on the display that
  /// follows the wallet's creation: this screen took the new phrase from
  /// [WalletNotifier.takeCreatedPhrase], which hands it out once. Leaving
  /// that display ends it, and a lock before or during it ends it too.
  /// Every other reveal is of the STORED phrase and is a seed export: a
  /// wallet backed up long ago, one whose backup was never confirmed (one
  /// created earlier on this run of the app included), one still loading
  /// when the screen opened, or one the platform routed here. Each demands
  /// the device credential every time, so that anyone holding an unlocked
  /// phone cannot lift the recovery phrase. On web there is no device
  /// credential to ask for, and the reveal does not ask.
  Future<void> _onRevealTapped() async {
    if (!_createdDisplay && !kIsWeb) {
      final service = ref.read(authServiceProvider);
      final ok = await _underPrompt(service.authenticateWithBiometrics);
      // The platform keeps the prompt pending while the app is away, and a
      // return past the grace locks the wallet under it; the lock routes to
      // the lock screen, which disposes this one. An answer that comes after
      // the lock reveals nothing, on a screen that is gone or on one still
      // on its way out under the locked wallet.
      if (!mounted) return;
      if (ref.read(authProvider).asData?.value != AuthStatus.authenticated) {
        return;
      }
      if (!ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Authentication required to view your recovery phrase'),
            backgroundColor: Instrument.void2,
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
    }
    if (!kIsWeb) HapticFeedback.mediumImpact();
    if (mounted) setState(() => _revealed = true);
  }

  Widget _revealPanel() => Center(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _onRevealTapped,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.zero,
              border: Border.all(color: Instrument.lineHi, width: 1),
            ),
            // The panel scales down rather than overflowing when the room
            // between the header and the bottom is short.
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.visibility_outlined,
                      size: 26, color: Instrument.label),
                  const SizedBox(height: 12),
                  const Text('Tap to reveal recovery phrase',
                      style: TextStyle(
                          color: Instrument.readout,
                          fontSize: 14,
                          fontWeight: FontWeight.w500)),
                  const SizedBox(height: 4),
                  Text('Make sure no one is watching',
                      style: TextStyle(color: Instrument.faint, fontSize: 11)),
                ],
              ),
            ),
          ),
        ),
      );

  void _copyAll(List<String> words) {
    Clipboard.setData(ClipboardData(text: words.join(' ')));
    if (!kIsWeb) HapticFeedback.lightImpact();

    // SECURITY: Auto-clear clipboard after 60 seconds
    // to prevent other apps from reading the mnemonic.
    Future.delayed(const Duration(seconds: 60), () {
      Clipboard.setData(const ClipboardData(text: ''));
    });

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
            '⚠ Recovery phrase copied — clipboard auto-clears in 60s',
            style: TextStyle(fontSize: 12)),
        backgroundColor: Instrument.void2,
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 5),
      ),
    );
  }

  Widget _confirmRow() => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _confirmed = !_confirmed),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.zero,
                color: _confirmed
                    ? Instrument.signal.withValues(alpha: 0.18)
                    : Colors.transparent,
                border: Border.all(
                    color: _confirmed ? Instrument.signal : Instrument.lineHi,
                    width: 1.5),
              ),
              child: _confirmed
                  ? const Icon(Icons.check_rounded,
                      size: 15, color: Instrument.signal)
                  : null,
            ),
            const SizedBox(width: 12),
            const Expanded(
              child: Text(
                'I have written down my recovery phrase and stored it securely',
                style: TextStyle(
                    color: Instrument.label, fontSize: 12, height: 1.3),
              ),
            ),
          ],
        ),
      );

  Future<void> _onContinue() async {
    setState(() => _saving = true);
    if (!kIsWeb) HapticFeedback.mediumImpact();

    try {
      await ref.read(walletProvider.notifier).confirmBackup();

      if (mounted) context.go('/risk-disclosure');
    } catch (e) {
      debugPrint('Backup confirm error: $e');
      if (mounted) context.go('/risk-disclosure');
    }
  }
}
