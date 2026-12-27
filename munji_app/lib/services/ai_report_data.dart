import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../ai/decision_layer.dart' show pvcBurden;
import 'history_data.dart';
import 'report_data.dart';

// The AI's rhythm analysis in the doctor's report (task D1).
//
// The phone's AI keeps one cumulative report per wear,
// users/{patientId}/aiReports/{sessionId} (field `json`, the text of
// DecisionLayer.report()), and an example ECG strip per kind of finding in
// `recordings` (kind 'example', sessionId, exampleKind). This reads the
// wears that overlap a report's period, adds them up (pure functions, so the
// tests are exact), and finds the earliest example strip of each kind.
//
// A wear that overlaps the period counts in full: its counts are not split
// by day. The report says exactly which time it covers.
//
// Known limit: the query looks back [AiReportRepository.lookBack] (30 days)
// before the period's start, so a wear that started earlier than that and
// still overlaps the period is left out. One range on one field, so no new
// index is needed.
//
// A number that was not finite is null in the json: null is "not known",
// never 0.

/// How a wear's report stands.
enum WearState {
  /// `final`: the wear is over.
  done,

  /// `periodic` or `snapshot`: the wear is still going on, and the report
  /// holds everything up to its time.
  inProgress,

  /// `error`: the analysis stopped with an error at the report's time. Its
  /// counts up to then still count.
  error,
}

/// One wear: its document, with the report parsed.
class AiWear {
  AiWear({
    required this.sessionId,
    required this.startedAt,
    required this.atSec,
    required this.kind,
    required this.report,
  });

  final String sessionId;

  /// The wall time of the wear's first sample.
  final DateTime startedAt;

  /// The report's position in the wear, in seconds.
  final double atSec;

  /// The report's kind: periodic, snapshot, final or error.
  final String kind;
  final Map<String, Object?> report;

  /// The report's time: the end of what it covers.
  DateTime get end => startedAt.add(_seconds(atSec));

  WearState get state => switch (kind) {
        'final' => WearState.done,
        'error' => WearState.error,
        _ => WearState.inProgress,
      };

  /// A time of the report (session seconds) as wall time.
  DateTime wallTime(double t) => startedAt.add(_seconds(t));

  /// Whether this wear overlaps [start, end): a wear of no length counts
  /// when it starts inside the period.
  bool overlaps(DateTime start, DateTime end) =>
      startedAt.isBefore(end) && (this.end.isAfter(start) || !startedAt.isBefore(start));

  /// The document as the server wrote it, or null when its report cannot be
  /// read: no start, or a json that does not parse to an object.
  static AiWear? fromDoc(String id, Map<String, dynamic> d) {
    final started = d['startedAt'];
    if (started is! Timestamp) return null;
    final at = d['atSec'];
    Object? parsed;
    try {
      final j = d['json'];
      parsed = j is String ? jsonDecode(j) : null;
    } on FormatException {
      return null;
    }
    if (parsed is! Map<String, dynamic>) return null;
    return AiWear(
      sessionId: id,
      startedAt: started.toDate().toUtc(),
      atSec: at is num && at.isFinite && at >= 0 ? at.toDouble() : 0,
      kind: d['kind'] is String ? d['kind'] as String : 'periodic',
      report: parsed,
    );
  }
}

Duration _seconds(double s) => Duration(microseconds: (s * 1e6).round());

/// The wears that overlap a period, as read.
class AiWearLoad {
  const AiWearLoad({required this.wears, this.unreadable = 0, this.strips = const []});

  final List<AiWear> wears;

  /// Wears in the period whose report could not be read: skipped.
  final int unreadable;

  /// Their example strips (kind 'example').
  final List<Recording> strips;
}

/// A total over the wears, and how many wears did not know it (null in
/// their report). Those add nothing: they are not 0.
class Summed {
  const Summed(this.value, [this.unknown = 0]);

  final num value;
  final int unknown;

  bool get known => unknown == 0;
}

/// A PVC burden (a fraction) and its tier's name in the decision layer
/// ('info', 'warning', 'critical', or '' below the lowest).
class Burden {
  const Burden(this.fraction, this.tier);

  final double fraction;
  final String tier;

