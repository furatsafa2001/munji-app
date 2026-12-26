import 'package:flutter/material.dart';

import '../services/ecg_capture.dart';
import '../services/recording_pdf.dart';
import '../theme/munji_theme.dart';

/// A whole recording on ECG paper, a few seconds per row, the way a
/// printed strip reads: one large square is 0.2 s across (25 mm/s).
///
/// The vertical scale follows the PDF's rules ([EcgScale]): each row is
/// drawn around the median of its samples, at the largest of 10 and 5 mm/mV
/// at which every sample of the recording fits its row ([gainOf]). Only if
/// none does is a sample drawn on the row's edge, with a red tick there: the
/// paper never pretends to fit a spike that it cut.
///
/// A strip may have gaps: there the trace breaks, under a light grey band,
/// labelled [noSignalLabel] where the band is wide enough. Where a lead was
/// off the trace is grey, under a band labelled [leadOffLabel].
class EcgPaper extends StatelessWidget {
  const EcgPaper({
    super.key,
    required this.data,
    required this.noSignalLabel,
    required this.leadOffLabel,
    this.secondsPerRow = 2.5,
  });

  final EcgRecordingData data;
  final String noSignalLabel;
  final String leadOffLabel;

  /// Fewer seconds per row means bigger squares. 2.5 s on a phone gives
  /// squares twice the size of the old 5 s rows, readable without zooming;
  /// EcgZoomScreen goes further with pinch-to-zoom.
  final double secondsPerRow;

  /// A row is six large squares tall, as on paper 30 mm.
  static const double rowMm = 30;

  /// The label's size on a band, in logical pixels.
  static const double bandFontPx = 9;

  /// The gain the paper draws [data] at, in mm/mV.
  static double gainOf(EcgRecordingData data, {double secondsPerRow = 2.5}) => EcgScale.chooseGain(
        data: data,
        perRow: (data.sampleRateHz * secondsPerRow).round(),
        rowMm: rowMm,
        gains: EcgScale.standardGains,
      );

  @override
  Widget build(BuildContext context) {
    final perRow = (data.sampleRateHz * secondsPerRow).round();
    final rows = (data.samples.length / perRow).ceil();
    final gain = gainOf(data, secondsPerRow: secondsPerRow);
    // the paper reads left to right; a label reads in the screen's language
    final labelDirection = Directionality.of(context);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: LayoutBuilder(builder: (context, c) {
        final width = c.maxWidth;
        final big = width / (secondsPerRow / 0.2);
        final h = big * rowMm / 5;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rows; r++) ...[
              Row(
                children: [
                  Text('${_sec(r * secondsPerRow)}s',
                      style: MunjiText.small.copyWith(fontSize: 10)),
                ],
              ),
              const SizedBox(height: 2),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  height: h,
                  child: _row(
                    from: r * perRow,
                    to: ((r + 1) * perRow).clamp(0, data.samples.length),
                    perRow: perRow,
                    gain: gain,
                    width: width,
                    labelDirection: labelDirection,
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ],
        );
      }),
    );
  }

  Widget _row({
    required int from,
    required int to,
    required int perRow,
    required double gain,
    required double width,
    required TextDirection labelDirection,
  }) {
    final paint = CustomPaint(
      size: Size.infinite,
      painter: _RowPainter(data: data, from: from, to: to, perRow: perRow, mmPerMv: gain),
    );
    final labels = <Widget>[];
    for (final b in EcgScale.bands(data, from, to)) {
      final text = b.kind == BandKind.noSignal ? noSignalLabel : leadOffLabel;
      final x = (b.first - from) / perRow * width;
      final w = (b.last + 1 - b.first) / perRow * width;
      if (w < EcgScale.labelWidth(text, bandFontPx)) continue;
      labels.add(Positioned(
        left: x,
        top: 2,
        width: w,
        child: Directionality(
          textDirection: labelDirection,
          child: Text(text,
              textAlign: TextAlign.center,
              maxLines: 1,
              style: MunjiText.small.copyWith(fontSize: bandFontPx, color: const Color(0xFF5B6773))),
        ),
      ));
    }
    return labels.isEmpty ? paint : Stack(children: [Positioned.fill(child: paint), ...labels]);
  }
}

String _sec(double s) =>
    s == s.roundToDouble() ? s.toStringAsFixed(0) : s.toStringAsFixed(1);

