import 'package:flutter/foundation.dart' show kReleaseMode;

/// The compile-time flag behind which swap code enters the app.
///
/// A release build has it off, even one built with
/// `--dart-define=SOQ_SWAP=true`. A debug or profile build has it on only with
/// that define. Nothing reads it yet.
const bool kSwapEnabled = !kReleaseMode && bool.fromEnvironment('SOQ_SWAP');