  /// The percent, one decimal.
  String get percent => AiPeriodReport.percent(fraction)!;

  /// The tier as shown: '≥5%', '≥10%', '≥15%', or null below 5%.
  String? get mark => AiPeriodReport.tierMark(tier);
}

/// One alert of a wear.
class AiAlertRow {
  const AiAlertRow(this.at, this.kind, this.severity);

  /// Wall time: the wear's start plus the alert's time.
  final DateTime at;
  final String kind;
  final String severity;
}

/// What a kind's example-strip row shows.
enum StripState {
  /// Count 0: "none".
  none,

  /// Count above 0 and no strip yet.
  notYet,

  /// The strip is there: it opens.
  ready,
}

/// The seven kinds of example strip, in the report's order.
const exampleKinds = ['PVC', 'couplet', 'triplet', 'NSVT', 'bigeminy', 'trigeminy', 'PAC'];

/// The period's analysis, added up from its wears.
class AiPeriodReport {
  AiPeriodReport._({
    required this.wears,
    required this.unreadable,
    required this.from,
    required this.to,
    required this.lastInProgress,
    required this.hoursAnalysed,
    required this.hoursMonitored,
    required this.pvc,
    required this.burden,
    required this.burdenUnknown,
    required this.highestDay,
    required this.peakHour,
    required this.couplets,
    required this.triplets,
    required this.nsvt,
    required this.nsvtLongestBeats,
    required this.nsvtFastestBpm,
    required this.sustainedVt,
    required this.bigeminy,
    required this.trigeminy,
    required this.pac,
    required this.afBurden,
    required this.afUnknown,
    required this.afMinutes,
    required this.alerts,
    required this.smallSignal,
    required this.baselineWide,
    required this.strips,
  });

