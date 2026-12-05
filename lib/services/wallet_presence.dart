// Whether this device holds a wallet, kept outside the secure store.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tx_history_service.dart';

/// A mark, in the plain preferences file, that this device holds a wallet.
///
/// ⛔ WHY A SECOND RECORD. On Android the secure store is
/// EncryptedSharedPreferences, and when it fails to open at a launch the
/// plugin (flutter_secure_storage 9.2.4, `ensureInitialized`) logs the
/// error and reads its one file without the encryption for the life of the
/// process: the entries written through the encryption are not found, a
/// read returns null and nothing is thrown. The app then saw "no wallet",
/// offered onboarding to a wallet-holder, and a wallet created there was
/// written without the encryption into the same file, then copied over the
/// stored phrase at the next launch, when the encryption opened and the
/// plugin converted every such entry. This mark lives in a different file, so it is readable when
/// the store is not, and it carries no secret: only that a wallet is here.
///
/// The mark is written BEFORE the phrase, and a phrase is not stored
/// unless the mark landed: a wallet without its mark is a wallet the next
/// store fallback would offer to replace.
///
/// Android only. The iOS keychain has no second file, so on iOS a store
/// that reads no wallet holds none, and a mark restored from a backup of
/// another phone would hold a device with no wallet behind it. Elsewhere
/// the mark is neither written nor read. On Android the preferences file
/// is kept out of cloud backup and device transfer
/// (res/xml/data_extraction_rules.xml) for the same reason.
class WalletPresence {
  WalletPresence._();

  static const key = 'soqshield_wallet_on_device';

  static bool get _applies =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Record that a wallet is stored on this device. True when the mark is
  /// in the preferences file; false when it is not, and then no phrase
  /// may be stored behind it.
  static Future<bool> mark() async {
    if (!_applies) return true;
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setBool(key, true) && prefs.getBool(key) == true;
    } catch (e) {
      debugPrint('WalletPresence: mark not written: $e');
      return false;
    }
  }

  /// Remove the mark, on a wipe.
  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(key);
    } catch (e) {
      debugPrint('WalletPresence: mark not cleared: $e');
    }
  }

  /// Whether the mark is set: true, false, or null when the preferences
  /// cannot be read. Null is not "no wallet": a caller that cannot tell
  /// protects the wallet, as it does when the secure store cannot be read.
  static Future<bool?> marked() async {
    if (!_applies) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(key) == true;
    } catch (e) {
      debugPrint('WalletPresence: mark not read: $e');
      return null;
    }
  }

  /// ⛔ Whether the preferences file says a wallet is on this device: true,
  /// false, or null when it cannot be read. Every reader that decides
  /// whether a store that reads no wallet is believed asks this, not
  /// [marked].
  ///
  /// True when the mark is set, and also, with no mark, when the file holds
  /// a transaction history ([TxHistoryService.isHistoryKey]). Builds up to
  /// 2.8.0 wrote no mark: a wallet they stored gets it at the first launch
  /// that reads its phrase, and until then its history is the record that
  /// it is here. Those builds wrote the history at a send and at the first
  /// refresh that found a transaction, and their wipe removed it. A wallet
  /// they stored that never sent and never had a transaction found has
  /// neither, and is not covered. A history with no wallet behind it holds
  /// the device as a mark does, until the wipe in Settings removes both.
  static Future<bool?> indicated() async {
    final mark = await marked();
    if (mark != false || !_applies) return mark;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getKeys().any(TxHistoryService.isHistoryKey);
    } catch (e) {
      debugPrint('WalletPresence: history not read: $e');
      return null;
    }
  }
}
