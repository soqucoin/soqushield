/// The stand-in for the other chain's leg: a second contract on Soqucoin,
/// run by the node calls of this package.
library;

import 'dart:async';
import 'dart:math' show max;
import 'dart:typed_data';

import 'errors.dart';
import 'fee_source.dart';
import 'fees.dart';
import 'lockpair.dart';
import 'node.dart';
import 'node_calls.dart';
import 'node_steps.dart';
import 'other_chain.dart';
import 'party.dart';
import 'utxo.dart';
import 'v6_template.dart';

/// Gives the payment outputs a funding of [amount] shors spends: outputs
/// of keys the party's signer holds.
typedef StandInInputs = FutureOr<List<Utxo>> Function(int amount);

/// An [OtherChainLeg] that is no other chain: each operation is the node
/// call of the same name on a second witness version 6 contract, on the
/// node, the party and the fee source it is given. It stands where the
/// leg of another chain will, until that leg is ported, so that a whole
/// swap can run through the interface. It is for regtest and for tests.
///
/// It adds no rule and makes no call of its own. What a node call refuses
/// it refuses, as an [OtherChainException] with that refusal as the cause
/// and the id of a transaction that was signed before it. [chain] of its
/// locks is [LockChain.soqucoin], so a pair check that takes one counts
/// with Soqucoin's figures and cannot read it as another chain's.
///
/// A contract's hashes are 32 bytes here, the SHA-256 of the secret and of
/// each raw key. Another length is refused before the node is asked.
final class SoqStandInLeg implements OtherChainLeg {
  SoqStandInLeg({
    required this.node,
    required this.fees,
    required this.party,
    required this.inputs,
    this.depth = 0,
    this.line30 = 0,
    this.line120 = 0,
    this.record,
    this.limits = defaultFeeLimits,
    this.now = DateTime.now,
  });

  final SoqNode node;

  /// Prices the funding, the claim and the refund: each is built at no
  /// named rate.
  final FeeSource fees;

  /// The party of this leg. A claim and a refund pay its address, and the
  /// change of a funding returns to it.
  final SwapParty party;

  final StandInInputs inputs;

  /// The depth and the value lines of the terms every contract of this
  /// leg is held to ([SwapTerms.depth], [SwapTerms.line30],
  /// [SwapTerms.line120]).
  final int depth;
  final int line30;
  final int line120;

  /// Receives each signed transaction before it is sent. The bytes of a
  /// claim hold the secret.
  final TransactionRecord? record;

  final FeeLimits limits;

  /// Read at each check of the pair and for [LegLock.readAt].
  final DateTime Function() now;

  @override
  Uint8List keyHash() {
    try {
      return partyKeyHash(party);
    } on SwapException catch (e) {
      throw OtherChainException("the party's key hash", cause: e);
    }
  }

  @override
  Future<int> tip() => _asked(
    'the tip',
    () async => (await readChain(node, party.network)).blocks,
  );

  @override
  Future<LegLock> fundFirst(LegContract contract, int amount) =>
      _fund(contract, amount, null);

  @override
  Future<LegLock> fundSecond(
    LegContract contract,
    int amount,
    SwapLock initiator,
  ) => _fund(contract, amount, initiator);

  /// The funding of either role. A lock height the tip leaves the depth or
  /// fewer blocks before is refused as too near, as the SDK's leg refuses
  /// it (otherchain.Participate): no audit at the depth could pass with a
  /// block left, and the funding would only spend its fee.
  Future<LegLock> _fund(
    LegContract contract,
    int amount,
    SwapLock? initiator,
  ) => _asked('the funding', () async {
    final terms = _terms(contract, amount);
    final depth = checkTerms(terms).depth;
    final readAt = now();
    final info = await readChain(node, party.network);
    final funded = await fundContract(
      node,
      party,
      terms,
      Funding(
        inputs: await inputs(amount),
        changeAddress: party.address,
        lockMargin: depth + 1,
        first: initiator == null,
        initiator: initiator,
      ),
      record,
      fees: fees,
      now: now,
      limits: limits,
    );
    return LegLock(
      chain: LockChain.soqucoin,
      contract: contract,
      outPoint: LegOutPoint(funded.output.txid, funded.output.vout),
      value: funded.output.value,
      tip: info.blocks,
      readAt: readAt,
      depth: depth,
    );
  });

