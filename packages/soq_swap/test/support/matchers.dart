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

/// Fails when [error], or any cause in its chain, prints a run of [digits]
/// hexadecimal digits, in either case, that stands in one of [read], or is
/// a [FormatException] that keeps a source. [read] names each hex string
/// the call was given or holds, such as a claim's hex and its preimage's.
/// A run under [digits] is left out: a count or an offset is a run of
/// decimal digits, and a word such as "decade" is a run of hex letters.
void printsNoRunOf(
  String name,
  Object error,
  Map<String, String> read, {
  int digits = 8,
}) {
  final runs = RegExp('[0-9a-fA-F]{$digits,}');
  Object? e = error;
  for (var depth = 0; e != null; depth++) {
    final which = depth == 0 ? 'the refusal' : 'cause $depth';
    final text = e.toString();
    for (final match in runs.allMatches(text)) {
      final run = match[0]!.toLowerCase();
      for (var i = 0; i + digits <= run.length; i++) {
        final window = run.substring(i, i + digits);
        read.forEach((what, hex) {
          if (hex.toLowerCase().contains(window)) {
            fail('$name: $which prints "$window" of $what: $text');
          }
        });
      }
    }
    if (e is FormatException && e.source != null) {
      fail('$name: $which keeps its source');
    }
    e = e is SwapException ? e.cause : null;
  }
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
