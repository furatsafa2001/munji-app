import 'dart:math' as math;

// The golden files' patch_on against the port's, for golden_v1_suite.dart,
// golden_v2_suite.dart and patch_on_port_test.dart (7-4).

/// The tolerance of munji-ai's check for patch_on
/// (export/app_golden.py: G._close(exp, got, 1e-6)).
const double patchOnTolerance = 1e-6;

/// export/app_golden.py _close: nested values, numbers within [tol]
/// (relative past 1, to [a]'s size), everything else equal; a number that is
/// not finite counts as null (not known), so NaN and null are the same. A
/// map's keys must be the same.
bool goldenClose(Object? a, Object? b, double tol) {
  Object? known(Object? v) => v is double && !v.isFinite ? null : v;
  a = known(a);
  b = known(b);
  if (a is bool || b is bool || a == null || b == null || a is String) {
    return a == b;
  }
  if (a is num && b is num) {
    final x = a.toDouble(), y = b.toDouble();
    return (x - y).abs() <= tol * math.max(1.0, x.abs());
  }
  if (a is Map && b is Map) {
    final ma = a, mb = b;
    final ka = ma.keys.toSet(), kb = mb.keys.toSet();
    return ka.length == kb.length &&
        ka.containsAll(kb) &&
        ka.every((k) => goldenClose(ma[k], mb[k], tol));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!goldenClose(a[i], b[i], tol)) return false;
    }
    return true;
  }
  return a == b;
}

/// A golden patch_on record without tracker_template, which the SVT
/// tracker sets (7-7, not ported yet).
Map<String, dynamic> withoutTracker(Map record) => {
  for (final e in record.entries)
    if (e.key != 'tracker_template') e.key as String: e.value,
};