  /// Adds up [wears] (those that overlap the period). [unreadable] wears
  /// were skipped. [strips]: their example strips, any order.
  factory AiPeriodReport.of(List<AiWear> wears, {int unreadable = 0, List<Recording> strips = const []}) {
    final ws = [...wears]..sort((a, b) => a.startedAt.compareTo(b.startedAt));

    Summed sum(Object? Function(Map<String, Object?> r) f) {
      num v = 0;
      var unknown = 0;
      for (final w in ws) {
        final x = f(w.report);
        if (x is num && x.isFinite) {
          v += x;
        } else {
          unknown++;
        }
      }
      return Summed(v, unknown);
    }

    // PVC burden over every beat: only wears that know all three counts
    var pvcBeats = 0, allBeats = 0, burdenUnknown = 0;
    for (final w in ws) {
      final b = _map(w.report['beats']);
      final n = _int(b?['N']), pac = _int(b?['PAC']), v = _int(b?['PVC']);
      if (n == null || pac == null || v == null) {
        burdenUnknown++;
        continue;
      }
      pvcBeats += v;
      allBeats += n + pac + v;
    }

    Burden? highestDay, peakHour;
    for (final w in ws) {
      final pb = _map(w.report['pvc_burden']);
      final daily = _map(pb?['daily']);
      for (final d in daily?.values ?? const <Object?>[]) {
        final day = _map(d);
        final f = _double(day?['burden']);
        if (f == null) continue;
        if (highestDay == null || f > highestDay.fraction) {
          highestDay = Burden(f, day?['tier'] is String ? day!['tier'] as String : tierOf(f));
        }
      }
      final peak = _map(pb?['peak_hour']);
      final f = _double(peak?['burden']);
      if (f != null && (peakHour == null || f > peakHour.fraction)) {
        peakHour = Burden(f, peak?['tier'] is String ? peak!['tier'] as String : tierOf(f));
      }
    }

    int? longest;
    double? fastest;
    var sustained = 0;
    for (final w in ws) {
      for (final run in _list(w.report['nsvt_runs'])) {
        final r = _list(run);
        if (r.length < 4) continue;
        final beats = _int(r[2]);
        final bpm = _double(r[3]);
        if (beats != null && (longest == null || beats > longest)) longest = beats;
        if (bpm != null && (fastest == null || bpm > fastest)) fastest = bpm;
      }
      sustained += _list(w.report['long_vt_runs']).length;
    }

    // AF/AFL burden: only wears that know both window counts
    var af = 0, rhythm = 0, afUnknown = 0;
    for (final w in ws) {
      final a = _int(w.report['af_windows']), n = _int(w.report['rhythm_windows']);
      if (a == null || n == null) {
        afUnknown++;
        continue;
      }
      af += a;
      rhythm += n;
    }

    final alerts = <AiAlertRow>[
      for (final w in ws)
        for (final a in _list(w.report['alerts']))
          if (_list(a) case [final t, final String kind, final String severity, ...] when t is num && t.isFinite)
            AiAlertRow(w.wallTime(t.toDouble()), kind, severity),
    ]..sort((a, b) => a.at.compareTo(b.at));

    // the earliest example strip of each kind
    final byKind = <String, Recording>{};
    for (final s in strips) {
      final k = s.exampleKind;
      if (s.kind != 'example' || k == null) continue;
      final had = byKind[k];
      if (had == null || s.startedAt.isBefore(had.startedAt)) byKind[k] = s;
    }

    DateTime? from, to;
    AiWear? last;
    for (final w in ws) {
      if (from == null || w.startedAt.isBefore(from)) from = w.startedAt;
      if (to == null || w.end.isAfter(to)) {
        to = w.end;
        last = w;
      }
    }

    return AiPeriodReport._(
      wears: ws,
      unreadable: unreadable,
      from: from,
      to: to,
      lastInProgress: last?.state == WearState.inProgress,
      hoursAnalysed: sum((r) => _map(_map(r['analysis_hours'])?['rate'])?['analysed']),
      hoursMonitored: sum((r) => _map(_map(r['analysis_hours'])?['rate'])?['monitored']),
      pvc: sum((r) => _map(r['beats'])?['PVC']),
      burden: allBeats == 0 ? null : Burden(pvcBeats / allBeats, tierOf(pvcBeats / allBeats)),
      burdenUnknown: burdenUnknown,
      highestDay: highestDay,
      peakHour: peakHour,
      couplets: sum((r) => r['couplets']),
      triplets: sum((r) => r['triplets']),
      nsvt: sum((r) => r['nsvt']),
      nsvtLongestBeats: longest,
      nsvtFastestBpm: fastest,
      sustainedVt: sustained,
      bigeminy: sum((r) => r['bigeminy_episodes']),
      trigeminy: sum((r) => r['trigeminy_episodes']),
      pac: sum((r) => r['pac_count']),
      afBurden: rhythm == 0 ? null : af / rhythm,
      afUnknown: afUnknown,
      afMinutes: sum((r) => r['af_minutes']),
      alerts: alerts,
      smallSignal: ws.any((w) => w.report['small_signal'] == true),
      baselineWide: ws.any((w) => w.report['baseline_wide'] == true),
      strips: byKind,
    );
  }

  /// The wears, earliest first.
  final List<AiWear> wears;
  final int unreadable;

  /// The time covered: the first wear's start to the last wear's end. Null
  /// when there is no wear.
  final DateTime? from;
  final DateTime? to;

  /// The wear that ends last is still going on.
  final bool lastInProgress;

  final Summed hoursAnalysed;
  final Summed hoursMonitored;

  final Summed pvc;

  /// PVC over N + PAC + PVC, summed; null when there are no beats.
  final Burden? burden;

  /// Wears left out of [burden] because a beat count was not known.
  final int burdenUnknown;

  /// The highest day (a wear day, of 200 beats or more) and the highest
  /// hour, each with its tier as the decision layer gave it.
  final Burden? highestDay;
  final Burden? peakHour;

  final Summed couplets;
  final Summed triplets;
  final Summed nsvt;

  /// The longest NSVT run (beats) and the fastest (bpm); null when none.
  final int? nsvtLongestBeats;
  final double? nsvtFastestBpm;

  /// Runs of 30 s or more.
  final int sustainedVt;

  final Summed bigeminy;
  final Summed trigeminy;
  final Summed pac;

  /// AF windows over rhythm windows, summed; null when there are no rhythm
  /// windows.
  final double? afBurden;
  final int afUnknown;
  final Summed afMinutes;

  /// Every alert of the wears, earliest first.
  final List<AiAlertRow> alerts;

