/// The other chain's leg of a swap as a flow asks it: the funding, the
/// audit, the claim, the refund and the read of the secret, behind one
/// interface, with the values those five pass.
///
/// The shape follows the SDK's leg (package otherchain at SDK 6f003755e:
/// Initiate and Participate, Audit, Redeem, Refund and ExtractSecret, with
/// Contract, OutPoint and Lock), so a port of that leg can stand behind it.
/// Nothing here is that leg: no script, no key and no signature of another
/// chain is in the package.
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'lockpair.dart';

/// One party's side of a swap on the chain that is not Soqucoin. A flow
/// calls the Soqucoin side through the node calls and this side through a
/// leg, and knows nothing of what is behind it: the chain, its node, the
/// party's key on it, how a spend is priced and where it pays.
///
/// A leg holds what it needs to act for its party. It pays a claim and a
/// refund to that party, and prices each spend itself. Like the node's
/// adapter, it bounds each call in time.
///
/// A leg refuses with an [OtherChainException], before it signs wherever
/// the refusal can come that early. A refusal after a transaction was
/// signed names it in [OtherChainException.txid]: that transaction may
/// have reached a node.
///
/// Two readings a flow needs before it can name a contract stand beside
/// the five operations: [keyHash], which the counterparty writes into the
/// contract, and [tip], from which a lock height is chosen.
abstract interface class OtherChainLeg {
  /// The hash of the party's own key on this chain, as a contract of this
  /// leg names a key: what the party sends its counterparty for
  /// [LegContract.claimKeyHash] or [LegContract.refundKeyHash].
  Uint8List keyHash();

  /// The height of the chain's tip, for choosing a lock height. Each
  /// operation reads the tip again itself; this answer decides nothing.
  Future<int> tip();

  /// Funds [contract] with [amount] base units as the party that funds
  /// first: it holds the secret, and no other lock of the swap exists yet.
  /// The party is the one [LegContract.refundKeyHash] names.
  ///
  /// The lock it returns names the funding's output. After a refusal that
  /// carries a transaction id, audit that outpoint before funding again:
  /// a second funding is a second payment.
  Future<LegLock> fundFirst(LegContract contract, int amount);

  /// Funds [contract] with [amount] base units as the party that funds
  /// second. [initiator] is the lock the other party funded first, on its
  /// chain, as this party read it: for a lock on Soqucoin, the lock
  /// height, the depth of the terms, the tip of the audit and the time
  /// that audit was asked, and the inclusion this party will claim with.
  ///
  /// The leg holds the lock height of [contract] against that lock with
  /// [checkLockPair] at its own chain's tip, before it signs and again
  /// before it sends, and refuses a pair that does not hold: the initiator
  /// could then claim this contract late and still refund its own. The
  /// check is why this is an operation apart from [fundFirst], with the
  /// lock as an argument no call can leave out.
  Future<LegLock> fundSecond(
    LegContract contract,
    int amount,
    SwapLock initiator,
  );

  /// Reads the output at [at] and returns the lock it funds, when it pays
  /// to the script of [want], holds at least [amount] base units, lies as
  /// deep as the leg requires, and the tip leaves at least [blocksToLock]
  /// blocks before the lock height. A [blocksToLock] below 1 is refused.
  ///
  /// The script is derived from [want] and held against what the chain
  /// holds. An address a counterparty sent takes no part.
  Future<LegLock> audit(
    LegContract want,
    int amount,
    LegOutPoint at,
    int blocksToLock,
  );

  /// Claims [lock] with [secret], paying the party, and returns the
  /// claim's id. [lock] is one this leg's [audit] returned.
  ///
  /// A claim shows the secret to every node it reaches. The leg audits the
  /// output again before it signs, and refuses when the tip leaves fewer
  /// blocks before the lock height than its depth and [inclusion], the
  /// blocks allowed for the claim to get into a block: past that point
  /// the funder's refund can come first, and the secret stays private.
  Future<String> claim(LegLock lock, Uint8List secret, int inclusion);

  /// Refunds [lock] to the party, which funded it, and returns the
  /// refund's id. Refused while the chain's tip is below the lock height.
  Future<String> refund(LegLock lock);

  /// The secret the spend of [lock]'s output shows: 32 bytes whose SHA-256
  /// is [LegContract.secretHash], accepted by that hash alone. Refused
  /// while no spend shows one, and for a spend that shows none, as a
  /// refund does not.
  ///
  /// The SDK's ExtractSecret takes the id of the spend. A leg that ports
  /// it finds that spend itself.
  Future<Uint8List> readSecret(LegLock lock);
}

