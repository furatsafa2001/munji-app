import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/packet_stream.dart' show GapCause;
import 'package:munji_app/ai/rate_rules.dart';

// The golden calls that decision_port_test.dart (decision_golden_v2.json)
// and decision_replaces_test.dart (decision_replaces_golden.json) both
// replay, as munji-ai stores them (export/app_golden_v2.py DL_FORMAT and
// _ser): each one decoded and made on the layer, its alerts returned.

/// export/app_golden_v2.py _de, for on_shockable: [t, p_shockable, rate] and
/// usable, lead_off, beats, p_vt, no_data; p_shockable null is NaN. Of the
/// rate report on_shockable reads only its bpm (null is NaN, as _de's _num).
/// beats is the own-beat check's input, off in munji-ai's config and not
/// ported: with it off, munji-ai's alerts do not depend on it.
List<Alert> onShockableCall(
  DecisionLayer dl,
  List args,
  Map<String, Object?> kw,
) {
  _onlyKnown(kw, const {
    'rate',
    'usable',
    'lead_off',
    'beats',
    'p_vt',
    'no_data',
  });
  expect(args.length, inInclusiveRange(2, 3), reason: 'on_shockable args');
  final rate = (args.length > 2 ? args[2] : kw['rate']) as Map?;
  final noData = kw['no_data'] as String?;
  return dl.onShockable(
    _num(args[0]),
    _num(args[1]),
    rateBpm: rate == null ? null : _num(rate['bpm']),
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
    pVt: (kw['p_vt'] as num?)?.toDouble(),
    noData: noData == null ? null : GapCause.values.byName(noData),
  );
}

/// export/app_golden_v2.py _de, for on_rate: [t, rate] and usable, lead_off,
/// complete. rate: null (the window had a sample missing) or {bpm, findings:
/// [kind, severity, value, detail], withheld}; a value null is NaN. withheld
/// (the gap search's, for the report) is part 8-4 and not read.
List<Alert> onRateCall(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {'usable', 'lead_off', 'complete'});
  expect(args.length, 2, reason: 'on_rate args');
  final r = args[1] as Map?;
  final rate = r == null
      ? null
      : RateReport(
          bpm: _num(r['bpm']),
          findings: [
            for (final f in (r['findings'] as List).cast<List>())
              Finding(
                f[0] as String,
                f[1] as String,
                _num(f[2]),
                f[3] as String,
              ),
          ],
        );
  return dl.onRate(
    _num(args[0]),
    rate,
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
    complete: kw['complete'] as bool? ?? true,
  );
}

/// export/app_golden_v2.py _de, for on_beat_check: [{t, beats, spans,
/// final}].
List<Alert> onBeatCheckCall(
  DecisionLayer dl,
  List args,
  Map<String, Object?> kw,
) {
  _onlyKnown(kw, const {});
  expect(args.length, 1, reason: 'on_beat_check args');
  final u = args[0] as Map;
  return dl.onBeatCheck(
    BeatUpdate(
      _num(u['t']),
      [for (final b in u['beats'] as List) b as int],
      [
        for (final s in (u['spans'] as List).cast<List>())
          (s[0] as int, s[1] as int),
      ],
      u['final'] as int,
    ),
  );
}

/// The kwargs are only [known] ones.
void _onlyKnown(Map<String, Object?> kw, Set<String> known) {
  expect(kw.keys.toSet().difference(known), isEmpty, reason: 'kwargs');
}

/// export/app_golden_v2.py _num: null is NaN.
double _num(Object? v) => v == null ? double.nan : (v as num).toDouble();
