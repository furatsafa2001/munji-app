import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:printing/printing.dart';

import '../l10n/alert_strings.dart';
import '../services/ai_report_data.dart';
import '../services/ecg_capture.dart';
import '../services/history_data.dart';
import '../services/report_data.dart';
import '../services/report_pdf.dart';
import '../theme/munji_theme.dart';
import '../widgets/open_screen.dart';
import '../widgets/trend_chart.dart';
import 'history_screen.dart' show RecordingScreen;

/// Reports: pick a period (3 days, week, month, or custom), see the numbers
/// and trends for it, and export them as a PDF to share with a doctor.
///
/// Three days or less are shown hour by hour, longer periods day by day.
/// The numbers and trends come from the hourly and daily summaries. Under
/// them, the AI's rhythm analysis of the wears that overlap the period
/// (AiReportRepository), with one example strip per kind of finding, opened
/// read-only; the PDF carries the same.
class ReportsScreen extends StatefulWidget {
  ReportsScreen({
    super.key,
    required this.isArabic,
    required this.fullName,
    this.patientId,
    ReportRepository? repository,
    AiReportRepository? aiRepository,
    HistoryRepository? history,
    this.now,
  })  : repository = repository ?? ReportRepository(),
        aiRepository = aiRepository ?? AiReportRepository(),
        history = history ?? HistoryRepository();

  final bool isArabic;
  final String fullName;

  /// Whose reports. Null for the signed-in patient; a linked caregiver
  /// passes the patient's id (the rules let them read the summaries).
  final String? patientId;
  final ReportRepository repository;

  /// The AI's reports of the wears, and their example strips.
  final AiReportRepository aiRepository;

  /// Opens and downloads the example strips.
  final HistoryRepository history;

  /// Today, for the periods; the clock when null. Set by the tests.
  final DateTime? now;

  @override
  State<ReportsScreen> createState() => _ReportsScreenState();
}

class _ReportsScreenState extends State<ReportsScreen> {
  ReportRange _range = ReportRange.week;
  late ReportPeriod _period = ReportPeriod.of(_range, now: widget.now);
  Future<ReportSummary>? _future;
  Future<AiWearLoad>? _aiFuture;
  bool _exporting = false;

  _T get t => _T(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _future = _fetch();
    _aiFuture = _fetchAi();
  }

  String? get _uid => widget.patientId ?? FirebaseAuth.instance.currentUser?.uid;

  Future<ReportSummary>? _fetch() {
    final uid = _uid;
    if (uid == null) return null;
    return widget.repository.load(uid, _period);
  }

  Future<AiWearLoad>? _fetchAi() {
    final uid = _uid;
    if (uid == null) return null;
    return widget.aiRepository.load(uid, _period);
  }

  void _load() {
    // block body: an arrow here would hand setState the Future it assigns
    setState(() {
      _future = _fetch();
      _aiFuture = _fetchAi();
    });
  }

  Future<void> _pick(ReportRange r) async {
    if (r != ReportRange.custom) {
      setState(() {
        _range = r;
        _period = ReportPeriod.of(r, now: widget.now);
      });
      _load();
      return;
    }

    final today = Riyadh.dateOf(DateTime.now());
    final picked = await showDateRangePicker(
      context: context,
      firstDate: today.subtract(const Duration(days: 365)),
      lastDate: today,
      initialDateRange: DateTimeRange(start: _period.first, end: _period.last),
      helpText: t.pickRange,
      saveText: t.apply,
    );
    if (picked == null) return;
    setState(() {
      _range = ReportRange.custom;
      _period = ReportPeriod(
        DateTime.utc(picked.start.year, picked.start.month, picked.start.day),
        DateTime.utc(picked.end.year, picked.end.month, picked.end.day),
      );
    });
    _load();
  }

