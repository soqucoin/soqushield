/// The check that relates the two locks of a cross-chain swap in time.
///
/// A port of the `lockpair` package of the Soqucoin SDK
/// (github.com/soqucoin-labs/soqucoin-sdk) at commit 6f003755e. Each lock is
/// read on its own chain; [checkLockPair] holds the participant's lock
/// against the initiator's, so the participant has the time to see the
/// secret and claim before the initiator can take its refund. It reads no
/// clock and no node: the locks and the moment of the check are passed in.
///
/// The SDK keeps this package apart from `htlc`, and so does the Dart port:
/// `package:soq_swap/soq_swap.dart` does not export it. Import this library
/// beside it.
library;

export 'src/lockpair.dart';
