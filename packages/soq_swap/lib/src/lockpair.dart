/// The two lock heights of a swap held against each other in time
/// (lockpair/lockpair.go:4-38). The initiator funds lock I on chain I and
/// the participant funds lock R on chain R; [checkLockPair] refuses a pair
/// in which lock R does not end early enough before lock I for the
/// participant to claim lock I once the secret shows.
library;

import 'dart:convert' show jsonEncode;
import 'dart:math' show max;

/// A chain the rules table may hold (lockpair.Chain,
/// lockpair/lockpair.go:47-56). An extension type over the chain's name, so
/// a name the table does not hold, such as `LockChain('ethereum')` or
/// `LockChain('')`, is a value [checkLockPair] refuses.
extension type const LockChain(String name) implements String {
  /// lockpair.Soqucoin.
  static const LockChain soqucoin = LockChain('soqucoin');

  /// lockpair.Bitcoin.
  static const LockChain bitcoin = LockChain('bitcoin');

  /// lockpair.Litecoin.
  static const LockChain litecoin = LockChain('litecoin');

  /// lockpair.Dogecoin.
  static const LockChain dogecoin = LockChain('dogecoin');
}

/// The time the participant allows itself to see the secret and broadcast
/// its claim (lockpair.React, lockpair/lockpair.go:63-65). Not settable.
const Duration lockPairReact = Duration(hours: 1);

/// The bound of every lock height, tip, depth and inclusion [checkLockPair]
/// takes: each is below 2^32 (lockpair.limit, lockpair/lockpair.go:121-124).
/// Held below it, no product of the check leaves a 64-bit int.
const int lockPairLimit = 1 << 32;

/// A refusal of [checkLockPair] (lockpair.ErrPair,
/// lockpair/lockpair.go:58-61): a pair that breaks the rule, or a lock the
/// check cannot read, as an unknown chain, a value out of range, a depth or
/// an inclusion below the floor, or a tip read at no time or after now.
/// [message] is the detail; [toString] puts the text of ErrPair before it,
/// as Go's `%w: detail` does.
final class LockPairException implements Exception {
  const LockPairException(this.message);

  /// The detail of the refusal.
  final String message;

  @override
  String toString() =>
      'LockPairException: lockpair: the participant\'s lock does not end '
      'early enough before the initiator\'s: $message';
}

/// One contract of a swap as a party read it (lockpair.Lock,
/// lockpair/lockpair.go:126-151).
final class SwapLock {
  const SwapLock({
    required this.chain,
    required this.lockHeight,
    required this.tip,
    this.readAt,
    this.depth = 0,
    this.inclusion = 0,
  });

  /// The chain the contract lies on.
  final LockChain chain;

  /// The height from which the funder's refund is valid.
  final int lockHeight;

  /// The chain's tip when the lock was read.
  final int tip;

  /// When [tip] was read. [checkLockPair] reads it on the initiator's lock
  /// only; a participant's tip read earlier only makes the check stricter.
  /// null is Go's zero time: never set, and refused. A [DateTime] holds no
  /// monotonic reading, so a wall clock set back between this read and the
  /// check shortens the elapsed time the check counts.
  final DateTime? readAt;

  /// The confirmations the participant's claim of the initiator's lock is
  /// to lie below its lock height: the depth of the terms on Soqucoin, the
  /// other chain's own depth elsewhere. Read on the initiator's lock only.
  /// Zero selects the chain's floor, 30 on Soqucoin, where terms with a
  /// zero depth wait 288 confirmations with no value lines: resolve the
  /// terms' depth before passing it.
  final int depth;

  /// The blocks allowed for a spend to get into a block on the lock's
  /// chain: on the initiator's lock, the inclusion the participant will
  /// claim with; on the participant's, the blocks its refund or a claim
  /// takes once its lock height is reached. Zero selects the chain's floor.
  final int inclusion;

  /// This lock with the given fields replaced. [readAt] cannot be cleared
  /// here: build a new [SwapLock] for a lock with no read time.
  SwapLock copyWith({
    LockChain? chain,
    int? lockHeight,
    int? tip,
    DateTime? readAt,
    int? depth,
    int? inclusion,
  }) => SwapLock(
    chain: chain ?? this.chain,
    lockHeight: lockHeight ?? this.lockHeight,
    tip: tip ?? this.tip,
    readAt: readAt ?? this.readAt,
    depth: depth ?? this.depth,
    inclusion: inclusion ?? this.inclusion,
  );

  @override
  bool operator ==(Object other) =>
      other is SwapLock &&
      other.chain == chain &&
      other.lockHeight == lockHeight &&
      other.tip == tip &&
      other.readAt == readAt &&
      other.depth == depth &&
      other.inclusion == inclusion;

  @override
  int get hashCode =>
      Object.hash(chain, lockHeight, tip, readAt, depth, inclusion);

