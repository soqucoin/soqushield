import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

/// Matches a thrown [SwapException] that is, or wraps, [kind]: the Dart form
/// of `errors.Is(err, ErrX)` in the Go tests.
Matcher throwsKind(SwapErrorKind kind) => throwsA(
  isA<SwapException>().having(
    (e) => e.isKind(kind),
    'isKind(${kind.name})',
    isTrue,
  ),
);
