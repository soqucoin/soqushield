// PILOT — Send on the "Instrument-grade. Quantum-austere." language.
//
// Figure: the TRANSACTION ANATOMY while you type (this send, drawn live) and
// the NTT butterfly while you sign: the wavefront sweeps OUTWARD = your
// payment being quantum-signed (ML-DSA-44), then settles on confirm. The send
// LOGIC is preserved from the full app (SB-5 auth-before-send, SB-8
// re-entrancy lock, Halborn FIND-021 session pause, A2-07 error sanitization).
// SOQ only, transparent only. Until the network has answered since boot (no
// chain tip), a send fails closed before authentication.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'address_book_picker.dart';
import 'scan_address_sheet.dart';
import '../address_book/address_entry_dialog.dart';
import '../../providers/address_book_provider.dart';
import '../../theme/instrument.dart';
import '../../theme/figures.dart';
import '../../theme/fmt.dart';
import '../../models/wallet_keys.dart';
import '../../providers/auth_provider.dart';
import '../../providers/display_prefs_provider.dart';
import '../../providers/launch_state_provider.dart';
import '../../providers/price_provider.dart';
import '../../providers/wallet_provider.dart';
import '../../providers/session_provider.dart';
import '../../services/tx_builder.dart';

class SendPilotScreen extends ConsumerStatefulWidget {
  const SendPilotScreen({super.key});
  @override
  ConsumerState<SendPilotScreen> createState() => _SendPilotScreenState();
}

/// The amount field's formatter. Whitespace is dropped; every other
/// character is kept as written, so no key or pasted character is lost and
/// the figure is never changed by the keys after it. A lone separator, point
/// or comma, is written as the decimal point. A figure the send cannot read
/// as one amount (a character other than an ASCII digit or separator, or two
/// separators) stays in the field as written, and [amountRefusal] refuses it
/// at the send.
class DecimalSeparatorFormatter extends TextInputFormatter {
  const DecimalSeparatorFormatter();

  /// The characters [String.trim] removes.
  static bool _isWhitespace(int c) =>
      (c >= 0x09 && c <= 0x0D) ||
      c == 0x20 ||
      c == 0x85 ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue oldValue, TextEditingValue newValue) {
    final text = newValue.text;
    final buf = StringBuffer();
    // Where each offset of the text as typed lands in the text as kept, so
    // the selection follows the characters around it, whatever was dropped
    // before it.
    final kept = List<int>.filled(text.length + 1, 0);
    var separators = 0;
    var n = 0;
    for (var i = 0; i < text.length; i++) {
      kept[i] = n;
      final c = text.codeUnitAt(i);
      if (c == 0x2E || c == 0x2C) {
        separators++;
        buf.writeCharCode(c);
        n++;
      } else if (!_isWhitespace(c)) {
        buf.writeCharCode(c);
        n++;
      }
    }
    kept[text.length] = n;
    var out = buf.toString();
    if (separators == 1) out = out.replaceFirst(',', '.');
    if (out == text) return newValue;
    int at(int offset) => kept[offset.clamp(0, text.length)];
    return TextEditingValue(
      text: out,
      selection: TextSelection(
        baseOffset: at(newValue.selection.baseOffset),
        extentOffset: at(newValue.selection.extentOffset),
      ),
      composing: TextRange.empty,
    );
  }
}

/// What the amount field's text reads as: [shors], the amount a send of it
/// carries, or [refusal], why no send is made for it. One of the two is set.
class AmountReading {
  const AmountReading._({this.shors, this.refusal});

  final int? shors;
  final String? refusal;
}

/// The most a transaction carries, in shors: the consensus MoneyRange cap
/// (MAX_MONEY, a per-transaction ceiling), 20,000,000,000 SOQ.
const int maxAmountSat = 20000000000 * 100000000;

/// The amount field's [text] read to shors, in whole numbers only: the
/// digits before the separator count SOQ and the digits after it, eight at
/// most, count shors. This is the one place a send's amount comes from. The
/// shors it returns are handed to the wallet, its fee quote and the
/// transaction builder as they are, so the transaction carries the figure as
/// written.
///
/// A character other than an ASCII digit or separator is refused: a
/// separator or digit outside ASCII, a letter or a sign. Two separators are
/// refused: in 1,250.5 or 1.250,5 one of them
/// groups thousands, and reading either as the decimal point sends another
/// amount. One separator after one to three digits not starting with 0, with
/// exactly three digits after it, is refused too: 1,250 is 1.25 to a writer
/// who uses a decimal comma and 1250 to one who groups thousands with it.
/// More than eight digits after the separator are refused, zeros too: no
/// transaction carries a ninth decimal place. A figure of zero shors is
/// refused, an empty field among them, and so is one above [maxAmountSat].
AmountReading readAmount(String text) {
  AmountReading refuse(String why) => AmountReading._(refusal: why);
  if (RegExp('[^0-9.,]').hasMatch(text)) {
    return refuse(
        'Write the amount with the digits 0 to 9 and one point or comma');
  }
  if (RegExp('[.,]').allMatches(text).length > 1) {
    return refuse(
        'Write the amount with one decimal separator and no grouping');
  }
  final grouped =
      RegExp(r'^([1-9][0-9]{0,2})[.,]([0-9]{3})$').firstMatch(text);
  if (grouped != null) {
    final whole = grouped[1]!;
    final frac = grouped[2]!.replaceFirst(RegExp(r'0+$'), '');
    // 999.999 has no trailing zero to drop; a fourth digit makes it a
    // figure this rule passes.
    final decimal = frac.isEmpty
        ? whole
        : frac.length == 3
            ? '$whole.${frac}0'
            : '$whole.$frac';
    return refuse('Write the amount as $whole${grouped[2]} or as $decimal, '
        'without grouping');
  }
  // What is left is ASCII digits around one separator at most. A point and
  // a comma both read as the decimal point, so the reading does not rest on
  // the formatter having written the comma as one.
  final at = text.indexOf(RegExp('[.,]'));
  final whole =
      (at < 0 ? text : text.substring(0, at)).replaceFirst(RegExp('^0+'), '');
  final decimals = at < 0 ? '' : text.substring(at + 1);
  if (decimals.length > 8) {
    return refuse('Write the amount with no more than eight decimal places');
  }
  // The ceiling is held on the whole SOQ first, by the count of their
  // digits and then by their value, so no figure, however long, reaches a
  // parse or a multiplication that would overflow.
  const tooMuch = 'Amount exceeds maximum supply';
  const maxSoq = maxAmountSat ~/ 100000000;
  if (whole.length > '$maxSoq'.length) return refuse(tooMuch);
  final soq = int.parse('0$whole');
  if (soq > maxSoq) return refuse(tooMuch);
  final shors = soq * 100000000 + int.parse(decimals.padRight(8, '0'));
  if (shors > maxAmountSat) return refuse(tooMuch);
  if (shors == 0) return refuse('Enter an amount');
  return AmountReading._(shors: shors);
}