  @override
  String toString() =>
      'SwapLock($chain, lock height $lockHeight, tip $tip, read at $readAt, '
      'depth $depth, inclusion $inclusion)';
}

/// A factor numerator/denominator (lockpair.ratio,
/// lockpair/lockpair.go:67-68).
final class _Ratio {
  const _Ratio(this.numerator, this.denominator);

  final int numerator;
  final int denominator;
}

/// The figures of one chain (lockpair.rule, lockpair/lockpair.go:70-80).
final class _Rule {
  const _Rule({
    required this.spacing,
    required this.fast,
    required this.slow,
    required this.depth,
    required this.inclusion,
  });

  /// The target block interval in seconds.
  final int spacing;

  /// How much faster than its target the chain may run while a swap is
  /// open.
  final _Ratio fast;

  /// How much slower than its target the chain may run while a swap is
  /// open.
  final _Ratio slow;

  /// The floor of a claim's depth.
  final int depth;

  /// The floor of the blocks allowed for a spend to get into a block.
  final int inclusion;
}

/// The table of lockpair/lockpair.go:82-105: each chain's target spacing,
/// read from its main network's parameters and used for its test networks
/// and regtest too, its fast and slow allowances, and its depth and
/// inclusion floors.
const Map<LockChain, _Rule> _rules = {
  LockChain.soqucoin: _Rule(
    spacing: 60,
    fast: _Ratio(3, 2),
    slow: _Ratio(3, 2),
    depth: 30,
    inclusion: 10,
  ),
  LockChain.bitcoin: _Rule(
    spacing: 600,
    fast: _Ratio(3, 2),
    slow: _Ratio(3, 2),
    depth: 6,
    inclusion: 3,
  ),
  LockChain.litecoin: _Rule(
    spacing: 150,
    fast: _Ratio(5, 4),
    slow: _Ratio(3, 2),
    depth: 12,
    inclusion: 6,
  ),
  LockChain.dogecoin: _Rule(
    spacing: 60,
    fast: _Ratio(5, 4),
    slow: _Ratio(3, 2),
    depth: 60,
    inclusion: 10,
  ),
};

/// Go's math.MaxInt64.
const int _maxInt64 = 0x7fffffffffffffff;

/// The microseconds since the epoch of Go's zero time, 1 January of year 1
/// UTC, which time.Time.IsZero reports for any location.
const int _zeroTimeMicroseconds = -62135596800000000;

/// The largest elapsed time Go's Time.Sub gives, 2^63 - 1 nanoseconds, in
/// whole microseconds; a longer time saturates to it.
const int _maxDurationMicroseconds = 9223372036854775;

/// The elapsed seconds of a saturated Time.Sub: 9,223,372,036 whole seconds
/// and a part of one.
const int _maxElapsedSeconds = 9223372037;

/// The chain's inclusion floor (lockpair.MinInclusion,
/// lockpair/lockpair.go:107-119): the fewest blocks [checkLockPair] takes as
/// a spend's allowance to get into a block, 10 on Soqucoin, 3 on Bitcoin, 6
/// on Litecoin and 10 on Dogecoin. For a chain the table does not hold no
/// allowance is enough: 0x7fffffffffffffff.
int minInclusion(LockChain chain) => _rules[chain]?.inclusion ?? _maxInt64;

/// [v], or [floor] when [v] is zero; a value below the floor or out of range
/// is refused (lockpair.figure, lockpair/lockpair.go:153-163).
int _figure(String name, int v, int floor) {
  if (v == 0) return floor;
  if (v < floor || v >= lockPairLimit) {
    throw LockPairException('$name $v, want $floor or more and below 2^32');
  }
  return v;
}

/// Refuses a lock height or a tip out of range (lockpair.heights,
/// lockpair/lockpair.go:165-171).
void _heights(String who, SwapLock l) {
  if (l.lockHeight < 0 ||
      l.lockHeight >= lockPairLimit ||
      l.tip < 0 ||
      l.tip >= lockPairLimit) {
    throw LockPairException(
      'the $who\'s lock height ${l.lockHeight} or tip ${l.tip} is out of '
      'range',
    );
  }
}

/// The whole seconds from [readAt] to [now], a part of a second counted as a
/// whole one, as Go's `now.Sub(readAt)` gives them
/// (lockpair/lockpair.go:206-212). [readAt] is at or before [now]. Go's Sub
/// saturates at 2^63 - 1 nanoseconds; a difference of microseconds past
/// that, or one that wraps a 64-bit int, gives the saturated count.
int _elapsedSeconds(DateTime readAt, DateTime now) {
  final us = now.microsecondsSinceEpoch - readAt.microsecondsSinceEpoch;
  if (us < 0 || us > _maxDurationMicroseconds) return _maxElapsedSeconds;
  final whole = us ~/ Duration.microsecondsPerSecond;
  return us % Duration.microsecondsPerSecond != 0 ? whole + 1 : whole;
}

