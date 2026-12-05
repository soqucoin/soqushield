// The screen of a launch that could not open the wallet on this device.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/wallet_provider.dart';
import '../../theme/instrument.dart';

/// Shown while [WalletState.storeHeld] is true. It is a route of its own,
/// outside the wallet shell, so no tab bar or drawer is drawn under it. Its
/// one way on is Settings, which holds the wipe. Nothing reached from here
/// can create, restore or import a wallet while the hold lasts: the wallet
/// provider refuses each of them.
class StoreHoldScreen extends ConsumerWidget {
  const StoreHoldScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final held = ref.watch(walletProvider.select((w) => w.storeHeld));
    // A hold whose preferences could not be read says so; any other hold,
    // or an error set while holding, shows the store text.
    final settings = ref.watch(walletProvider
        .select((w) => w.error == kWalletSettingsUnreadable));
    if (!held) {
      // A wipe, or a load that opened the wallet, ended the hold.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) context.go('/');
      });
    }
    return Scaffold(
      backgroundColor: Instrument.void0,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.shield_outlined, color: Instrument.label, size: 48),
                const SizedBox(height: 16),
                Text(
                    settings
                        ? kWalletSettingsUnreadable
                        : kWalletStoreUnreadable,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: Instrument.readout, fontSize: 14, height: 1.5)),
                const SizedBox(height: 24),
                InstrumentButton(
                  label: 'Settings',
                  icon: Icons.settings_outlined,
                  primary: false,
                  onTap: () => context.push('/settings'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