  @override
  Future<LegLock> audit(
    LegContract want,
    int amount,
    LegOutPoint at,
    int blocksToLock,
  ) => _asked('the audit', () async {
    final terms = _terms(want, amount);
    final readAt = now();
    final funded = await auditFunding(
      node,
      party,
      terms,
      at.txid,
      at.index,
      blocksToLock,
    );
    // The claim is held to the terms of the value the node holds, which
    // can lie above a value line the agreed amount lies below. The lock
    // names the depth that claim will wait for.
    final value = funded.output.value;
    return LegLock(
      chain: LockChain.soqucoin,
      contract: want,
      outPoint: at,
      value: value,
      tip: funded.tip,
      readAt: readAt,
      depth: checkTerms(_terms(want, value)).depth,
    );
  });

  @override
  Future<String> claim(LegLock lock, Uint8List secret, int inclusion) =>
      _asked('the claim', () async {
        final t = await claimContract(
          node,
          party,
          _terms(lock.contract, lock.value),
          lock.outPoint.txid,
          lock.outPoint.index,
          secret,
          SwapSpend(payToAddress: party.address),
          inclusion,
          record,
          fees: fees,
          limits: limits,
        );
        return t.txid();
      });

  @override
  Future<String> refund(LegLock lock) => _asked('the refund', () async {
    final t = await refundContract(
      node,
      party,
      _params(lock.contract),
      lock.outPoint.txid,
      lock.outPoint.index,
      SwapSpend(payToAddress: party.address),
      record,
      fees: fees,
      limits: limits,
    );
    return t.txid();
  });

  /// The search starts [maxReorgDepth] blocks below the tip the lock was
  /// read at. The output was unspent on the node then, or its funding had
  /// not been sent, so a spend lies in a later block on any chain that
  /// reorganises no deeper.
  @override
  Future<Uint8List> readSecret(LegLock lock) =>
      _asked('the search for the secret', () async {
        final found = await findSecret(
          node,
          _params(lock.contract),
          lock.outPoint.txid,
          lock.outPoint.index,
          max(lock.tip - maxReorgDepth, 0),
        );
        return found.secret;
      });

  /// The parameters of the stand-in's contract: the claim key is the
  /// payee's and the refund key the payer's.
  V6Params _params(LegContract c) {
    for (final (name, hash) in [
      ('secret hash', c.secretHash),
      ('claim key hash', c.claimKeyHash),
      ('refund key hash', c.refundKeyHash),
    ]) {
      if (hash.length != 32) {
        throw OtherChainException(
          'the $name is ${hash.length} bytes, and this leg takes 32',
        );
      }
    }
    return V6Params(
      hash: c.secretHash,
      payeeKeyHash: c.claimKeyHash,
      payerKeyHash: c.refundKeyHash,
      lockHeight: c.lockHeight,
    );
  }

  SwapTerms _terms(LegContract c, int amount) => SwapTerms(
    params: _params(c),
    amount: amount,
    depth: depth,
    line30: line30,
    line120: line120,
  );

  /// Runs one operation, and gives what it throws as the leg's refusal:
  /// a refusal of a node call with the id of the transaction that was
  /// signed before it, and any other exception, as the node's adapter, the
  /// inputs or the record may throw, as the cause alone. An [Error] is no
  /// refusal and passes as it is.
  Future<T> _asked<T>(String what, Future<T> Function() operation) async {
    try {
      return await operation();
    } on OtherChainException {
      rethrow;
    } on Exception catch (e) {
      throw OtherChainException(what, cause: e, txid: _signed(e));
    }
  }

  /// The id of the signed transaction a refusal carries, '' for none.
  static String _signed(Object? e) {
    while (e is SwapException) {
      final t = e.transaction;
      if (t != null) return t.txid();
      e = e.cause;
    }
    return '';
  }
}
