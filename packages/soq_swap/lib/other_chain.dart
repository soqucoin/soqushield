/// The other chain's leg of a swap: the interface a flow asks, and the
/// stand-in that answers it with a second contract on Soqucoin.
///
/// The leg of the Soqucoin SDK, its package `otherchain`
/// (github.com/soqucoin-labs/soqucoin-sdk at commit 6f003755e), is not
/// ported: no script, key or signature of another chain is here.
/// `OtherChainLeg` is the place it will take, and `SoqStandInLeg` holds
/// that place on regtest and in tests until then.
///
/// Kept apart from `package:soq_swap/soq_swap.dart`, as the SDK keeps
/// `otherchain` apart from `htlc`. Import this library beside it, and
/// `package:soq_swap/lockpair.dart` for the lock a party that funds second
/// passes.
library;

export 'src/other_chain.dart';
export 'src/soq_stand_in_leg.dart';