  Future<void> _export(ReportSummary s) async {
    setState(() => _exporting = true);
    try {
      // the analysis: a failure to load it is said in the PDF, and an
      // example strip that cannot be downloaded is drawn as its title alone
      AiPeriodReport? ai;
      var aiFailed = false;
      try {
        final load = await _aiFuture;
        if (load != null) {
          ai = AiPeriodReport.of(load.wears, unreadable: load.unreadable, strips: load.strips);
        }
      } catch (_) {
        aiFailed = true;
      }
      final strips = <String, EcgRecordingData?>{};
      for (final MapEntry(key: kind, value: rec) in ai?.strips.entries ?? const <MapEntry<String, Recording>>[]) {
        try {
          strips[kind] = await widget.history.load(rec);
        } catch (_) {
          strips[kind] = null;
        }
      }
      final bytes = await ReportPdf.build(
        summary: s,
        patientName: widget.fullName,
        arabic: widget.isArabic,
        ai: ai,
        aiFailed: aiFailed,
        stripData: strips,
      );
      final name = 'munji-report-${Riyadh.dayKey(s.period.first)}-${Riyadh.dayKey(s.period.last)}.pdf';
      await Printing.sharePdf(bytes: bytes, filename: name);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(t.exportFailed)));
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () async {
            _load();
            await _future;
          },
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
                MunjiSpace.lg, MunjiSpace.md, MunjiSpace.lg, MunjiSpace.xxl),
            children: [
              Row(
                children: [
                  // opened from a caregiver's patient screen, not a tab
                  if (widget.patientId != null)
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const BackButtonIcon(),
                      color: MunjiColors.ink,
                    ),
                  Expanded(
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: MunjiSpace.xs),
                      child: Text(
                        widget.patientId == null
                            ? t.title
                            : '${t.title} · ${widget.fullName}',
                        style: MunjiText.h1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: MunjiSpace.md),
              _rangePicker(),
              const SizedBox(height: MunjiSpace.sm),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: MunjiSpace.xs),
                child: Text(t.periodText(_period),
                    style: MunjiText.label.copyWith(color: MunjiColors.slate)),
              ),
              const SizedBox(height: MunjiSpace.lg),
              FutureBuilder<ReportSummary>(
                future: _future,
                builder: (context, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.only(top: 60),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  if (snap.hasError) return _message(Icons.cloud_off_rounded, t.loadFailed);
                  final s = snap.data!;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (s.isEmpty)
                        _message(Icons.insights_rounded, t.empty)
                      else
                        _content(s),
                      const SizedBox(height: MunjiSpace.lg),
                      _aiSection(),
                      const SizedBox(height: MunjiSpace.xl),
                      _exportArea(s),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _rangePicker() {
    final items = [
      (ReportRange.threeDays, t.threeDays),
      (ReportRange.week, t.week),
      (ReportRange.month, t.month),
      (ReportRange.custom, t.custom),
    ];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: MunjiColors.surface,
        borderRadius: BorderRadius.circular(MunjiRadius.pill),
        border: Border.all(color: const Color(0x1A00537A)),
      ),
      child: Row(
        children: [
          for (final (r, label) in items)
            Expanded(
              child: GestureDetector(
                onTap: () => _pick(r),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: _range == r ? MunjiColors.blue : Colors.transparent,
                    borderRadius: BorderRadius.circular(MunjiRadius.pill),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (r == ReportRange.custom) ...[
                        Icon(Icons.date_range_rounded,
                            size: 15,
                            color: _range == r ? Colors.white : MunjiColors.slate),
                        const SizedBox(width: 4),
                      ],
                      Text(label,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: _range == r ? Colors.white : MunjiColors.slate,
                          )),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _content(ReportSummary s) {
    final b = s.buckets;
    final hourly = s.period.hourly;
    String n(double? v) => v == null ? '--' : v.round().toString();
    final hours = s.monitoredMin / 60;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── the four numbers ──
        Row(
          children: [
            Expanded(
              child: _Stat(
                icon: Icons.favorite_rounded,
                label: t.avgHr,
                value: n(s.hrAvg),
                unit: 'BPM',
                sub: s.hrMin == null ? null : '${n(s.hrMin)} – ${n(s.hrMax)}',
              ),
            ),
            const SizedBox(width: MunjiSpace.sm),
            Expanded(
              child: _Stat(
                icon: Icons.show_chart_rounded,
                label: t.avgHrv,
                value: n(s.hrvAvg),
                unit: 'ms',
                sub: t.hrvFrom(s.hrvCount),
              ),
            ),
          ],
        ),
        const SizedBox(height: MunjiSpace.sm),
        Row(
          children: [
            Expanded(
              child: _Stat(
                icon: Icons.schedule_rounded,
                label: t.monitored,
                value: hours.toStringAsFixed(hours < 10 ? 1 : 0),
                unit: t.hoursUnit,
                sub: t.coverage((s.coverage * 100).round()),
              ),
            ),
            const SizedBox(width: MunjiSpace.sm),
            Expanded(
              child: _Stat(
                icon: Icons.monitor_heart_outlined,
                label: t.recordings,
                value: '${s.recordings}',
                sub: t.ecg30,
              ),
            ),
          ],
        ),
        const SizedBox(height: MunjiSpace.lg),

        // ── trends ──
        _ChartCard(
          title: t.hrTitle,
          subtitle: t.hrSub,
          child: TrendChart(
            values: [for (final x in b) x.hrAvg],
            low: [for (final x in b) x.hrMin],
            high: [for (final x in b) x.hrMax],
            color: MunjiColors.blue,
            xLabels: _xLabels(s),
          ),
        ),
        const SizedBox(height: MunjiSpace.md),
        _ChartCard(
          title: t.hrvTitle,
          subtitle: t.hrvSub,
          child: TrendChart(
            values: [for (final x in b) x.hrvAvg],
            color: MunjiColors.green,
            height: 110,
            xLabels: _xLabels(s),
          ),
        ),
        const SizedBox(height: MunjiSpace.md),
        _ChartCard(
          title: t.wearTitle,
          subtitle: hourly ? t.wearSubHourly : t.wearSubDaily,
          child: TrendChart(
            values: [
              for (final x in b) hourly ? x.monitoredMin.toDouble() : x.monitoredMin / 60
            ],
            bars: true,
            fixedMax: hourly ? 60 : 24,
            color: MunjiColors.blue500,
            height: 100,
            xLabels: _xLabels(s),
          ),
        ),
      ],
    );
  }

  /// The export button and the disclaimer. With no summary data, the button
  /// is there only when the period has an analysis to export.
  Widget _exportArea(ReportSummary s) {
    Widget area() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ElevatedButton.icon(
              onPressed: _exporting ? null : () => _export(s),
              icon: _exporting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.picture_as_pdf_rounded),
              label: Text(t.export),
            ),
            const SizedBox(height: MunjiSpace.md),
            Text(t.disclaimer, style: MunjiText.small.copyWith(fontSize: 11.5)),
          ],
        );
    if (!s.isEmpty) return area();
    return FutureBuilder<AiWearLoad>(
      future: _aiFuture,
      builder: (context, snap) =>
          (snap.data?.wears.isNotEmpty ?? false) ? area() : const SizedBox.shrink(),
    );
  }

  // ── the AI's rhythm analysis ──

  Widget _aiSection() {
    return Container(
      key: const Key('ai-section'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: MunjiColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0x1A00537A)),
      ),
      child: FutureBuilder<AiWearLoad>(
        future: _aiFuture,
        builder: (context, snap) {
          final head = Text(t.aiTitle, style: MunjiText.label);
          if (snap.connectionState != ConnectionState.done) {
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              head,
              const Padding(
                padding: EdgeInsets.all(MunjiSpace.md),
                child: Center(child: CircularProgressIndicator()),
              ),
            ]);
          }
          if (snap.hasError || snap.data == null) {
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              head,
              const SizedBox(height: MunjiSpace.sm),
              Text(t.aiLoadFailed, style: MunjiText.body),
            ]);
          }
          final load = snap.data!;
          final r = AiPeriodReport.of(load.wears, unreadable: load.unreadable, strips: load.strips);
          return _aiBody(head, r);
        },
      ),
    );
  }

  Widget _aiBody(Widget head, AiPeriodReport r) {
    final small = MunjiText.small.copyWith(fontSize: 12.5, color: MunjiColors.slate);
    Widget line(String text, {Key? key, TextStyle? style}) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text, key: key, style: style ?? small),
        );
    Widget sub(String text) => Padding(
          padding: const EdgeInsets.only(top: MunjiSpace.md, bottom: 4),
          child: Text(text, style: MunjiText.label.copyWith(fontSize: 14)),
        );

    if (r.isEmpty) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        head,
        const SizedBox(height: MunjiSpace.sm),
        Text(t.aiEmpty, key: const Key('ai-empty'), style: MunjiText.body),
        if (r.unreadable > 0) line(t.unreadable(r.unreadable)),
        const SizedBox(height: MunjiSpace.md),
        Text(t.aiNote, style: MunjiText.small.copyWith(fontSize: 11.5)),
      ]);
    }

    final rows = <(String, String)>[
      (t.pvc, t.summed(r.pvc)),
      (t.pvcBurden, t.burden(r.burden, r.burdenUnknown)),
      (t.highestDay, t.burden(r.highestDay, 0)),
      (t.peakHour, t.burden(r.peakHour, 0)),
      (t.couplets, t.summed(r.couplets)),
      (t.triplets, t.summed(r.triplets)),
      (t.nsvt, t.nsvtValue(r)),
      if (r.sustainedVt > 0) (t.sustainedVt, '${r.sustainedVt}'),
      (t.bigeminy, t.summed(r.bigeminy)),
      (t.trigeminy, t.summed(r.trigeminy)),
      (t.pac, t.summed(r.pac)),
      (t.af, t.afValue(r)),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        head,
        line(t.covered(r), key: const Key('ai-covered'), style: small.copyWith(color: MunjiColors.ink)),
        for (final w in r.inProgress) line(t.wearInProgress(w.end)),
        for (final w in r.stopped) line(t.wearError(w.end)),
        if (r.unreadable > 0) line(t.unreadable(r.unreadable)),
        line(t.hoursAnalysed(r), key: const Key('ai-hours'), style: small.copyWith(color: MunjiColors.ink)),
        const SizedBox(height: MunjiSpace.sm),
        for (final (label, value) in rows)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: Text(label, style: small)),
                const SizedBox(width: MunjiSpace.sm),
                Text(value,
                    key: Key('ai-row-$label'),
                    style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: MunjiColors.ink,
                        fontFeatures: [FontFeature.tabularFigures()])),
              ],
            ),
          ),
        sub(t.alerts),
        if (r.alerts.isEmpty) line(t.noAlerts),
        for (final a in r.alerts) line(t.alertLine(a), key: const Key('ai-alert')),
        sub(t.examples),
        for (final kind in exampleKinds) _stripRow(r, kind),
        if (r.smallSignal || r.baselineWide) sub(t.signalNotes),
        if (r.smallSignal) line(t.smallSignalNote, key: const Key('ai-small-signal')),
        if (r.baselineWide) line(t.baselineWideNote, key: const Key('ai-baseline-wide')),
        const SizedBox(height: MunjiSpace.md),
        Text(t.aiNote, key: const Key('ai-note'), style: MunjiText.small.copyWith(fontSize: 11.5)),
      ],
    );
  }

  Widget _stripRow(AiPeriodReport r, String kind) {
    final state = r.stripState(kind);
    final rec = r.strips[kind];
    final label = Text(t.stripKind(kind), style: MunjiText.small.copyWith(fontSize: 12.5, color: MunjiColors.slate));
    if (state != StripState.ready || rec == null) {
      return Padding(
        key: Key('strip-$kind'),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Expanded(child: label),
          Text(state == StripState.none ? t.stripNone : t.stripNotYet,
              style: MunjiText.small.copyWith(fontSize: 12.5)),
        ]),
      );
    }
    return InkWell(
      key: Key('strip-$kind'),
      onTap: () => openScreen<void>(
        context,
        (_) => RecordingScreen(
          recording: rec,
          isArabic: widget.isArabic,
          fullName: widget.fullName,
          repository: widget.history,
          readOnly: true,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Expanded(child: label),
          Text(t.when(rec.startedAt),
              style: MunjiText.small.copyWith(fontSize: 12.5, color: MunjiColors.blue, fontWeight: FontWeight.w700)),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, size: 18, color: MunjiColors.blue),
        ]),
      ),
    );
  }

  List<String> _xLabels(ReportSummary s) {
    final p = s.period;
    if (p.hourly) {
      if (p.days == 1) return ['00:00', '12:00', '23:00'];
      return [t.short(p.first), t.short(p.last)];
    }
    if (p.days <= 2) return [t.short(p.first), t.short(p.last)];
    final mid = p.first.add(Duration(days: p.days ~/ 2));
    return [t.short(p.first), t.short(mid), t.short(p.last)];
  }

  Widget _message(IconData icon, String text) => Padding(
        padding: const EdgeInsets.only(top: 40),
        child: Column(
          children: [
            Icon(icon, size: 40, color: MunjiColors.muted),
            const SizedBox(height: MunjiSpace.md),
            Text(text, style: MunjiText.body, textAlign: TextAlign.center),
          ],
        ),
      );
}

