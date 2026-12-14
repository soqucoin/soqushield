import 'package:soq_swap/soq_swap.dart';
import 'package:test/test.dart';

/// Matches a thrown [SwapException] that is, or wraps, [kind]: the Dart form
/// of `errors.Is(err, ErrX)` in the Go tests. It matches a future as well,
/// through `await expectLater(future, throwsKind(...))`.
Matcher throwsKind(SwapErrorKind kind) => throwsA(
  isA<SwapException>().having(
    (e) => e.isKind(kind),
    'isKind(${kind.name})',
    isTrue,
  ),
);

/// What [call] throws, for a test that reads the error beside the state
/// the call left. Fails the test when [call] completes.
Future<Object> failureOf(Future<Object?> call) async {
  Object? value;
  try {
    value = await call;
  } on Object catch (e) {
    return e;
  }
  fail('nothing was thrown; the call returned $value');
}

/// Whether [error] is [target], or a [SwapException] whose chain of causes
/// holds [target] itself: `errors.Is(err, target)` for an error value the
/// test made, such as a node's refusal.
bool wraps(Object? error, Object target) {
  var e = error;
  while (true) {
    if (identical(e, target)) return true;
    if (e is! SwapException) return false;
    e = e.cause;
  }
}
