// lockpair/lockpair_test.go at SDK 6f003755e: the tests of Check and
// MinInclusion. Go's map iterations are ordered lists here, and Go's
// `errors.Is(err, ErrPair)` is a thrown LockPairException.
import 'package:soq_swap/lockpair.dart';
import 'package:test/test.dart';

final DateTime now = DateTime.utc(2027, 1, 13, 12);

/// A Soqucoin initiator's lock read [now], [left] blocks before its lock
/// height, at the 288 tier with the claim's default inclusion of 30.
SwapLock soq(int left) => SwapLock(
  chain: LockChain.soqucoin,
  lockHeight: 131000 + left,
  tip: 131000,
  readAt: now,
  depth: 288,
  inclusion: 30,
);

/// A participant's lock on [chain], [left] blocks before its lock height.
SwapLock other(LockChain chain, int left) => SwapLock(
  chain: chain,
  lockHeight: 3000000 + left,
  tip: 3000000,
  readAt: now,
);

/// A Soqucoin participant's lock, [left] blocks before its lock height.
SwapLock soqR(int left) =>
    SwapLock(chain: LockChain.soqucoin, lockHeight: 131000 + left, tip: 131000);

/// [l] with its read time replaced, null included, which copyWith cannot set.
SwapLock readAt(SwapLock l, DateTime? at) => SwapLock(
  chain: l.chain,
  lockHeight: l.lockHeight,
  tip: l.tip,
  readAt: at,
  depth: l.depth,
  inclusion: l.inclusion,
);

/// A thrown [LockPairException]: Go's `errors.Is(err, ErrPair)`.
final Matcher throwsPair = throwsA(isA<LockPairException>());

/// A thrown [LockPairException] whose text holds [want]: Go's
/// `errors.Is(err, ErrPair) && strings.Contains(err.Error(), want)`.
Matcher throwsPairWith(String want) => throwsA(
  isA<LockPairException>().having(
    (e) => e.toString(),
    'toString',
    contains(want),
  ),
);

typedef Edit = (SwapLock, SwapLock) Function(SwapLock i, SwapLock r);