// ── pieces ─────────────────────────────────────────────────────────────────

class _Stat extends StatelessWidget {
  const _Stat({
    required this.icon,
    required this.label,
    required this.value,
    this.unit,
    this.sub,
  });

  final IconData icon;
  final String label;
  final String value;
  final String? unit;
  final String? sub;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: MunjiColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x1A00537A)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: MunjiColors.blue),
              const SizedBox(width: 6),
              Expanded(
                child: Text(label,
                    overflow: TextOverflow.ellipsis,
                    style: MunjiText.small.copyWith(
                        color: MunjiColors.slate, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      color: MunjiColors.ink,
                      fontFeatures: [FontFeature.tabularFigures()],
                    )),
                if (unit != null) ...[
                  const SizedBox(width: 4),
                  Text(unit!, style: MunjiText.small.copyWith(fontSize: 11.5)),
                ],
              ],
            ),
          ),
          if (sub != null)
            Text(sub!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MunjiText.small.copyWith(fontSize: 11.5)),
        ],
      ),
    );
  }
}

class _ChartCard extends StatelessWidget {
  const _ChartCard({required this.title, required this.subtitle, required this.child});

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: MunjiColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0x1A00537A)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: MunjiText.label),
          Text(subtitle, style: MunjiText.small.copyWith(fontSize: 11.5)),
          const SizedBox(height: MunjiSpace.md),
          child,
        ],
      ),
    );
  }
}