/// Why the amount field's [text] is not sent, or null when the send takes
/// it: the refusal [readAmount] gives.
String? amountRefusal(String text) => readAmount(text).refusal;

/// What the screen says of an amount under the least a send carries
/// ([TxBuilder.softDustSat]), in the network's [ticker].
String belowMinimumMessage(String ticker) =>
    'The smallest amount you can send is '
    '${formatShorsPlain(TxBuilder.softDustSat)} $ticker.';

/// A SOQ figure the wallet holds as a double, a balance or a fee, in shors,
/// rounded to the nearest. A send's amount never passes through it:
/// [readAmount] reads that from the field's text.
int toShors(double soq) => (soq * 100000000).round();

/// Whether [amountSat] plus [fee] is more than [balance], compared in whole
/// shors so a binary fraction (0.1 + 0.005 = 0.10500000000000001) never
/// refuses an amount that fits exactly.
bool exceedsBalance(int amountSat, double fee, double balance) =>
    amountSat + toShors(fee) > toShors(balance);

/// Whether [soq], a figure the wallet holds as a double, is more than [sat]
/// shors. A figure that is no finite number of shors, as an indexer could
/// answer, is not more than anything: it is no balance.
bool holdsMoreThan(double soq, int sat) {
  final shors = soq * 100000000;
  return shors.isFinite && shors.round() > sat;
}

/// [shors] as SOQ, exact to the shor, with trailing zeros past the fourth
/// decimal dropped. Nothing is rounded up, so the figure always fits.
String formatShors(int shors) {
  final whole = shors ~/ 100000000;
  var frac = (shors % 100000000).toString().padLeft(8, '0');
  while (frac.length > 4 && frac.endsWith('0')) {
    frac = frac.substring(0, frac.length - 1);
  }
  return '$whole.$frac';
}

