// htlc/raise_test.go:623 at SDK 6f003755e: the destination of a claim is
// a key the payee's signer holds. The Go test pays a key it generates
// afresh; here the address of a program no key of the fixture hashes to.
import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

import 'support/bench.dart';
import 'support/funding.dart';
import 'support/world.dart';

void main() {
  // A claim pays a key the payee's signer holds: only that key can sign
  // the child that raises it.
  test('TestClaimRefusesADestinationItsSignerCannotSpend', () async {
    var b = await Bench.create();
    final unheld = unheldAddress(0x5c);
    final s = SwapSpend(payToAddress: unheld, feeRate: testFeeRate);
    var e = await refusal(
      claimContract(
        b.node,
        b.party(b.payee),
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        s,
        1,
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.destination),
      isTrue,
      reason:
          'a claim to an address the signer holds no key for: got $e, want '
          'destination',
    );
    b.quiet('a claim no child could raise');

    // A signer that gives its own key whatever address it is asked for:
    // the key's hash must be the destination's program.
    b = await Bench.create();
    final party = b.party(
      b.payee,
      signer: OneKeySigner(b.signer, b.payee.address),
    );
    e = await refusal(
      claimContract(
        b.node,
        party,
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        s,
        1,
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.destination),
      isTrue,
      reason:
          'a claim to another key, the signer giving its own for any '
          'address: got $e, want destination',
    );
    e = await refusal(
      claimPublicSecret(
        b.node,
        party,
        b.terms,
        b.funded.txid,
        b.funded.vout,
        b.preimage,
        s,
        b.keep,
        fees: b.node,
      ),
    );
    expect(
      e.isKind(SwapErrorKind.destination),
      isTrue,
      reason:
          'a public-secret claim to another key, the signer giving its own '
          'for any address: got $e, want destination',
    );
    b.quiet('a claim to a key the signer does not hold');
  });
}