void main() {
  // The initiator funds 10 SOQ with a lock that leaves 400 blocks once the
  // participant's 288 confirmations are in, and the participant locks
  // Litecoin for 200 blocks, about 500 minutes: longer than the SOQ lock. The
  // initiator can refund the SOQ at its lock height and still claim the
  // Litecoin with 40 blocks left. The same order with 484 SOQ blocks, and the
  // 712 that leave less than the SOQ claim margin before the Litecoin lock,
  // are refused too.
  test('TestCheckRefusesALaterParticipantLock', () {
    for (final left in [400, 484, 712]) {
      expect(
        () => checkLockPair(soq(left), other(LockChain.litecoin, 200), now),
        throwsPair,
        reason: 'SOQ lock $left blocks ahead against Litecoin 200 blocks',
      );
    }
  });

  // The participant's side is (200 + 6) * 150 * 1.5 + 3,600 = 49,950
  // seconds. The SOQ lock gives (left - 288 - 30) * 60 / 1.5 seconds, 40 a
  // block, so the least lock that passes is 318 + 1,249 blocks (49,960
  // seconds) ahead.
  test('TestCheckPassesAPairWithTheMargin', () {
    expect(
      () => checkLockPair(soq(1567), other(LockChain.litecoin, 200), now),
      returnsNormally,
      reason: 'SOQ 1,567 blocks against Litecoin 200',
    );
    expect(
      () => checkLockPair(soq(1566), other(LockChain.litecoin, 200), now),
      throwsPair,
      reason: 'SOQ 1,566 blocks (49,920 s) against Litecoin 200 (49,950 s)',
    );
  });

  // The boundary on each of the other chains as chain R, and with each of
  // them as chain I against a SOQ lock, at the floors. Each want is the least
  // number of blocks that passes, from the rule by hand.
  test('TestCheckBoundaryOnEachChain', () {
    final cases =
        <
          (
            String name,
            SwapLock Function(int) initiator,
            SwapLock Function(int) participant,
            bool vary, // vary the initiator's lock (true) or the participant's
            int want,
          )
        >[
          // R: (30 + 3) * 600 * 1.5 + 3,600 = 33,300 s; I gives 40 s a block
          // above 318, so 318 + 833 = 1,151 (33,320 s) passes, 1,150 not.
          (
            'SOQ then Bitcoin',
            soq,
            (_) => other(LockChain.bitcoin, 30),
            true,
            1151,
          ),
          // R: (300 + 10) * 60 * 1.5 + 3,600 = 31,500 s: 318 + 788 = 1,106.
          (
            'SOQ then Dogecoin',
            soq,
            (_) => other(LockChain.dogecoin, 300),
            true,
            1106,
          ),
          // I: Litecoin 400 blocks, depth 12, inclusion 6: 382 * 150 / 1.25 =
          // 45,840 s. R: (x + 10) * 90 + 3,600 <= 45,840, so x <= 459.
          (
            'Litecoin then SOQ',
            (_) => other(LockChain.litecoin, 400),
            soqR,
            false,
            459,
          ),
          // I: Bitcoin 100 blocks, depth 6, inclusion 3: 91 * 600 / 1.5 =
          // 36,400 s. R: (x + 10) * 90 + 3,600 <= 36,400, so x <= 354.
          (
            'Bitcoin then SOQ',
            (_) => other(LockChain.bitcoin, 100),
            soqR,
            false,
            354,
          ),
          // I: Dogecoin 1,000 blocks, depth 60, inclusion 10: 930 * 60 / 1.25
          // = 44,640 s. R: x <= (44,640 - 3,600) / 90 - 10 = 446.
          (
            'Dogecoin then SOQ',
            (_) => other(LockChain.dogecoin, 1000),
            soqR,
            false,
            446,
          ),
        ];
    for (final (name, initiator, participant, vary, want) in cases) {
      final pass = want;
      final fail = vary ? want - 1 : want + 1;
      void at(int n) {
        if (vary) {
          checkLockPair(initiator(n), participant(0), now);
        } else {
          checkLockPair(initiator(0), participant(n), now);
        }
      }

      expect(() => at(pass), returnsNormally, reason: '$name at $pass');
      expect(() => at(fail), throwsPair, reason: '$name at $fail');
    }
  });

  // Each second since the initiator's tip was read costs the participant a
  // second: under the fast rate the chain can have moved that far.
  test('TestCheckCountsTheTimeSinceTheInitiatorsTipWasRead', () {
    final read = soq(1567); // 10 seconds above the boundary
    expect(
      () => checkLockPair(
        read,
        other(LockChain.litecoin, 200),
        now.add(const Duration(seconds: 10)),
      ),
      returnsNormally,
      reason: '10 s after the read',
    );
    expect(
      () => checkLockPair(
        read,
        other(LockChain.litecoin, 200),
        now.add(const Duration(seconds: 11)),
      ),
      throwsPair,
      reason: '11 s after the read',
    );
    // A part of a second counts as a whole one: 10.5 s leaves -0.5 s. Go adds
    // 1 ns; the grain of the Dart clock is a microsecond, so 1 µs here.
    expect(
      () => checkLockPair(
        read,
        other(LockChain.litecoin, 200),
        now.add(const Duration(seconds: 10, microseconds: 1)),
      ),
      throwsPair,
      reason: '10 s and 1 µs after the read',
    );
    // Go's zero time is a read time never set: null here. Go asks for ErrPair
    // only; the text is held here as well, since the rule alone would refuse
    // a read time after now once the time since it counts as saturated.
    for (final (name, at) in <(String, DateTime?)>[
      ('never set', null),
      ('after now', now.add(const Duration(seconds: 1))),
    ]) {
      final l = readAt(soq(5000), at);
      expect(
        () => checkLockPair(l, other(LockChain.litecoin, 200), now),
        throwsPairWith("the initiator's tip was read at"),
        reason: 'a tip read time $name',
      );
    }
    // Not in the Go test: the instant Go's zero time stands for, 1 January of
    // year 1 UTC, is refused as IsZero refuses it, while the epoch is a read
    // time. The lock is long enough to pass the rule after any elapsed time,
    // so only the read time can refuse it.
    final long = soq(1 << 31);
    expect(
      () => checkLockPair(
        readAt(long, DateTime.utc(1)),
        other(LockChain.litecoin, 200),
        now,
      ),
      throwsPairWith("the initiator's tip was read at"),
      reason: 'a tip read at the zero instant',
    );
    expect(
      () => checkLockPair(
        readAt(long, DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true)),
        other(LockChain.litecoin, 200),
        now,
      ),
      returnsNormally,
      reason: 'a tip read at the epoch',
    );
  });

  // A participant's lock already reached counts no blocks before its height:
  // the secret can still appear within its inclusion.
  test('TestCheckCountsAReachedParticipantLockAsZero', () {
    // (0 + 6) * 150 * 1.5 + 3,600 = 4,950 s: 318 + 124 = 442 passes.
    expect(
      () => checkLockPair(soq(442), other(LockChain.litecoin, -50), now),
      returnsNormally,
    );
    expect(
      () => checkLockPair(soq(441), other(LockChain.litecoin, -50), now),
      throwsPair,
    );
  });

  // Zero selects a floor, more is used, and less is refused.
  test('TestCheckFloors', () {
    final floor = soq(1567).copyWith(depth: 0, inclusion: 0); // 30 and 10
    expect(
      () => checkLockPair(floor, other(LockChain.litecoin, 200), now),
      returnsNormally,
      reason: 'zero depth and inclusion',
    );
    final deeper = soq(1567).copyWith(inclusion: 31);
    expect(
      () => checkLockPair(deeper, other(LockChain.litecoin, 200), now),
      throwsPair,
      reason: 'an inclusion of 31 at the boundary of 30',
    );
    final wider = other(LockChain.litecoin, 200).copyWith(inclusion: 7);
    expect(
      () => checkLockPair(soq(1567), wider, now),
      throwsPair,
      reason: "a participant's inclusion of 7 at the boundary of 6",
    );
    // Each case names the refusal it expects, since the rule's own
    // comparison refuses many of these pairs whatever the range check does.
    // The cases marked "passes the rule" are pairs the comparison alone
    // would let through.
    const floorOrRange = 'or more and below 2^32';
    const outOfRange = 'is out of range';
    const unknown = 'is not known';
    const rule = 'leaves the participant';
    for (final (name, Edit edit, want) in <(String, Edit, String)>[
      (
        'depth below the floor',
        (i, r) => (i.copyWith(depth: 29), r),
        floorOrRange,
      ),
      ('negative depth', (i, r) => (i.copyWith(depth: -1), r), floorOrRange),
      (
        'inclusion below the floor',
        (i, r) => (i.copyWith(inclusion: 9), r),
        floorOrRange,
      ),
      (
        "participant's inclusion below floor",
        (i, r) => (i, r.copyWith(inclusion: 5)),
        floorOrRange,
      ),
      (
        'depth of 2^32',
        (i, r) => (i.copyWith(depth: lockPairLimit), r),
        floorOrRange,
      ),
      (
        "participant's inclusion of 2^62 - 200, passes the rule by wrapping",
        (i, r) => (i, r.copyWith(inclusion: (1 << 62) - 200)),
        floorOrRange,
      ),
      (
        'unknown initiator chain',
        (i, r) => (i.copyWith(chain: const LockChain('ethereum')), r),
        unknown,
      ),
      (
        'unknown participant chain',
        (i, r) => (i, r.copyWith(chain: const LockChain(''))),
        unknown,
      ),
      (
        "initiator's negative lock height",
        (i, r) => (i.copyWith(lockHeight: -1), r),
        outOfRange,
      ),
      (
        "initiator's lock height of 2^40, passes the rule",
        (i, r) => (i.copyWith(lockHeight: 1 << 40), r),
        outOfRange,
      ),
      (
        "initiator's negative tip, passes the rule",
        (i, r) => (i.copyWith(lockHeight: 100, tip: -100000), r),
        outOfRange,
      ),
      (
        "initiator's tip of 2^32",
        (i, r) => (i.copyWith(tip: lockPairLimit), r),
        outOfRange,
      ),
      (
        "participant's negative lock height, passes the rule",
        (i, r) => (i, r.copyWith(lockHeight: -1000)),
        outOfRange,
      ),
      (
        "participant's lock height of 2^32",
        (i, r) => (i, r.copyWith(lockHeight: lockPairLimit)),
        outOfRange,
      ),
      (
        "participant's negative tip, passes the rule",
        (i, r) => (i, r.copyWith(lockHeight: 0, tip: -1)),
        outOfRange,
      ),
      (
        "participant's tip of 2^32",
        (i, r) => (i, r.copyWith(tip: lockPairLimit)),
        outOfRange,
      ),
      (
        "initiator's lock height below the tip",
        (i, r) => (i.copyWith(lockHeight: i.tip - 1), r),
        rule,
      ),
    ]) {
      final (i, r) = edit(soq(5000), other(LockChain.litecoin, 200));
      expect(
        () => checkLockPair(i, r, now),
        throwsPairWith(want),
        reason: name,
      );
    }
  });

  // The largest values the bounds let through do not overflow: the check
  // passes the longest initiator's lock against the shortest participant's.
  test('TestCheckAtTheBounds', () {
    final i = SwapLock(
      chain: LockChain.bitcoin,
      lockHeight: lockPairLimit - 1,
      tip: 0,
      readAt: DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true),
      depth: lockPairLimit - 1,
    );
    const r = SwapLock(
      chain: LockChain.bitcoin,
      lockHeight: 0,
      tip: lockPairLimit - 1,
      inclusion: lockPairLimit - 1,
    );
    expect(
      () => checkLockPair(i, r, now),
      throwsPair,
      reason: 'the depth uses every block',
    );
    expect(
      () => checkLockPair(i.copyWith(depth: 0), r.copyWith(inclusion: 0), now),
      returnsNormally,
      reason: '2^32 Bitcoin blocks at 400 s outlast the 57 years since 1970',
    );

    // Not in the Go test: Go's Time.Sub saturates at 2^63 - 1 ns, about 292
    // years, so a tip read 3,000 years ago counts as read 9,223,372,037 s
    // ago. The initiator's 2^32 - 1 blocks then leave room for a participant
    // lock of 1,850,000,000 blocks, which the full 3,000 years would not.
    final old = readAt(i.copyWith(depth: 0), DateTime.utc(-973));
    final r1850 = r.copyWith(lockHeight: 1850000000, tip: 0, inclusion: 0);
    expect(
      () => checkLockPair(old, r1850, now),
      returnsNormally,
      reason: 'a read 3,000 years ago counts as 292 years ago',
    );
    // Not in the Go test: from the first instant a DateTime holds to the
    // last, the microseconds pass a 64-bit int. The count is the saturated
    // one and not the wrapped one, which would be below zero and add time
    // to the initiator's side.
    final first = readAt(
      i.copyWith(depth: 0),
      DateTime.fromMicrosecondsSinceEpoch(-8640000000000000000, isUtc: true),
    );
    final last = DateTime.fromMicrosecondsSinceEpoch(
      8640000000000000000,
      isUtc: true,
    );
    expect(
      () => checkLockPair(first, r1850, last),
      returnsNormally,
      reason:
          'a wrapped difference saturates: the pair that passes at 292 '
          'years',
    );
    expect(
      () => checkLockPair(
        first,
        r.copyWith(lockHeight: 2500000000, tip: 0, inclusion: 0),
        last,
      ),
      throwsPair,
      reason:
          'a wrapped difference saturates: a participant lock of '
          '2,500,000,000 blocks',
    );
  });

  // The error states both sides in hours.
  test('TestCheckErrorStatesBothSides', () {
    expect(
      () => checkLockPair(soq(400), other(LockChain.litecoin, 200), now),
      throwsA(
        isA<LockPairException>().having(
          (e) => e.toString(),
          'toString',
          allOf(contains('0.9 h to claim'), contains('13.9 h')),
        ),
      ),
      reason: '0.9 h against 13.9 h',
    );
    // Not in the Go test: (14 + 6) * 150 * 1.5 + 3,600 = 8,100 s is 2.25 h
    // exactly, a tie, which Go's %.1f writes as the even 2.2 h.
    expect(
      () => checkLockPair(soq(400), other(LockChain.litecoin, 14), now),
      throwsPairWith('hold the secret back 2.2 h'),
      reason: '2.25 h written as Go writes it',
    );
  });

  // MinInclusion gives each chain's inclusion floor, the least Check takes,
  // and no floor a chain can meet for a chain it does not know. Go reads
  // time.Now() for both the read time and the check; the fixed now stands in.
  test('TestMinInclusionIsTheFloorCheckTakes', () {
    for (final (c, want) in <(LockChain, int)>[
      (LockChain.soqucoin, 10),
      (LockChain.bitcoin, 3),
      (LockChain.litecoin, 6),
      (LockChain.dogecoin, 10),
    ]) {
      expect(minInclusion(c), want, reason: '$c');
      final p = SwapLock(
        chain: c,
        lockHeight: 1000,
        tip: 900,
        inclusion: want - 1,
      );
      final i = SwapLock(
        chain: LockChain.soqucoin,
        lockHeight: 1 << 31,
        tip: 0,
        readAt: now,
      );
      expect(
        () => checkLockPair(i, p, now),
        throwsPair,
        reason: '$c: an inclusion of ${want - 1} passed Check',
      );
      expect(
        () => checkLockPair(i, p.copyWith(inclusion: want), now),
        returnsNormally,
        reason: '$c: an inclusion of $want',
      );
    }
    expect(
      minInclusion(const LockChain('other')),
      0x7fffffffffffffff,
      reason: 'an unknown chain has a floor',
    );
  });
}