/// [shors] as SOQ, exact to the shor, in the fewest digits: no trailing
/// zero and, on a whole figure, no point. The SENT screen's figure.
String formatShorsPlain(int shors) {
  final whole = shors ~/ 100000000;
  final frac = (shors % 100000000)
      .toString()
      .padLeft(8, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return frac.isEmpty ? '$whole' : '$whole.$frac';
}

/// [shors] as SOQ to [places] decimal places (at most eight), rounded up, so
/// a fee shown is never below the fee it stands for.
String formatShorsUp(int shors, int places) {
  var unit = 1;
  for (var i = places; i < 8; i++) {
    unit *= 10;
  }
  final up = (shors + unit - 1) ~/ unit * unit;
  final whole = up ~/ 100000000;
  if (places == 0) return '$whole';
  final frac = (up % 100000000).toString().padLeft(8, '0');
  return '$whole.${frac.substring(0, places)}';
}

/// What the screen says of an amount the wallet holds in more coins than one
/// transaction spends ([TxBuilder.maxTxLaneWeight]): [mostSat], the most one
/// send carries, in the network's [ticker].
String overOneSendMessage(int mostSat, String ticker) =>
    'This amount takes more of the payments this wallet received than one '
    'transaction can spend. The most you can send at once is '
    '${formatShors(mostSat)} $ticker.';

/// What the screen says of an amount more than the wallet's coins carry with
/// the fee in a transaction of any weight: [mostSat], the most one send
/// carries, in the network's [ticker].
String overCoinsMessage(int mostSat, String ticker) =>
    'Not enough for the amount plus the network fee. The most you can send '
    'at once is ${formatShors(mostSat)} $ticker.';

/// What the screen says when the most one send carries is under the least a
/// send carries ([TxBuilder.softDustSat]), in the network's [ticker]: no
/// figure, since any figure it named would be refused.
String tooSmallForOneSendMessage(String ticker) =>
    'The payments this wallet received are too small to send the smallest '
    'amount (${formatShorsPlain(TxBuilder.softDustSat)} $ticker) in one '
    'transaction.';

/// What the screen says when the wallet holds shors it cannot spend now (a
/// send's change before a block takes the send, a payment on its way in, or
/// a coin the wallet has not read yet) and the coins it can spend do not
/// cover the amount: no figure, and not that the wallet holds too little.
String notSpendableYetMessage() =>
    'Part of this balance cannot be spent yet, and the rest does not cover '
    'this amount and the network fee. A payment can be spent once the '
    'network confirms it. Try again in a few minutes.';

class _SendPilotScreenState extends ConsumerState<SendPilotScreen>
    with TickerProviderStateMixin, InstrumentFigureMixin {
  final _amountCtrl = TextEditingController();
  final _recipientCtrl = TextEditingController();
  final _amountFocus = FocusNode();

  int _phase = 0; // 0=input, 1=signing, 2=confirmed, 3=failed
  bool _inFlight = false; // SB-8: re-entrancy guard against double-tap Send

  late AnimationController _checkCtrl;
  late Animation<double> _checkAnim;

  String _txHash = '';
  String _errorMessage = '';

  /// The recipient the broadcast transaction carried, for the SENT screen's
  /// offer to save it. Set beside the amount, from the same checked string.
  String _sentTo = '';

  /// The shors the broadcast transaction carried, for the SENT screen's
  /// figure: what the wallet was handed, whatever the field holds by then.
  int _sentSat = 0;

  /// The fee rate the wallet fetched when this screen opened, in SOQ/kB.
  /// Null until it answers; the screen shows its standing figure meanwhile.
  double? _feePerKb;
  bool _feeLoading = true;

  /// The wallet's quote the last build drew, for the amount then in the
  /// field: the one a tap hands through. Null when it drew the standing
  /// figure.
  FeeQuote? _drawnQuote;

  @override
  void initState() {
    super.initState();
    initFigure();
    _checkCtrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 600));
    _checkAnim = CurvedAnimation(parent: _checkCtrl, curve: Curves.elasticOut);

    // Auto-select all text when amount field gains focus
    _amountFocus.addListener(() {
      if (_amountFocus.hasFocus && _amountCtrl.text.isNotEmpty) {
        _amountCtrl.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _amountCtrl.text.length,
        );
      }
    });

    Future.microtask(_fetchEstimatedFees);
    // A silent sweep when the screen opens so the figure reads as alive.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) fireFigure(-1, haptic: false);
    });
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _recipientCtrl.dispose();
    _amountFocus.dispose();
    _checkCtrl.dispose();
    disposeFigure();
    // A prompt still up as this screen goes may never answer: its guard
    // comes down here, as the lock screen's does.
    for (final guard in _promptGuards) {
      guard.release();
    }
    _promptGuards.clear();
    super.dispose();
  }

  /// The guards over this screen's pending prompts. A return past the grace
  /// locks the wallet with a prompt still up and the lock disposes this
  /// screen; a prompt that then never answers would hold its guard up for
  /// the rest of the process, and every later departure within the grace
  /// would read as the app's own UI. [dispose] releases them.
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

  // ── send logic ───────────────────────────────────────────────────────────

  /// Fetch the fee rate for a 6-block target, through the wallet, which
  /// keeps it: the send is then priced at this same rate.
  Future<void> _fetchEstimatedFees() async {
    double? rate;
    try {
      rate = await ref.read(walletProvider.notifier).refreshFeeRate();
    } catch (e) {
      debugPrint('FEE: no rate, the screen shows its standing figure: $e');
    }
    if (mounted) {
      setState(() {
        _feePerKb = rate;
        _feeLoading = false;
      });
    }
  }

  /// The wallet's quote for [amountSat] from the coins it holds, once this
  /// screen's rate request has answered; null before, or when the coins do
  /// not cover the send.
  FeeQuote? _quoteFor(int amountSat) => _feePerKb == null
      ? null
      : ref.read(walletProvider.notifier).quoteFee(amountSat: amountSat);

  /// The fee this send pays, in SOQ: [quote], which is also the most the
  /// transaction may pay. With no quote, the standing two-input figure, so
  /// the balance check still has a fee to count.
  double _feeFor(FeeQuote? quote) {
    if (quote != null) return quote.feeSoq;
    // The standing figure is the standard two-input, two-output transaction
    // as the builder prices it: at the rate fetched, or at the least rate
    // before one is.
    final rate = _feePerKb;
    final standingSat = rate == null
        ? TxBuilder.defaultMaxFeeSat
        : TxBuilder.feeSatFor(
            feeRateSatPerKb: (rate * 100000000).round(),
            inputCount: 2,
            outputCount: 2,
          );
    return standingSat / 100000000;
  }

  String _formatFee(double fee, String ticker) {
    final shors = toShors(fee);
    final places = shors >= 100000000 ? 2 : (shors >= 1000000 ? 4 : 6);
    return '${formatShorsUp(shors, places)} $ticker';
  }

  Future<void> _startSigning() async {
    // SB-8: reject a second tap while a send is already in flight.
    if (_inFlight) return;

    // ⛔ THE AMOUNT IS READ HERE, once, from the text on screen, to whole
    // shors. Every use below, the quote, the balance check and the send,
    // takes this number, and nothing reads the amount field again.
    final reading = readAmount(_amountCtrl.text);
    final amountSat = reading.shors;
    if (amountSat == null) {
      _showError(reading.refusal!);
      return;
    }
    final wallet = ref.read(walletProvider);
    // The least a send carries, refused here, before the credential. The
    // builder holds the same limit for any other caller.
    if (amountSat < TxBuilder.softDustSat) {
      _showError(belowMinimumMessage(wallet.network.ticker));
      return;
    }
    final recipient = _recipientCtrl.text.trim();

    // SB-8: claim the in-flight lock BEFORE the first await.
    setState(() => _inFlight = true);

    final addrError = TxBuilder.validateAddress(recipient, wallet.network);
    if (addrError != null) {
      setState(() => _inFlight = false);
      _showError(addrError);
      return;
    }
    // The fee comes out of the SAME balance, so "send everything" has to be
    // checked against amount + fee. Checking the amount alone let a send-max
    // through the gate, past the device credential, and into a builder
    // refusal — the worst place to learn you were a fee short. The figure
    // drawn in the anatomy above already used amount + fee; this is the same
    // rule, applied where it decides.
    if (wallet.balance <= 0) {
      setState(() => _inFlight = false);
      // Nothing confirmed, and something on its way in (the figure Home
      // shows is above nothing): the wallet holds a balance it cannot spend
      // yet, and is told that.
      _showError(holdsMoreThan(wallet.displayBalance, 0)
          ? notSpendableYetMessage()
          : 'Insufficient SOQ balance');
      return;
    }
    // ⛔ THE APPROVAL IS TAKEN HERE, before the credential: the quote the
    // last build drew, handed through unchanged. When the wallet now quotes
    // this amount otherwise (a rate or a coin that landed since the draw),
    // the tap is refused and the screen draws the new figure; the next tap
    // approves that one. Nothing that lands during the prompt can change
    // what the transaction may pay. No quote, no send.
    if (_feeLoading) {
      setState(() => _inFlight = false);
      _showError('Estimating the network fee. Try again in a moment.');
      return;
    }
    final quote = _drawnQuote;
    if (!_sameQuote(quote, _quoteFor(amountSat))) {
      setState(() => _inFlight = false);
      _showError('The network fee changed. Check the new fee and tap Send '
          'again.');
      return;
    }
    final fee = _feeFor(quote);
    // ⛔ ONE TRANSACTION, AND NO HEAVIER THAN IT MAY BE. The wallet quotes no
    // send that takes more coins than one transaction spends, and the
    // builder refuses one. Said here, before the credential, with the most
    // one send carries. The amount typed is never lowered to it: the person
    // types the figure they choose, and the next tap quotes that. A most
    // under the least a send carries is not named; an amount above what the
    // coins carry at any weight is not enough, not too many coins.
    final ceiling = quote == null
        ? ref.read(walletProvider.notifier).sendCeiling()
        : null;
    if (quote == null) {
      // ⛔ THE MOST IS NAMED HERE ON THE CONDITION OF THE BRANCH BELOW: only
      // when the next tap takes it as an amount. Over coins the balance
      // figure no longer counts, the most one send carries is more than the
      // balance covers, and the branch below answers with a figure it does
      // cover, or with none.
      if (ceiling != null &&
          ceiling.heldToWeight &&
          amountSat > ceiling.mostSat &&
          (ceiling.mostSat < TxBuilder.softDustSat ||
              _nextTapTakes(ceiling.mostSat, wallet.balance))) {
        setState(() => _inFlight = false);
        final ticker = wallet.network.ticker;
        _showError(ceiling.mostSat < TxBuilder.softDustSat
            ? tooSmallForOneSendMessage(ticker)
            : amountSat <= ceiling.mostAtAnyWeightSat
                ? overOneSendMessage(ceiling.mostSat, ticker)
                : overCoinsMessage(ceiling.mostSat, ticker));
        return;
      }
    }
    if (quote == null || exceedsBalance(amountSat, fee, wallet.balance)) {
      setState(() => _inFlight = false);
      final balanceMost = toShors(wallet.balance) - toShors(fee);
      // With no quote, the most is what the coins carry in one send, read
      // with the inputs it takes: the largest amount the next tap quotes.
      // [fee] is then the standing two-input figure, and the balance less
      // it can be an amount no quote covers.
      final coinMost = ceiling?.mostSat;
      // ⛔ WITH NO QUOTE, A FIGURE IS NAMED HERE ONLY WHEN THE NEXT TAP
      // TAKES IT AS AN AMOUNT. What the coins carry is more than the balance
      // covers when the tracker holds a coin the balance figure no longer
      // counts: the balance less the standing fee is then tried, and named
      // on the same condition. The balance less the fee is named without it
      // for an amount its quote covers and the balance does not, or when
      // the wallet reads no most.
      final int? named = coinMost == null
          ? (balanceMost >= TxBuilder.softDustSat ? balanceMost : null)
          : _nextTapTakes(coinMost, wallet.balance)
              ? coinMost
              : _nextTapTakes(balanceMost, wallet.balance)
                  ? balanceMost
                  : null;
      // With no figure to name, the least a send carries, quoted with the
      // inputs it takes, may still fit: the wallet is then not said to hold
      // too little or to miss the fee.
      final leastFits = named == null &&
          _nextTapTakes(TxBuilder.softDustSat, wallet.balance);
      // The wallet holds the balance with what the mempool moves counted,
      // the figure Home shows: after a send, the change, since the balance
      // alone still counts the coins the send spent. Above what the
      // spendable coins hold, it counts shors no send can take yet (a send's
      // change, a payment on its way in, a coin not read yet), and the
      // wallet is not said to miss the fee or to hold too little.
      final notSpendableYet = ceiling != null &&
          holdsMoreThan(wallet.displayBalance, ceiling.heldSat);
      _showError(named != null
          ? 'Not enough for the amount plus the network fee. '
              'The most you can send is ${formatShors(named)} '
              '${wallet.network.ticker}.'
          : leastFits
              ? 'Not enough for the amount plus the network fee. '
                  'A smaller amount may fit.'
          : notSpendableYet
              ? notSpendableYetMessage()
          : (coinMost ?? balanceMost) > 0
              ? 'The wallet holds too little to send the smallest amount '
                  '(${formatShorsPlain(TxBuilder.softDustSat)} '
                  '${wallet.network.ticker}) and the network fee.'
              : 'Not enough to cover the network fee.');
      return;
    }
    // No chain tip yet (the network has not answered since boot): a cached
    // balance is not a spendable one. Refuse here, before the device
    // credential and before any key is derived.
    if (wallet.blockHeight == 0) {
      setState(() => _inFlight = false);
      _showError('Waiting for the network');
      return;
    }

    // SB-5: a send moves funds — ALWAYS require the device credential first.
    // The prompt is the app's own system UI: the pause it may cause on
    // Android must not lock the wallet under it.
    final authService = ref.read(authServiceProvider);
    final authenticated =
        await _underPrompt(authService.authenticateWithBiometrics);
    // The platform keeps the prompt pending while the app is away, and a
    // return past the grace locks the wallet under it; the lock routes to
    // the lock screen, which disposes this one. An answer that comes after
    // the lock sends nothing.
    if (!mounted) {
      _inFlight = false;
      return;
    }
    if (ref.read(authProvider).asData?.value != AuthStatus.authenticated) {
      setState(() => _inFlight = false);
      return;
    }
    if (!authenticated) {
      setState(() => _inFlight = false);
      _showError('Authentication required');
      return;
    }

    // Show signing phase AFTER auth succeeds + fire the signing wavefront.
    setState(() {
      _phase = 1;
      _errorMessage = '';
    });
    HapticFeedback.mediumImpact();
    figureDir = 1; // sign = sweep OUT
    pulse.repeat();

    // CRITICAL: await so the build cycle runs between phase transitions.
    await _broadcastTransaction(recipient, amountSat, quote);
  }

  /// Whether the next tap takes [amountSat] as an amount: it is no less
  /// than the least a send carries, the wallet quotes it, and the balance
  /// figure covers it with the quote's fee. The tap's other checks, a chain
  /// tip and the credential, are not read here.
  bool _nextTapTakes(int amountSat, double balance) {
    if (amountSat < TxBuilder.softDustSat) return false;
    final quote = _quoteFor(amountSat);
    return quote != null &&
        !exceedsBalance(amountSat, _feeFor(quote), balance);
  }

  /// Whether [a] and [b] hold the send to the same amount, rate and fee.
  static bool _sameQuote(FeeQuote? a, FeeQuote? b) =>
      identical(a, b) ||
      (a != null &&
          b != null &&
          a.amountSat == b.amountSat &&
          a.feePerKb == b.feePerKb &&
          a.feeSat == b.feeSat);

  Future<void> _broadcastTransaction(
      String recipient, int amountSat, FeeQuote quote) async {
    // Pause session timeout during signing (Halborn FIND-021).
    final session = ref.read(sessionProvider.notifier);
    session.pauseForTransaction();

    try {
      final txid = await ref.read(walletProvider.notifier).sendTransaction(
            toAddress: recipient,
            amountSat: amountSat,
            feePerKb: quote.feePerKb,
            maxFeeSat: quote.feeSat,
          );

      if (!mounted) return;
      _txHash = txid;
      _sentTo = recipient;
      _sentSat = amountSat;
      pulse.stop();
      setState(() => _phase = 2);
      HapticFeedback.heavyImpact();
      _checkCtrl.forward();
    } catch (e) {
      if (!mounted) return;
      debugPrint('SEND[ERROR] $e');
      // A2-07: Sanitize error — never expose raw exception text.
      final raw = e.toString();
      final String msg;
      if (e is BroadcastReplyLostException) {
        // The bytes may be on the network, whatever the code (a 429 too):
        // the record of them stays, and the next send, whatever it is,
        // settles it first.
        msg = 'The send may have gone through. The wallet checks it before '
            'any other send, and a retry sends the same transaction.';
      } else if (raw.contains('RpcException(-22)')) {
        msg = 'Transaction rejected — invalid format or inputs already spent';
      } else if (raw.contains('RpcException(-26)')) {
        msg = 'Transaction rejected by mempool — fee too low or policy violation';
      } else if (raw.contains('RpcException(-25)') ||
          raw.contains('RpcException(-5)')) {
        // -5: a coin's parent transaction is not found, as for a coin
        // already spent (the builder fetches each parent before signing).
        msg = 'Transaction missing inputs — UTXOs may have been spent';
      } else if (raw.contains('RpcException(-429)') ||
          raw.contains('RpcException(429)')) {
        // The route refused the request past its limit, before the node
        // saw it: -429 from its Worker, 429 from a refusal with no JSON.
        msg = 'Too many requests to the server from this network address. '
            'Nothing was sent. Wait a minute and try again.';
      } else if (raw.contains('FeeAboveQuote')) {
        msg = 'The network fee would be above the figure shown. '
            'Check the fee and try again.';
      } else if (raw.contains('AmountBelowMinimum')) {
        msg = belowMinimumMessage(ref.read(walletProvider).network.ticker);
      } else if (raw.contains('InputValueMismatch')) {
        msg = 'A coin\'s value from the server does not match the chain. '
            'Nothing was sent.';
      } else if (raw.contains('InsufficientFunds')) {
        msg = raw.replaceFirst(RegExp(r'.*InsufficientFunds.*?: '), '');
      } else if (raw.contains('BroadcastUnsettled')) {
        // The refresh rules the earlier send out at this depth
        // (WalletNotifier.ruledOutDepth).
        msg = 'The send you tried before is neither confirmed nor ruled out '
            'yet, and no new send goes out until it is. Check Activity. '
            'If another transaction spends its coins, the earlier send is '
            'ruled out once that one is ${WalletNotifier.ruledOutDepth} '
            'blocks deep, about five hours. If the network refused the send '
            'and its coins stay unspent, the wallet cannot rule it out. '
            'Wiping the wallet in Settings and restoring it from its '
            'recovery phrase clears it.';
      } else if (raw.contains('SendJournal') && raw.contains('decoded')) {
        // Only a restore, which deletes the record, clears one that does
        // not decode; trying again meets the same record.
        msg = 'The record of your last send could not be read, so the '
            'wallet cannot tell whether it went through, and no send goes '
            'out. Check Activity. Restoring the wallet from its recovery '
            'phrase clears the record.';
      } else if (raw.contains('SendJournal')) {
        msg = 'The record of your sends could not be read or kept. '
            'Try again.';
      } else if (raw.contains('EarlierSendSettled')) {
        msg = 'The send you tried before went through. This one was not '
            'made; check Activity.';
      } else if (raw.contains('TooManyInputs')) {
        // The coins changed between the quote and the send: the screen
        // refuses this before the credential when it can see it.
        msg = 'This amount takes more of the payments this wallet received '
            'than one transaction can spend. Nothing was sent. Send a '
            'smaller amount.';
      } else if (raw.contains('Network error') ||
          raw.contains('TimeoutException')) {
        msg = 'Network error — check your connection and try again';
      } else {
        msg = 'Transaction failed. Please try again.';
      }
      pulse.stop();
      pulse.reset();
      setState(() {
        _phase = 3; // Error phase — stays until user dismisses
        _errorMessage = msg;
      });
      HapticFeedback.heavyImpact();
    } finally {
      // ALWAYS resume timeout — even on failure (Halborn FIND-021).
      session.resumeAfterTransaction();
      // SB-8: release the re-entrancy lock once the send has fully resolved.
      _inFlight = false;
    }
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message,
          style: const TextStyle(fontSize: 13)),
      backgroundColor: Instrument.void2,
      behavior: SnackBarBehavior.floating,
    ));
  }

  // ── surface ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Instrument.void0,
      body: SafeArea(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 300),
          child: _phase == 0
              ? _input()
              : _phase == 1
                  ? _signing()
                  : _phase == 2
                      ? _confirmed()
                      : _failed(),
        ),
      ),
    );
  }

  // ── Phase 0: input ──
  Widget _input() {
    final wallet = ref.watch(walletProvider);
    final ticker = wallet.network.ticker;
    final balance = wallet.balance;

    // ── the transaction, live, for the anatomy figure ──
    final amountSat = readAmount(_amountCtrl.text).shors ?? 0;
    final quote = _quoteFor(amountSat);
    _drawnQuote = quote;
    final fee = _feeFor(quote);
    final overspend = amountSat > 0 && exceedsBalance(amountSat, fee, balance);
    // The rails are drawn to two decimals, from the shors.
    final amount = amountSat / 100000000;
    final change = (balance - amount - fee).clamp(0.0, double.infinity);
    // Hidden balances stay hidden here too: the spendable rail is the
    // holdings, and the change rail is the holdings less this send. The
    // amount being entered and the fee are the owner's own figures.
    final masked = ref.watch(hideBalancesProvider);

    // Until this install has seen Mainnet answer, the chain reads no height
    // and the balance is 0: say so in place rather than leave a silent
    // refusal. Once it has seen Mainnet answer, no height is an outage.
    final noHeight =
        wallet.network == SoqNetwork.mainnet && wallet.blockHeight == 0;
    final seenLive = ref.watch(mainnetSeenLiveProvider);
    final waitingForMainnet = noHeight && !seenLive;
    final reconnecting = noHeight && seenLive;

    return SingleChildScrollView(
      key: const ValueKey('input'),
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Column(
        children: [
          _topBar('SEND'),
          // ── hero: the TRANSACTION ANATOMY — this send, drawn live.
          // Input rail = your balance; the diamond = the ML-DSA-44 signature;
          // the three rails = recipient/change/fee in real proportion.
          RepaintBoundary(
            child: AnimatedBuilder(
              animation: figureListenable,
              builder: (_, _) => SizedBox(
                height: 150,
                width: double.infinity,
                child: CustomPaint(
                  painter: TxAnatomyPainter(
                    breath: breath.value,
                    pulse: pulseValue,
                    dir: figureDir,
                    accent: Instrument.signal,
                    balanceValue:
                        masked ? maskedAmount : balance.toStringAsFixed(2),
                    balanceSub: '$ticker · SPENDABLE',
                    toValue:
                        amount > 0 ? amount.toStringAsFixed(2) : '—',
                    toSub: overspend ? 'EXCEEDS BALANCE' : 'RECIPIENT',
                    changeValue: amount > 0 && !overspend
                        ? (masked ? maskedAmount : change.toStringAsFixed(2))
                        : '—',
                    feeValue:
                        _feeLoading ? '…' : '~${formatShorsUp(toShors(fee), 4)}',
                    feeSub: 'FEE',
                    sigLabel: 'ML-DSA-44 · 2,420 B',
                    overspend: overspend,
                    hasAmount: amount > 0,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 22),
          // ── amount readout (tap to focus) ──
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _amountFocus.requestFocus(),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(_amountCtrl.text.isEmpty ? '0' : _amountCtrl.text,
                    style: const TextStyle(
                        color: Instrument.readout,
                        fontSize: 56,
                        fontWeight: FontWeight.w300,
                        letterSpacing: -1.5,
                        height: 1.0)),
                const SizedBox(width: 9),
                Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: Text(ticker,
                      style: TextStyle(
                          color: Instrument.signal.withValues(alpha: 0.9),
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 2.0)),
                ),
              ],
            ),
          ),
          _amountFiatLine(),
          const SizedBox(height: 18),
          // ── amount input ──
          _inputField(
            controller: _amountCtrl,
            focusNode: _amountFocus,
            hint: 'Enter amount',
            suffix: ticker,
            keyboard: const TextInputType.numberWithOptions(decimal: true),
            // ⛔ The decimal keyboard's separator key is a comma in the
            // regions that write decimals with one, and a pasted figure may
            // carry either. A comma IS the decimal point here: dropping it,
            // as the old digits-and-point filter did, turned "12,5" into 125
            // and sent ten times the amount typed.
            formatters: const [DecimalSeparatorFormatter()],
            onChanged: (value) {
              if (value.length > 1 &&
                  value.startsWith('0') &&
                  !value.startsWith('0.')) {
                final cleaned = value.replaceFirst(RegExp(r'^0+'), '');
                _amountCtrl.text = cleaned.isEmpty ? '' : cleaned;
                _amountCtrl.selection =
                    TextSelection.collapsed(offset: _amountCtrl.text.length);
              }
              setState(() {});
            },
          ),
          const SizedBox(height: 8),
          // ── recipient address ──
          _inputField(
            controller: _recipientCtrl,
            hint: '${wallet.network.addressPrefix}… address',
            formatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z0-9]'))
            ],
            // A saved address, or the camera. No scanner on the web, where
            // the decoder would be fetched from a content network.
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _bookButton(),
                if (!kIsWeb) _scanButton(),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _feeLine(ticker, fee),
          if (waitingForMainnet || reconnecting) ...[
            const SizedBox(height: 14),
            Text(
              waitingForMainnet
                  ? 'Sending needs the network. Until it answers, the '
                      'balance shown is the last one this wallet read.'
                  : 'Waiting for the network. Sending resumes when it answers.',
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Instrument.faint, fontSize: 11, height: 1.5),
            ),
          ],
          const SizedBox(height: 22),
          InstrumentButton(
            label: 'Send $ticker',
            icon: Icons.north_east_rounded,
            primary: true,
            onTap: _inFlight ? () {} : _startSigning,
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  // Both halves scale down on a narrow phone or a large system text size.
  Widget _feeLine(String ticker, double fee) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                  _feeLoading
                      ? 'ESTIMATING FEE…'
                      : 'FEE ~${_formatFee(fee, ticker)}',
                  style: TextStyle(
                      color: Instrument.faint,
                      fontSize: 10.5,
                      fontFamily: kMono,
                      letterSpacing: 1.0)),
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.verified_outlined,
                      size: 11, color: Instrument.signalDim),
                  const SizedBox(width: 5),
                  Text('QUANTUM-SAFE', style: Instrument.eyebrow(size: 10.5)),
                ],
              ),
            ),
          ),
        ],
      );

  // ── Phase 1: signing (the butterfly fires) ──
  Widget _signing() => Center(
        key: const ValueKey('signing'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            RepaintBoundary(
              child: AnimatedBuilder(
                animation: figureListenable,
                builder: (_, _) => SizedBox(
                  height: 188,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: NttButterflyPainter(
                      breath: breath.value,
                      pulse: pulseValue,
                      dir: figureDir,
                      accent: Instrument.signal,
                      accentDim: Instrument.signalDim,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 26),
            Text('QUANTUM-SIGNING',
                style: Instrument.eyebrow(size: 14)),
            const SizedBox(height: 10),
            const Text('ML-DSA-44',
                style: TextStyle(
                    color: Instrument.label,
                    fontSize: 11,
                    fontFamily: kMono,
                    letterSpacing: 2.0)),
            const SizedBox(height: 30),
            Text('DO NOT CLOSE THE APP',
                style: Instrument.eyebrow(
                    size: 9.5, color: Instrument.label)),
          ],
        ),
      );

  // ── Phase 2: confirmed ──
  Widget _confirmed() {
    final wallet = ref.read(walletProvider);

    return Center(
      key: const ValueKey('confirmed'),
      child: AnimatedBuilder(
        animation: _checkAnim,
        builder: (context, _) => Transform.scale(
          scale: _checkAnim.value.clamp(0.0, 1.0),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 66,
                  height: 66,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Instrument.signal.withValues(alpha: 0.10),
                    border: Border.all(
                        color: Instrument.signal.withValues(alpha: 0.5),
                        width: 1),
                  ),
                  child: const Icon(Icons.check_rounded,
                      color: Instrument.signal, size: 30),
                ),
                const SizedBox(height: 20),
                Text('SENT',
                    style: Instrument.eyebrow(size: 14)),
                const SizedBox(height: 12),
                Text('${formatShorsPlain(_sentSat)} ${wallet.network.ticker}',
                    style: const TextStyle(
                        color: Instrument.readout,
                        fontSize: 30,
                        fontWeight: FontWeight.w300)),
                const SizedBox(height: 8),
                Text('ON-CHAIN · L1',
                    style: Instrument.eyebrow(size: 10.5)),
                const SizedBox(height: 18),
                GestureDetector(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: _txHash));
                    HapticFeedback.selectionClick();
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text('Hash copied',
                          style: TextStyle(fontSize: 12)),
                      backgroundColor: Instrument.void2,
                      behavior: SnackBarBehavior.floating,
                    ));
                  },
                  child: Text(
                      '${_txHash.substring(0, _txHash.length.clamp(0, 16))}…',
                      style: TextStyle(
                          color: Instrument.faint,
                          fontSize: 11.5,
                          fontFamily: kMono,
                          letterSpacing: 0.4)),
                ),
                _saveRecipientChip(),
                const SizedBox(height: 30),
                SizedBox(
                  width: 180,
                  child: InstrumentButton(
                    label: 'Done',
                    icon: Icons.check_rounded,
                    primary: false,
                    onTap: () => context.go('/'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── Phase 3: failed ──
  Widget _failed() => Center(
        key: const ValueKey('failed'),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 66,
                height: 66,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFD96A6A).withValues(alpha: 0.1),
                  border: Border.all(
                      color: const Color(0xFFD96A6A).withValues(alpha: 0.4),
                      width: 1),
                ),
                child: const Icon(Icons.close_rounded,
                    color: Color(0xFFD96A6A), size: 30),
              ),
              const SizedBox(height: 20),
              Text('TRANSACTION FAILED',
                  style: Instrument.eyebrow(size: 13)),
              const SizedBox(height: 14),
              Text(_errorMessage,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: Instrument.label, fontSize: 13, height: 1.4)),
              const SizedBox(height: 28),
              InstrumentButton(
                label: 'Try again',
                icon: Icons.refresh_rounded,
                primary: true,
                onTap: () => setState(() {
                  _phase = 0;
                  _errorMessage = '';
                }),
              ),
              const SizedBox(height: 10),
              TextButton(
                onPressed: () => context.go('/'),
                child: const Text('BACK TO WALLET',
                    style: TextStyle(
                        color: Instrument.faint,
                        fontSize: 11,
                        fontFamily: kMono,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 11 * 0.1)),
              ),
            ],
          ),
        ),
      );

  // ── the address book and the scanner ──

  /// The address book icon in the recipient field: a saved address on this
  /// network lands in the field as if typed. Like the camera's, it goes
  /// through the same checks at Send: the field is the one place a
  /// recipient comes from.
  Widget _bookButton() => IconButton(
        key: const Key('send-book'),
        tooltip: 'Pick a saved address',
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
        icon: const Icon(Icons.contacts_outlined,
            size: 18, color: Instrument.label),
        onPressed: _inFlight ? null : _pickRecipient,
      );

  Future<void> _pickRecipient() async {
    final address = await showAddressBookPicker(
        context, ref.read(walletProvider).network);
    if (!mounted || address == null) return;
    _setRecipient(address);
  }

  /// The scan icon in the recipient field.
  Widget _scanButton() => IconButton(
        key: const Key('send-scan'),
        tooltip: 'Scan a QR code',
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
        icon: const Icon(Icons.qr_code_scanner_rounded,
            size: 18, color: Instrument.label),
        onPressed: _inFlight ? null : _scanRecipient,
      );

  Future<void> _scanRecipient() async {
    final scan = ref.read(scanAddressProvider);
    final address = await scan(context, ref.read(walletProvider).network);
    if (!mounted || address == null) return;
    _setRecipient(address);
  }

  void _setRecipient(String address) {
    setState(() {
      _recipientCtrl.text = address;
      _recipientCtrl.selection =
          TextSelection.collapsed(offset: address.length);
    });
    HapticFeedback.selectionClick();
  }

  /// Offered on the SENT screen for a recipient the book does not hold yet.
  /// The address is the one the transaction carried.
  Widget _saveRecipientChip() {
    final book = ref.watch(addressBookProvider);
    if (!book.loaded || _sentTo.isEmpty || book.byAddress(_sentTo) != null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: InstrumentActionChip(
        key: const Key('send-save-recipient'),
        label: 'Save address',
        icon: Icons.bookmark_add_outlined,
        onTap: () async {
          final entry =
              await showAddressEntryDialog(context, initialAddress: _sentTo);
          if (!mounted || entry == null) return;
          _showError('${entry.name} saved');
        },
      ),
    );
  }

  // ── shared bits ──
  Widget _topBar(String title) => Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 2),
        child: Row(
          children: [
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: const Icon(Icons.arrow_back_rounded,
                  color: Instrument.label, size: 20),
              onPressed: () => context.go('/'),
            ),
            const SizedBox(width: 12),
            Text(title,
                style: Instrument.eyebrow(size: 11)),
          ],
        ),
      );

  /// What the amount being typed is worth. Mainnet only and only with the
  /// line switched on; the slot is reserved so the figure arriving does not
  /// shove the input, the address field and the Send button down mid-typing.
  Widget _amountFiatLine() {
    final network = ref.watch(walletProvider.select((w) => w.network));
    final show = ref.watch(displayPrefsProvider.select((p) => p.showFiat));
    if (network != SoqNetwork.mainnet || !show) return const SizedBox.shrink();

    final amount = (readAmount(_amountCtrl.text).shors ?? 0) / 100000000;
    final currency = ref.watch(fiatCurrencyProvider);
    final price = ref.watch(livePriceProvider);
    final value = price?.valueOf(amount);
    // The source and the age ride with the figure, as on Home: this screen
    // has no other provenance label. The slot holds both lines.
    return SizedBox(
      // Two lines: the figure, and the source at no less than
      // kMinAttributionSize.
      height: 36,
      child: Center(
        child: (value == null || amount <= 0)
            ? const SizedBox.shrink()
            : InstrumentFiat(
                value: fmtMoney(value, currency),
                source: price?.attribution,
                age: price?.ageAt(DateTime.now()),
                size: 12,
              ),
      ),
    );
  }

  Widget _inputField({
    required TextEditingController controller,
    FocusNode? focusNode,
    required String hint,
    String? suffix,
    TextInputType? keyboard,
    List<TextInputFormatter>? formatters,
    ValueChanged<String>? onChanged,
    Widget? trailing,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: Instrument.void2,
        borderRadius: BorderRadius.zero,
        border:
            Border.all(color: Instrument.line.withValues(alpha: 0.45), width: 1),
      ),
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        keyboardType: keyboard,
        inputFormatters: formatters,
        onChanged: onChanged ?? (_) => setState(() {}),
        cursorColor: Instrument.signal,
        style: const TextStyle(
            color: Instrument.readout, fontSize: 14, fontFamily: kMono),
        decoration: InputDecoration(
          border: InputBorder.none,
          hintText: hint,
          hintStyle: TextStyle(color: Instrument.faint, fontSize: 13),
          suffixText: suffix,
          suffixStyle: TextStyle(
              color: Instrument.label, fontSize: 11, fontFamily: kMono),
          suffixIcon: trailing,
          suffixIconConstraints:
              const BoxConstraints(minWidth: 40, minHeight: 40),
        ),
      ),
    );
  }
}