/// Refuses with [LockPairException] a [participant] lock that does not end
/// early enough before the [initiator] lock, at the moment [now]
/// (lockpair.Check, lockpair/lockpair.go:173-226).
///
/// The rule, with every figure from the rules table:
///
///     (T_I - tip_I - depth_I - incl_I) * spacing_I / fast_I - elapsed
///         >= (max(T_R - tip_R, 0) + incl_R) * spacing_R * slow_R + React
///
/// T is a lock height, tip the chain's tip, depth the confirmations the
/// participant's claim of lock I is to lie below T_I, incl the blocks a
/// spend is allowed to get into a block, spacing the chain's target block
/// interval, fast and slow how far faster or slower than its target a chain
/// may run, elapsed the whole seconds since tip_I was read, and React
/// [lockPairReact]. The left side is the least time the participant has to
/// claim; the right side is the most time the initiator can hold the secret
/// back. Both sides are multiplied by fast_I's numerator and slow_R's
/// denominator, so the comparison is exact in integers.
///
/// The checks run in Go's order: the initiator's chain, the participant's
/// chain, the initiator's lock height and tip, the participant's, the
/// initiator's depth, the initiator's inclusion, the participant's
/// inclusion, the initiator's read time, then the rule. A read time is
/// refused when it is null, Go's zero instant (1 January of year 1 UTC) or
/// after [now]. [now] is a wall-clock time: a clock set back between the
/// read and the check shortens the elapsed time. An unknown chain's name is
/// quoted as JSON writes a string, which Go's `%q` matches for a name of
/// printable characters.
void checkLockPair(SwapLock initiator, SwapLock participant, DateTime now) {
  final ri = _rules[initiator.chain];
  if (ri == null) {
    throw LockPairException(
      'the initiator\'s chain ${jsonEncode(initiator.chain.name)} is not '
      'known',
    );
  }
  final rr = _rules[participant.chain];
  if (rr == null) {
    throw LockPairException(
      'the participant\'s chain ${jsonEncode(participant.chain.name)} is not '
      'known',
    );
  }
  _heights('initiator', initiator);
  _heights('participant', participant);
  final depthI = _figure('the initiator\'s depth', initiator.depth, ri.depth);
  final inclI = _figure(
    'the initiator\'s inclusion',
    initiator.inclusion,
    ri.inclusion,
  );
  final inclR = _figure(
    'the participant\'s inclusion',
    participant.inclusion,
    rr.inclusion,
  );
  final readAt = initiator.readAt;
  if (readAt == null ||
      readAt.microsecondsSinceEpoch == _zeroTimeMicroseconds ||
      readAt.isAfter(now)) {
    throw LockPairException(
      'the initiator\'s tip was read at ${readAt ?? 'no time'}, want a time '
      'at or before $now',
    );
  }
  final elapsed = _elapsedSeconds(readAt, now);

  final blocksI = initiator.lockHeight - initiator.tip - depthI - inclI;
  final blocksR = max(participant.lockHeight - participant.tip, 0) + inclR;
  final scale = ri.fast.numerator * rr.slow.denominator;
  final left =
      blocksI * ri.spacing * ri.fast.denominator * rr.slow.denominator -
      elapsed * scale;
  final right =
      blocksR * rr.spacing * rr.slow.numerator * ri.fast.numerator +
      lockPairReact.inSeconds * scale;
  if (left < right) {
    throw LockPairException(
      'the initiator\'s lock leaves the participant ${_hours(left, scale)} '
      'to claim, and the participant\'s lock can hold the secret back '
      '${_hours(right, scale)}',
    );
  }
}

/// [scaled] seconds, multiplied by [scale], written as hours to one place
/// for a refusal (lockpair.hours, lockpair/lockpair.go:228-231). The double
/// is Go's: two divisions of the same operands, each rounded once.
String _hours(int scaled, int scale) =>
    '${_oneDecimal(scaled / scale / 3600)} h';

/// [v] to one decimal place as Go's `%.1f` writes it. Both Go and
/// toStringAsFixed round the exact value of the double to the nearest tenth;
/// on an exact tie, a double that is an odd number of quarters, Go takes the
/// even tenth and toStringAsFixed the one away from zero, so a tie is
/// written here.
String _oneDecimal(double v) {
  final quarters = v * 4;
  if (quarters == quarters.truncateToDouble()) {
    final m = quarters.toInt();
    if (m.isOdd) {
      // v * 10 is 5m / 2, halfway between floor(5m / 2) and the next tenth.
      final below = (5 * m - 1) ~/ 2;
      final tenths = below.isEven ? below : below + 1;
      final sign = tenths < 0 ? '-' : '';
      final digits = tenths.abs();
      return '$sign${digits ~/ 10}.${digits % 10}';
    }
  }
  return v.toStringAsFixed(1);
}