  /// Some wear had a small signal, or a wide baseline beat.
  final bool smallSignal;
  final bool baselineWide;

  /// The earliest example strip of each kind that has one.
  final Map<String, Recording> strips;

  bool get isEmpty => wears.isEmpty;

  /// Wears whose analysis is still going on, or stopped with an error.
  List<AiWear> get inProgress => [for (final w in wears) if (w.state == WearState.inProgress) w];
  List<AiWear> get stopped => [for (final w in wears) if (w.state == WearState.error) w];

  /// A kind's count, for its example-strip row.
  Summed countOf(String kind) => switch (kind) {
        'PVC' => pvc,
        'PAC' => pac,
        'couplet' => couplets,
        'triplet' => triplets,
        'NSVT' => nsvt,
        'bigeminy' => bigeminy,
        'trigeminy' => trigeminy,
        _ => const Summed(0),
      };

  StripState stripState(String kind) {
    if (strips.containsKey(kind)) return StripState.ready;
    final c = countOf(kind);
    return c.value == 0 && c.known ? StripState.none : StripState.notYet;
  }

  /// [f] as a percent with one decimal ('9.3'); null for null.
  static String? percent(double? f) => f == null ? null : ((f * 1000).round() / 10).toStringAsFixed(1);

  /// The decision layer's tier of a burden: the highest it reaches, or ''.
  static String tierOf(double f) {
    var name = '';
    for (final MapEntry(:key, :value) in pvcBurden.entries) {
      if (f >= value) name = key;
    }
    return name;
  }

  /// A tier as shown: '≥5%' for 'info', and so on; null for none.
  static String? tierMark(String tier) {
    final v = pvcBurden[tier];
    return v == null ? null : '≥${(v * 100).round()}%';
  }
}

Map<String, Object?>? _map(Object? v) => v is Map ? v.cast<String, Object?>() : null;
List<Object?> _list(Object? v) => v is List ? v : const [];
int? _int(Object? v) => v is num && v.isFinite ? v.round() : null;
double? _double(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

/// Reads a patient's wears and their example strips for a period.
class AiReportRepository {
  AiReportRepository({FirebaseFirestore? db}) : _db = db ?? FirebaseFirestore.instance;

  final FirebaseFirestore _db;

  /// How far before the period's start a wear may have started and still be
  /// read. A known limit: an older wear that still overlaps is left out.
  static const lookBack = Duration(days: 30);

  /// whereIn takes at most 30 values.
  static const _chunk = 30;

  Future<AiWearLoad> load(String uid, ReportPeriod p) async {
    final user = _db.collection('users').doc(uid);
    final snap = await user
        .collection('aiReports')
        .where('startedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(p.startInstant.subtract(lookBack)))
        .where('startedAt', isLessThan: Timestamp.fromDate(p.endInstant))
        .get();

    final wears = <AiWear>[];
    var unreadable = 0;
    for (final d in snap.docs) {
      final w = AiWear.fromDoc(d.id, d.data());
      if (w != null) {
        if (w.overlaps(p.startInstant, p.endInstant)) wears.add(w);
        continue;
      }
      // not readable: counted when its own times put it in the period
      final started = (d.data()['startedAt'] as Timestamp).toDate();
      final at = d.data()['atSec'];
      final end = started.add(_seconds(at is num && at.isFinite && at >= 0 ? at.toDouble() : 0));
      if (started.isBefore(p.endInstant) && (end.isAfter(p.startInstant) || !started.isBefore(p.startInstant))) {
        unreadable++;
      }
    }

    final strips = <Recording>[];
    final ids = [for (final w in wears) w.sessionId];
    for (var i = 0; i < ids.length; i += _chunk) {
      final chunk = ids.sublist(i, (i + _chunk).clamp(0, ids.length));
      final s = await user.collection('recordings').where('sessionId', whereIn: chunk).get();
      for (final d in s.docs) {
        if (d.data()['kind'] != 'example') continue;
        try {
          strips.add(Recording.fromDoc(d.id, d.data()));
        } on Object {
          // a document not of the shape onRecordingUploaded writes: no strip
        }
      }
    }
    return AiWearLoad(wears: wears, unreadable: unreadable, strips: strips);
  }
}
