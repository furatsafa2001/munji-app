import 'ai_signal.dart';
import 'decision_layer.dart';
import 'patch_on.dart';
import 'rate_rules.dart' show BeatUpdate, RateReport, pyRoundTo;

/// One call to the decision layer, as app_reference.py _call keeps it: [t]
/// rounded to 6 decimals, the method's Python [name], and [held]: the
/// decision layer's priority hold before the call (priorityHold) for
/// on_rate, on_beat_check and flush, null for the others.
typedef AiCall = ({double t, String name, bool? held});

/// One alert and the app's time when it could have it (AppAlert.at, s).
typedef AiAlert = ({Alert alert, double at});

/// One recording request and the app's time when it was taken (s).
typedef AiRecording = ({double at, RecordingRequest request});

/// The decision layer's calls of munji_ai/inference/app_reference.py
/// AppReference (8-5) on what an [AiSignal] hands on: _patch_on,
/// _beat_window, _beat_window_no_data, _shockable, _rate, _rate_no_data,
/// _fast_narrow_events, _rhythm, the end of finish, _call and
/// _take_recordings, on one [DecisionLayer] (the default config, as
/// AppReference(models, None)).
///
/// It keeps, as _call does: [calls], each call in order; [alerts], each
/// alert with the app's time of the call that sent it; [recordings], each
/// recording request with the app's time it was taken. [report] is the
/// decision layer's (the reference's "reference" key says how it ran, not
/// an answer, and is not here).
class AiCalls implements AiCallSink {
  /// [dl]: the decision layer (default: DecisionLayer()). [keepCalls] false
  /// (L2a, the app's session): [calls] stays empty and the hold is not
  /// read; the decision layer gets the same calls. [onAlert] and
  /// [onRecording] (L2b.1, the app's session): each alert and each
  /// recording request goes there at once, the moment the decision layer
  /// returns it, and is not kept in [alerts] and [recordings]; unset, they
  /// are kept as before.
  AiCalls({
    DecisionLayer? dl,
    this.keepCalls = true,
    this.onAlert,
    this.onRecording,
  }) : dl = dl ?? DecisionLayer();

  final DecisionLayer dl;

  /// Whether [calls] keeps each call (L2a).
  final bool keepCalls;

  /// Where each alert goes at once, in place of [alerts] (L2b.1).
  final void Function(AiAlert alert)? onAlert;

  /// Where each recording request goes at once, in place of [recordings]
  /// (L2b.1).
  final void Function(AiRecording recording)? onRecording;

  /// Each call, in order (calls, with the trace's held); empty when
  /// [keepCalls] is false.
  final List<AiCall> calls = [];

  /// Each alert with its at (alerts); empty with [onAlert].
  final List<AiAlert> alerts = [];

  /// Each recording request with its at (recordings); empty with
  /// [onRecording].
  final List<AiRecording> recordings = [];

  /// report() of the decision layer.
  Map<String, Object?> report() => dl.report();

  /// _patch_on: on_patch_template(T, qrs), then set_baseline(is_wide,
  /// p_wide).
  @override
  void patchOn(double t, double at, PatchOnSearch record) {
    _call('on_patch_template', t, at, () {
      return dl.onPatchTemplate(t, record.qrsMv);
    });
    _call('set_baseline', t, at, () {
      dl.setBaseline(record.wide!, record.pWide);
      return const [];
    });
  }

  /// _beat_window and _beat_window_no_data: on_beats(T, beats, usable);
  /// with a comparator row, on_template_beats(T, (time, unlike, plausible),
  /// usable, lead_off); then on_beat_check(update). A window with a sample
  /// missing has no beats and usable false.
  @override
  void beatWindow(
    double at,
    BeatRow row,
    ComparatorRow? comparator,
    BeatUpdate update,
    bool? leadOff,
  ) {
    final t = row.t;
    _call('on_beats', t, at, () {
      return dl.onBeats(t, [
        for (final (peak, c) in row.beats) (peak / AiSignal.fs, c),
      ], usable: row.usable);
    });
    if (comparator != null) {
      _call('on_template_beats', t, at, () {
        return dl.onTemplateBeats(
          t,
          [
            for (final b in comparator.beats)
              (b.peak / AiSignal.fs, b.unlike, b.plausible),
          ],
          usable: row.usable,
          leadOff: leadOff,
        );
      });
    }
    _call('on_beat_check', t, at, () => dl.onBeatCheck(update));
  }

  /// _shockable: on_shockable(T, p, rep, usable, lead_off, p_vt, no_data);
  /// p NaN when a sample is missing; of rep the decision layer reads its
  /// bpm.
  @override
  void shockable(double at, ShockRow row, RateReport? report) {
    _call('on_shockable', row.t, at, () {
      return dl.onShockable(
        row.t,
        row.p ?? double.nan,
        rateBpm: report?.bpm,
        usable: row.usable,
        leadOff: row.leadOff,
        pVt: row.pVt,
        noData: row.noData,
      );
    });
  }

  /// _rate and _rate_no_data: on_rate(T, rep, usable, lead_off, complete),
  /// complete false when a sample is missing (rep null then).
  @override
  void rate(double at, RateRow row) {
    _call('on_rate', row.t, at, () {
      return dl.onRate(
        row.t,
        row.report,
        usable: row.usable,
        leadOff: row.leadOff,
        complete: row.noData == null,
      );
    });
  }

  /// _fast_narrow_events: on_fast_narrow([e], usable, lead_off); the call's
  /// t is the event's.
  @override
  void fastNarrow(double at, FastNarrowRow row) {
    _call('on_fast_narrow', row.event.t, at, () {
      return dl.onFastNarrow(
        [row.event],
        usable: row.usable,
        leadOff: row.leadOff,
      );
    });
  }

  /// _rhythm: on_rhythm(T, probs, usable, lead_off), probs NaN when a sample
  /// is missing.
  @override
  void rhythm(double at, RhythmRow row) {
    final p = row.p;
    _call('on_rhythm', row.t, at, () {
      return dl.onRhythm(
        row.t,
        p == null ? (double.nan, double.nan, double.nan) : (p[0], p[1], p[2]),
        usable: row.usable,
        leadOff: row.leadOff,
      );
    });
  }

  /// _take_recordings: take_recording_requests(), each kept with [at] (or
  /// to [onRecording]).
  @override
  void takeRecordings(double at) {
    final on = onRecording;
    for (final r in dl.takeRecordingRequests()) {
      on != null
          ? on((at: at, request: r))
          : recordings.add((at: at, request: r));
    }
  }

  /// The end of finish: on_beat_check(the flush) and flush() at [t], then
  /// _take_recordings.
  @override
  void end(double t, double at, BeatUpdate flush) {
    _call('on_beat_check', t, at, () => dl.onBeatCheck(flush));
    _call('flush', t, at, dl.flush);
    takeRecordings(at);
  }

  /// _call: the call kept (t rounded to 6 decimals, held before it for
  /// on_rate, on_beat_check and flush) when [keepCalls], then made; its
  /// alerts kept with [at] (or to [onAlert], as soon as the call returns).
  void _call(String name, double t, double at, List<Alert> Function() call) {
    if (keepCalls) {
      final held =
          name == 'on_rate' || name == 'on_beat_check' || name == 'flush'
          ? dl.priorityHold
          : null;
      calls.add((t: pyRoundTo(t, 6), name: name, held: held));
    }
    final on = onAlert;
    for (final a in call()) {
      on != null ? on((alert: a, at: at)) : alerts.add((alert: a, at: at));
    }
  }
}