// ── strings ────────────────────────────────────────────────────────────────

class _T {
  const _T(this.ar);
  final bool ar;

  static const _monthsAr = [
    'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو',
    'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر'
  ];
  static const _monthsEn = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];

  String short(DateTime d) => '${d.day} ${(ar ? _monthsAr : _monthsEn)[d.month - 1]}';

  String periodText(ReportPeriod p) {
    final y = p.last.year;
    if (p.days == 1) return '${short(p.first)} $y';
    return '${short(p.first)} – ${short(p.last)} $y';
  }

  String get title => ar ? 'التقارير' : 'Reports';
  String get threeDays => ar ? '3 أيام' : '3 days';
  String get week => ar ? 'أسبوع' : 'Week';
  String get month => ar ? 'شهر' : 'Month';
  String get custom => ar ? 'مخصص' : 'Custom';
  String get pickRange => ar ? 'اختر الفترة' : 'Choose a period';
  String get apply => ar ? 'تطبيق' : 'Apply';

  String get avgHr => ar ? 'متوسط النبض' : 'Avg heart rate';
  String get avgHrv => ar ? 'متوسط HRV' : 'Avg HRV';
  String hrvFrom(int n) => n == 0
      ? (ar ? 'لا توجد تسجيلات' : 'No recordings')
      : (ar ? 'من $n تسجيل وقت الراحة' : 'From $n resting recordings');
  String get hrvSub => ar
      ? 'RMSSD (ms) من تسجيلات 30 ثانية وقت الراحة'
      : 'RMSSD (ms) from 30-second resting recordings';
  String get monitored => ar ? 'مدة المراقبة' : 'Monitored';
  String get hoursUnit => ar ? 'ساعة' : 'h';
  String coverage(int pct) => ar ? '$pct% من الفترة' : '$pct% of the period';
  String get recordings => ar ? 'تسجيلات ECG' : 'ECG recordings';
  String get ecg30 => ar ? '30 ثانية لكل تسجيل' : '30 s each';

  String get hrTitle => ar ? 'نبض القلب' : 'Heart rate';
  String get hrSub => ar ? 'المتوسط، والظل من الأدنى للأعلى (bpm)' : 'Average, shaded from min to max (bpm)';
  String get hrvTitle => ar ? 'تقلب النبض HRV' : 'Heart rate variability';
  String get wearTitle => ar ? 'وقت المراقبة' : 'Time monitored';
  String get wearSubHourly => ar ? 'دقائق في كل ساعة' : 'Minutes per hour';
  String get wearSubDaily => ar ? 'ساعات في كل يوم' : 'Hours per day';

  String get export => ar ? 'تصدير تقرير PDF' : 'Export PDF report';
  String get exportFailed => ar ? 'تعذّر إنشاء التقرير.' : 'Could not create the report.';
  String get loadFailed => ar ? 'تعذّر تحميل البيانات.' : 'Could not load the data.';
  String get empty => ar
      ? 'لا توجد بيانات في هذه الفترة.\nتُسجَّل البيانات كل ساعة أثناء اتصال اللاصقة.'
      : 'No data for this period.\nData is recorded every hour while the patch is connected.';
  String get disclaimer => ar
      ? 'للمتابعة فقط، وليس تشخيصًا طبيًا. شارك التقرير مع طبيبك لتفسيره.'
      : 'For monitoring only, not a diagnosis. Share the report with your doctor to interpret it.';

  // the AI's rhythm analysis (D1). Medical terms stay in English, with a
  // short Arabic word beside each in Arabic.

  String hm(DateTime t) {
    final r = t.toUtc().add(Riyadh.offset);
    return '${r.hour.toString().padLeft(2, '0')}:${r.minute.toString().padLeft(2, '0')}';
  }

  /// A wall time in Riyadh: '20 ديسمبر 08:00'.
  String when(DateTime t) => '${short(Riyadh.dateOf(t))} ${hm(t)}';

  String get aiTitle => ar ? 'تحليل النظم الآلي' : 'Automated rhythm analysis';
  String get aiEmpty => ar ? 'ما فيه تحليل في هذي الفترة' : 'No analysis in this period';
  String get aiLoadFailed => ar ? 'تعذّر تحميل التحليل.' : 'Could not load the analysis.';
  String get aiNote => ar
      ? 'هذا التحليل آلي ولم يراجعه فني تخطيط قلب. للمراقبة فقط، وليس تشخيصًا.'
      : 'Automated analysis, not reviewed by an ECG technician. For monitoring only, not a diagnosis.';

  String covered(AiPeriodReport r) {
    final tail = r.lastInProgress ? (ar ? '، مستمرة' : ', in progress') : '';
    return ar
        ? 'الوقت المشمول: من ${when(r.from!)} إلى ${when(r.to!)}$tail'
        : 'Time covered: ${when(r.from!)} to ${when(r.to!)}$tail';
  }

  String wearInProgress(DateTime at) => ar
      ? 'لبسة مستمرة، التحليل لين ${when(at)}'
      : 'A wear in progress, analysed up to ${when(at)}';
  String wearError(DateTime at) => ar
      ? 'توقف التحليل بخطأ ${when(at)}، والعدّ لين هذا الوقت محسوب'
      : 'The analysis stopped with an error at ${when(at)}; its counts up to then are included';

  String unreadable(int n) {
    if (!ar) return n == 1 ? 'One wear could not be read' : '$n wears could not be read';
    if (n == 1) return 'تعذر قراءة لبسة واحدة';
    if (n == 2) return 'تعذر قراءة لبستين';
    return n <= 10 ? 'تعذر قراءة $n لبسات' : 'تعذر قراءة $n لبسة';
  }

  String _num(num v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);

  String _unknown(int n) => n == 0
      ? ''
      : (ar ? ' (غير معروف في ${n == 1 ? 'لبسة واحدة' : '$n لبسات'})' : ' (not known in $n ${n == 1 ? 'wear' : 'wears'})');

  String hoursAnalysed(AiPeriodReport r) {
    final unknown = r.hoursAnalysed.unknown > r.hoursMonitored.unknown
        ? r.hoursAnalysed.unknown
        : r.hoursMonitored.unknown;
    return ar
        ? 'الساعات المحللة: ${_num(r.hoursAnalysed.value)} من ${_num(r.hoursMonitored.value)}${_unknown(unknown)}'
        : 'Hours analysed: ${_num(r.hoursAnalysed.value)} of ${_num(r.hoursMonitored.value)}${_unknown(unknown)}';
  }

  String summed(Summed s) => '${_num(s.value)}${_unknown(s.unknown)}';

  /// '9.3% ≥5%', or '—' with no beats.
  String burden(Burden? b, int unknown) {
    if (b == null) return '—${_unknown(unknown)}';
    final mark = b.mark;
    return '${b.percent}%${mark == null ? '' : '  $mark'}${_unknown(unknown)}';
  }

  String nsvtValue(AiPeriodReport r) {
    final parts = [
      summed(r.nsvt),
      if (r.nsvtLongestBeats != null) ar ? 'أطول ${r.nsvtLongestBeats} ضربات' : 'longest ${r.nsvtLongestBeats} beats',
      if (r.nsvtFastestBpm != null) ar ? 'أسرع ${_num(r.nsvtFastestBpm!.round())} bpm' : 'fastest ${_num(r.nsvtFastestBpm!.round())} bpm',
    ];
    return parts.join(' · ');
  }

  String afValue(AiPeriodReport r) {
    final pct = AiPeriodReport.percent(r.afBurden);
    final min = '${_num(r.afMinutes.value.round())} ${ar ? 'دقيقة' : 'min'}${_unknown(r.afMinutes.unknown)}';
    return '${pct == null ? '—' : '$pct%'}${_unknown(r.afUnknown)} · $min';
  }

  String get pvc => ar ? 'PVC (ضربات بطينية مبكرة)' : 'PVC';
  String get pvcBurden => ar ? 'PVC burden (نسبة الضربات البطينية)' : 'PVC burden';
  String get highestDay => ar ? 'أعلى يوم' : 'Highest day';
  String get peakHour => ar ? 'أعلى ساعة' : 'Peak hour';
  String get couplets => ar ? 'Couplets (ضربتين متتاليتين)' : 'Couplets';
  String get triplets => ar ? 'Triplets (ثلاث ضربات متتالية)' : 'Triplets';
  String get nsvt => ar ? 'NSVT (تسرّع بطيني قصير)' : 'NSVT';
  String get sustainedVt => ar ? 'Sustained VT (تسرّع بطيني 30 ثانية أو أكثر)' : 'Sustained VT (30 s or more)';
  String get bigeminy => ar ? 'Bigeminy (نوبات تناوب ثنائي)' : 'Bigeminy episodes';
  String get trigeminy => ar ? 'Trigeminy (نوبات تناوب ثلاثي)' : 'Trigeminy episodes';
  String get pac => ar ? 'PAC (ضربات أذينية مبكرة)' : 'PAC';
  String get af => ar ? 'AF/AFL (رجفان أو رفرفة أذينية)' : 'AF/AFL';

  String get alerts => ar ? 'التنبيهات' : 'Alerts';
  String get noAlerts => ar ? 'لا توجد تنبيهات' : 'No alerts';

  /// '20 ديسمبر 20:00 · توقف قصير في النبض (pause)': AlertStrings' name and
  /// the kind code, as the recording PDF titles an alert strip.
  String alertLine(AiAlertRow a) {
    final tier = alertKinds[a.kind]?.tier ?? _tierOfSeverity(a.severity);
    return '${when(a.at)} · ${AlertStrings(ar).forPatient(a.kind, tier)} (${a.kind})';
  }

  static AlertTier _tierOfSeverity(String s) => switch (s) {
        'critical' => AlertTier.emergent,
        'warning' => AlertTier.urgent,
        _ => AlertTier.tech,
      };

  String get examples => ar ? 'مقاطع نموذجية' : 'Example strips';
  String get stripNone => ar ? 'لا يوجد' : 'None';
  String get stripNotYet => ar ? 'المقطع لسا ما وصل' : 'Strip not received yet';
  String stripKind(String kind) => switch (kind) {
        'PVC' => pvc,
        'PAC' => pac,
        'couplet' => ar ? 'Couplet (ضربتين متتاليتين)' : 'Couplet',
        'triplet' => ar ? 'Triplet (ثلاث ضربات متتالية)' : 'Triplet',
        'NSVT' => nsvt,
        'bigeminy' => ar ? 'Bigeminy (تناوب ثنائي)' : 'Bigeminy',
        'trigeminy' => ar ? 'Trigeminy (تناوب ثلاثي)' : 'Trigeminy',
        _ => kind,
      };

  String get signalNotes => ar ? 'ملاحظات على الإشارة' : 'Signal notes';
  String get smallSignalNote => ar
      ? 'الإشارة صغيرة في جزء من التسجيل، والعدّ قد يكون أقل دقة'
      : 'The signal was small in part of the recording, so the counts may be less accurate';
  String get baselineWideNote => ar
      ? 'شكل النبض الأساسي عريض، وعدّ الضربات البطينية قد يكون أقل دقة'
      : 'The usual beat is wide, so the count of ventricular beats may be less accurate';
}