/// The fields of one lock on the other chain (otherchain.Contract). The
/// hashes are held as the bytes given, unmodifiable, at any length: what a
/// chain takes as a key hash is its leg's rule, 20 bytes behind the SDK's
/// leg, and a leg refuses a length it does not take.
final class LegContract {
  LegContract({
    required List<int> secretHash,
    required List<int> claimKeyHash,
    required List<int> refundKeyHash,
    required this.lockHeight,
  }) : secretHash = _held('secretHash', secretHash),
       claimKeyHash = _held('claimKeyHash', claimKeyHash),
       refundKeyHash = _held('refundKeyHash', refundKeyHash);

  static Uint8List _held(String name, List<int> value) {
    final values = List<int>.of(value);
    for (final b in values) {
      if (b < 0 || b > 0xff) {
        throw ArgumentError.value(
          value,
          name,
          'holds a value outside 0 to 255',
        );
      }
    }
    return Uint8List.fromList(values).asUnmodifiableView();
  }

  /// The SHA-256 of the 32-byte secret, the same on both chains of a swap.
  final Uint8List secretHash;

  /// The hash of the key that claims with the secret.
  final Uint8List claimKeyHash;

  /// The hash of the funder's key, which takes the output back from the
  /// lock height on.
  final Uint8List refundKeyHash;

  /// The height from which the refund is valid.
  final int lockHeight;

  @override
  bool operator ==(Object other) =>
      other is LegContract &&
      bytesEqual(other.secretHash, secretHash) &&
      bytesEqual(other.claimKeyHash, claimKeyHash) &&
      bytesEqual(other.refundKeyHash, refundKeyHash) &&
      other.lockHeight == lockHeight;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(secretHash),
    Object.hashAll(claimKeyHash),
    Object.hashAll(refundKeyHash),
    lockHeight,
  );

  @override
  String toString() =>
      'LegContract(hash ${bytesToHex(secretHash)}, '
      'claim key hash ${bytesToHex(claimKeyHash)}, '
      'refund key hash ${bytesToHex(refundKeyHash)}, '
      'lock height $lockHeight)';
}

/// An output of a transaction on the other chain (otherchain.OutPoint).
final class LegOutPoint {
  const LegOutPoint(this.txid, this.index);

  /// The transaction's id as the chain's nodes print it.
  final String txid;

  /// The output's position in that transaction.
  final int index;

  @override
  bool operator ==(Object other) =>
      other is LegOutPoint && other.txid == txid && other.index == index;

  @override
  int get hashCode => Object.hash(txid, index);

  @override
  String toString() => '$txid:$index';
}

/// A funded contract on the other chain as its leg read it
/// (otherchain.Lock), with what the pair check of a swap takes from that
/// read.
final class LegLock {
  const LegLock({
    required this.chain,
    required this.contract,
    required this.outPoint,
    required this.value,
    required this.tip,
    required this.readAt,
    required this.depth,
  });

  /// The chain the contract lies on.
  final LockChain chain;

  final LegContract contract;

  /// The output that pays to the contract.
  final LegOutPoint outPoint;

  /// That output's value in the chain's base unit.
  final int value;

  /// The chain's tip when the leg audited the output or funded it.
  final int tip;

  /// The time of the leg's clock just before it asked for [tip]: an
  /// earlier time only makes the pair check stricter.
  final DateTime readAt;

  /// The confirmations the leg requires of the funding, and the depth its
  /// claim of this lock lies below the lock height.
  final int depth;

  /// This lock as [Funding.initiator] takes it, for the party that funds
  /// second on Soqucoin: [inclusion] is what the party will pass
  /// [OtherChainLeg.claim], and zero selects the chain's floor.
  SwapLock asInitiator({int inclusion = 0}) => SwapLock(
    chain: chain,
    lockHeight: contract.lockHeight,
    tip: tip,
    readAt: readAt,
    depth: depth,
    inclusion: inclusion,
  );

  @override
  bool operator ==(Object other) =>
      other is LegLock &&
      other.chain == chain &&
      other.contract == contract &&
      other.outPoint == outPoint &&
      other.value == value &&
      other.tip == tip &&
      other.readAt == readAt &&
      other.depth == depth;

  @override
  int get hashCode =>
      Object.hash(chain, contract, outPoint, value, tip, readAt, depth);

  @override
  String toString() =>
      'LegLock($chain, $outPoint of $value, $contract, tip $tip read at '
      '$readAt, depth $depth)';
}

/// A refusal of a leg. [message] names the operation, and [cause] is the
/// refusal behind it, in the terms of whatever stands behind the leg. No
/// message carries a secret or a key.
///
/// Which refusals a flow tells apart is not settled here: that comes with
/// the leg that is ported.
final class OtherChainException implements Exception {
  const OtherChainException(this.message, {this.cause, this.txid = ''});

  final String message;
  final Object? cause;

  /// The id of a transaction the leg signed before it refused, '' when
  /// nothing was signed. That transaction may have reached a node: a
  /// funding that did is a payment, and a claim that did has shown the
  /// secret.
  final String txid;

  @override
  String toString() {
    final text = 'OtherChainException: $message';
    return cause == null ? text : '$text: $cause';
  }
}
