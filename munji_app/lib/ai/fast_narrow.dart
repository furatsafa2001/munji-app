// The fast narrow rhythm, munji_ai/rules/fast_narrow.py of munji-ai: a
// sudden fast regular rhythm with the patient's usual beat shape (possible
// SVT). munji-ai's code is the reference: where this file and it differ,
// this file is wrong.
//
// Here so far: Event, what the tracker hands on to the decision layer
// (decision_layer.dart onFastNarrow).
//
// Not here yet: the tracker itself (FastNarrowTracker), task 7-7.

/// fast_narrow.py Event: what the tracker hands on.
class FastNarrowEvent {
  const FastNarrowEvent(this.kind, this.t, [this.info = const {}]);

  /// "alert", "report" or "template".
  final String kind;

  /// The decision's time (seconds since the patch went on).
  final double t;

  /// The numbers behind it: doubles (NaN: not known), vt_run an int,
  /// organized a bool.
  final Map<String, Object?> info;
}