/// The recording full screen, pinch to zoom up to 6x and drag to move.
/// For reading details (P waves, QRS width) on a phone.
class EcgZoomScreen extends StatelessWidget {
  const EcgZoomScreen({
    super.key,
    required this.data,
    required this.title,
    required this.noSignalLabel,
    required this.leadOffLabel,
  });
  final EcgRecordingData data;
  final String title;
  final String noSignalLabel;
  final String leadOffLabel;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MunjiColors.surface,
      appBar: AppBar(
        backgroundColor: MunjiColors.surface,
        surfaceTintColor: MunjiColors.surface,
        title: Text(title, style: MunjiText.h3),
      ),
      body: LayoutBuilder(builder: (context, c) {
        // wider than the screen so the starting view is already larger
        final width = c.maxWidth < 700 ? 700.0 : c.maxWidth;
        return InteractiveViewer(
          constrained: false,
          minScale: 0.5,
          maxScale: 6,
          boundaryMargin: const EdgeInsets.all(40),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: SizedBox(
              width: width,
              child: EcgPaper(
                data: data,
                noSignalLabel: noSignalLabel,
                leadOffLabel: leadOffLabel,
                secondsPerRow: 2.5,
              ),
            ),
          ),
        );
      }),
    );
  }
}

class _RowPainter extends CustomPainter {
  _RowPainter({
    required this.data,
    required this.from,
    required this.to,
    required this.perRow,
    required this.mmPerMv,
  });

  final EcgRecordingData data;
  final int from;
  final int to;
  final int perRow;
  final double mmPerMv;

  static const _noSignalBand = Color(0xFFE3E6EA);
  static const _leadOffBand = Color(0xFFF0F1F3);
  static const _leadOffTrace = Color(0xFF9AA4AE);
  static const _tickRed = Color(0xFFD0021B);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFFFFFBFB));
    final big = size.width / (perRow / data.sampleRateHz / 0.2);
    final small = big / 5;
    final minor = Paint()
      ..color = const Color(0xFFF6DCDC)
      ..strokeWidth = 0.6;
    final major = Paint()
      ..color = const Color(0xFFE9AEAE)
      ..strokeWidth = 1;
    var i = 0;
    for (var x = 0.0; x <= size.width + 0.1; x += small, i++) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), i % 5 == 0 ? major : minor);
    }
    i = 0;
    for (var y = size.height; y >= -0.1; y -= small, i++) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), i % 5 == 0 ? major : minor);
    }

    if (to <= from) return;
    double xOf(num k) => (k - from) / perRow * size.width;

    // under the trace: a light grey band where there is no signal or a
    // lead was off
    for (final b in EcgScale.bands(data, from, to)) {
      canvas.drawRect(
        Rect.fromLTRB(xOf(b.first), 0, xOf(b.last + 1), size.height),
        Paint()..color = b.kind == BandKind.noSignal ? _noSignalBand : _leadOffBand,
      );
    }

    // heights in mm above the row's bottom, as in the PDF; one mm is a
    // small square
    final rowMm = EcgPaper.rowMm;
    final baseMv = EcgScale.baseline(data, from, to);
    double yOf(int k) =>
        size.height -
        EcgScale.drawnY(
                EcgScale.sampleY(mv: data.mvAt(k), baselineMv: baseMv, mmPerMv: mmPerMv, rowMm: rowMm),
                rowMm) *
            small;

    // the trace breaks where samples are missing and is grey where a lead
    // was off; a run right after another joins it
    for (final r in EcgScale.traceRuns(data, from, to)) {
      final joined = r.first > from && !data.isMissing(r.first - 1);
      final start = joined ? r.first - 1 : r.first;
      final path = Path()..moveTo(xOf(start), yOf(start));
      for (var k = start + 1; k <= r.last; k++) {
        path.lineTo(xOf(k), yOf(k));
      }
      if (r.first == r.last && !joined) path.lineTo(xOf(r.first) + 0.5, yOf(r.first));
      canvas.drawPath(
        path,
        Paint()
          ..color = r.leadOff ? _leadOffTrace : MunjiColors.ink
          ..strokeWidth = 1.3
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round,
      );
    }

    // a short red tick at the edge for each run drawn on it
    final tick = Paint()
      ..color = _tickRed
      ..strokeWidth = 2;
    for (final r in EcgScale.cutRuns(
        data: data, from: from, to: to, baselineMv: baseMv, mmPerMv: mmPerMv, rowMm: rowMm)) {
      final x = xOf((r.first + r.last) / 2);
      final edge = r.edge == RowEdge.top ? 0.0 : size.height;
      final inward = r.edge == RowEdge.top ? 2.5 * small : -2.5 * small;
      canvas.drawLine(Offset(x, edge), Offset(x, edge + inward), tick);
    }
  }

  @override
  bool shouldRepaint(_RowPainter old) =>
      old.data != data || old.from != from || old.mmPerMv != mmPerMv;
}
