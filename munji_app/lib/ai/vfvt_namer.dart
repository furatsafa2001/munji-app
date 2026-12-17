import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// The VF-or-VT namer of munji-ai (munji_ai/models/vfvt_namer.py,
/// exports/vfvt_namer.json): P(VT) against VF for one 5 s window that
/// ShockableNet called shockable, from ten published measures of the
/// window (munji_ai/features/vfvt.py) and a fitted pipeline read from the
/// JSON: mean imputation, standard scaling, logistic regression.
///
///   v_i   = x_i, or fill_i when x_i is missing (not finite)
///   z_i   = (v_i - mean_i) / scale_i
///   P(VT) = 1 / (1 + exp(-(intercept + sum_i coef_i * z_i)))
///
/// Its input is pp.normalize's z in double (GateFramer.normalize64), as
/// app_reference.py _shockable passes it, not the model's float32 input.
/// It runs only where P(shockable) reaches DecisionConfig.shockThreshold.
/// It gives a probability and nothing else: naming the alert (VF at 0.1 or
/// less, VT at 0.9 or more, shadow mode) is the decision layer's.
class VfvtNamer {
  VfvtNamer._(this.fill, this.mean, this.scale, this.coef, this.intercept);

  /// As VFVTNamer.__init__: the ten names in [featureNames] order; fill,
  /// mean, scale and coef ten finite numbers each; every scale positive;
  /// a finite intercept. [params] is the JSON's "pipeline", or the whole
  /// JSON (its "pipeline" is read), as VFVTNamer.load reads it.
  factory VfvtNamer.fromJson(Map<String, dynamic> params) {
    final p = (params['pipeline'] ?? params) as Map<String, dynamic>;
    final names = [for (final v in (p['features'] ?? const []) as List) v];
    if (names.length != featureNames.length ||
        [for (var i = 0; i < names.length; i++) names[i] == featureNames[i]]
            .contains(false)) {
      throw ArgumentError(
        'this namer reads $names; features() computes $featureNames',
      );
    }
    Float64List vector(String k) {
      final raw = (p[k] ?? const []) as List;
      if (raw.length != featureNames.length ||
          raw.any((v) => v is! num || !v.toDouble().isFinite)) {
        throw ArgumentError('$k: needs ${featureNames.length} finite numbers');
      }
      return Float64List.fromList([for (final v in raw) (v as num).toDouble()]);
    }

    final fill = vector('fill');
    final mean = vector('mean');
    final scale = vector('scale');
    final coef = vector('coef');
    if (scale.any((v) => v <= 0)) {
      throw ArgumentError('scale: every value must be positive');
    }
    final b = p['intercept'];
    if (b is! num || !b.toDouble().isFinite) {
      throw ArgumentError('intercept: needs a finite number');
    }
    return VfvtNamer._(fill, mean, scale, coef, b.toDouble());
  }

  static const String asset = 'assets/models/vfvt_namer.json';

  /// The namer from the app's assets.
  static Future<VfvtNamer> fromAsset() async => VfvtNamer.fromJson(
    jsonDecode(await rootBundle.loadString(asset)) as Map<String, dynamic>,
  );

  /// features/vfvt.py FEATURE_NAMES: the order of [features] and of the
  /// pipeline's vectors.
  static const List<String> featureNames = [
    'lz_complexity',
    'perm_entropy',
    'spectral_entropy',
    'dominant_hz',
    'concentration',
    'periodicity',
    'kurtosis',
    'skewness',
    'zero_crossings',
    'bpm_signal',
  ];

  final Float64List fill, mean, scale, coef;
  final double intercept;

  /// P(VT) of one normalised window (GateFramer.normalize64).
  double pVt(Float64List window) => pVtFromFeatures(features(window));

  /// P(VT) from the ten measures ([featureNames] order; NaN when missing).
  double pVtFromFeatures(Float64List f) {
    var s = 0.0;
    for (var i = 0; i < featureNames.length; i++) {
      final v = f[i].isFinite ? f[i] : fill[i];
      s += (v - mean[i]) / scale[i] * coef[i];
    }
    return 1.0 / (1.0 + math.exp(-(intercept + s)));
  }

  /// features/vfvt.py's sample rate: config.TARGET_FS.
  static const int fs = 250;

  /// The ten measures of one window, in [featureNames] order; NaN where one
  /// is not measurable (bpm_signal under 3 peaks), as features/vfvt.py
  /// features(). Each is written out as exports/vfvt_namer.json
  /// "features" describes it, step by step.
  static Float64List features(Float64List x) {
    final n = x.length;
    // np.mean and np.std (x.std(): divisor n), numpy's sums
    final m = _mean(x);
    final sq = Float64List(n);
    for (var i = 0; i < n; i++) {
      sq[i] = (x[i] - m) * (x[i] - m);
    }
    final sd = math.sqrt(_mean(sq));
    final z = Float64List(n);
    for (var i = 0; i < n; i++) {
      z[i] = (x[i] - m) / (sd + 1e-8);
    }
    final w = _welch(z);
    final moments = _moments(z);
    return Float64List.fromList([
      _lempelZiv(z),
      _permutationEntropy(z),
      w[0],
      w[1],
      w[2],
      _periodicity(z),
      moments[0],
      moments[1],
      _zeroCrossings(z),
      _bpm(x),
    ]);
  }

  static double _log2(num v) => math.log(v) / math.ln2;

  /// np.mean: numpy's sum of the values (its pairwise_sum, [_sum]) over n.
  static double _mean(Float64List v) => _sum(v, 0, v.length) / v.length;

  /// numpy's pairwise_sum (numpy/_core/src/umath/loops_utils.h), as
  /// np.add.reduce adds a contiguous float64 array: under 8 values one by
  /// one; up to 128 in 8 running sums, then the rest one by one; above
  /// that, split at half (rounded down to a multiple of 8) and the two
  /// halves added. Not a plain running sum: where the values cancel, the
  /// two can differ in the last bits, and a mean of exactly 0 against a
  /// tiny one changes sign(z) where x is 0 (zero_crossings).
  static double _sum(Float64List a, int lo, int n) {
    if (n < 8) {
      var r = 0.0;
      for (var i = 0; i < n; i++) {
        r += a[lo + i];
      }
      return r;
    }
    if (n <= 128) {
      final r = Float64List(8);
      for (var j = 0; j < 8; j++) {
        r[j] = a[lo + j];
      }
      var i = 8;
      for (; i < n - n % 8; i += 8) {
        for (var j = 0; j < 8; j++) {
          r[j] += a[lo + i + j];
        }
      }
      var res =
          ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
      for (; i < n; i++) {
        res += a[lo + i];
      }
      return res;
    }
    var n2 = n ~/ 2;
    n2 -= n2 % 8;
    return _sum(a, lo, n2) + _sum(a, lo + n2, n - n2);
  }

  /// np.median: the middle value, or the mean of the middle two.
  static double _median(Float64List v) {
    final s = Float64List.fromList(v)..sort();
    final n = s.length;
    return n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
  }

  /// lz_complexity: b = 1 where z > median(z), else 0, parsed left to right
  /// into phrases, each the shortest run from there not yet a phrase (the
  /// last one may repeat one); c phrases give c * log2(n) / n.
  static double _lempelZiv(Float64List z) {
    final n = z.length;
    final med = _median(z);
    final b = StringBuffer();
    for (final v in z) {
      b.write(v > med ? '1' : '0');
    }
    final s = b.toString();
    final seen = <String>{};
    var i = 0;
    var c = 0;
    while (i < n) {
      var k = 1;
      while (i + k <= n && seen.contains(s.substring(i, i + k))) {
        k++;
      }
      seen.add(s.substring(i, math.min(i + k, n)));
      c++;
      i += k;
    }
    return c * _log2(n) / n;
  }

  /// perm_entropy: order 3, delay 2. The pattern of (z[i], z[i+2], z[i+4])
  /// is its stable argsort (ties keep sample order), coded a0 + 3 a1 + 9 a2;
  /// the Shannon entropy of the codes' frequencies in bits, over log2(6).
  static double _permutationEntropy(Float64List z) {
    final n = z.length - 4;
    final counts = List<int>.filled(27, 0);
    final idx = [0, 0, 0];
    final val = [0.0, 0.0, 0.0];
    for (var i = 0; i < n; i++) {
      for (var j = 0; j < 3; j++) {
        idx[j] = j;
        val[j] = z[i + 2 * j];
      }
      // insertion sort by value: stable
      for (var j = 1; j < 3; j++) {
        final k = idx[j];
        var at = j - 1;
        while (at >= 0 && val[idx[at]] > val[k]) {
          idx[at + 1] = idx[at];
          at--;
        }
        idx[at + 1] = k;
      }
      counts[idx[0] + 3 * idx[1] + 9 * idx[2]]++;
    }
    var h = 0.0;
    for (final c in counts) {
      if (c == 0) continue;
      final p = c / n;
      h += p * _log2(p);
    }
    return -h / _log2(6);
  }

  /// spectral_entropy, dominant_hz and concentration, from the Welch
  /// spectrum of z: a periodic Hann window of 512, segments at 0, 256 and
  /// 512 (the rest unused), each less its mean; the power of bins k = 3 to
  /// 30 (f = k * 250 / 512, 1 to 15 Hz), summed over the segments (the
  /// scaling is the same for every bin, so it changes nothing here).
  static List<double> _welch(Float64List z) {
    const len = 512, step = 256, k0 = 3, k1 = 30;
    final cosT = Float64List(len), sinT = Float64List(len);
    for (var j = 0; j < len; j++) {
      cosT[j] = math.cos(2 * math.pi * j / len);
      sinT[j] = math.sin(2 * math.pi * j / len);
    }
    final power = Float64List(k1 - k0 + 1);
    final y = Float64List(len);
    for (var start = 0; start + len <= z.length; start += step) {
      // detrend 'constant': the segment's np.mean
      final sm = _sum(z, start, len) / len;
      for (var j = 0; j < len; j++) {
        y[j] = (z[start + j] - sm) * (0.5 - 0.5 * cosT[j]);
      }
      for (var k = k0; k <= k1; k++) {
        var re = 0.0, im = 0.0;
        for (var j = 0; j < len; j++) {
          final at = (k * j) % len;
          re += y[j] * cosT[at];
          im -= y[j] * sinT[at];
        }
        power[k - k0] += re * re + im * im;
      }
    }
    var total = 0.0;
    for (final v in power) {
      total += v;
    }
    var h = 0.0;
    var top = 0;
    for (var i = 0; i < power.length; i++) {
      final q = power[i] / total;
      h += q * _log2(q + 1e-12);
      if (power[i] > power[top]) top = i;
    }
    double f(int i) => (i + k0) * fs / len;
    var conc = 0.0;
    for (var i = 0; i < power.length; i++) {
      if ((f(i) - f(top)).abs() <= 0.5) conc += power[i] / total;
    }
    return [-h / _log2(power.length), f(top), conc];
  }

  /// periodicity: r(k) = sum of z[i] * z[i + k] over n, the largest for
  /// k = 50 to 149 (0.2 to 0.6 s).
  static double _periodicity(Float64List z) {
    final n = z.length;
    var best = double.negativeInfinity;
    for (var k = (0.2 * fs).toInt(); k < (0.6 * fs).toInt(); k++) {
      var r = 0.0;
      for (var i = 0; i + k < n; i++) {
        r += z[i] * z[i + k];
      }
      r /= n;
      if (r > best) best = r;
    }
    return best;
  }

  /// kurtosis (m4 / m2^2 - 3) and skewness (m3 / m2^1.5): central moments
  /// of z about its mean, over n (scipy.stats, Fisher and biased).
  static List<double> _moments(Float64List z) {
    final n = z.length;
    final m = _mean(z);
    final p2 = Float64List(n), p3 = Float64List(n), p4 = Float64List(n);
    for (var i = 0; i < n; i++) {
      final d = z[i] - m;
      final d2 = d * d;
      p2[i] = d2;
      p3[i] = d2 * d;
      p4[i] = d2 * d2;
    }
    final m2 = _mean(p2), m3 = _mean(p3), m4 = _mean(p4);
    return [m4 / (m2 * m2) - 3.0, m3 / math.pow(m2, 1.5)];
  }

  /// zero_crossings: the share of the n - 1 steps where sign(z) changes
  /// (sign(0) = 0).
  static double _zeroCrossings(Float64List z) {
    var c = 0;
    for (var i = 1; i < z.length; i++) {
      if (z[i].sign != z[i - 1].sign) c++;
    }
    return c / (z.length - 1);
  }

  /// bpm_signal, data/windows.py _episode_bpm on x itself: a = |x -
  /// median(x)|, s = median(a) * 1.4826; peaks of a as
  /// scipy.signal.find_peaks(a, distance=50, prominence=2 s) finds them;
  /// 60 / the median peak-to-peak interval in s. NaN when s is not
  /// positive or under 3 peaks.
  static double _bpm(Float64List x) {
    final n = x.length;
    if (n < fs) return double.nan;
    final med = _median(x);
    final a = Float64List(n);
    for (var i = 0; i < n; i++) {
      a[i] = (x[i] - med).abs();
    }
    final s = _median(a) * 1.4826;
    if (!s.isFinite || s <= 0) return double.nan;
    final peaks = _findPeaks(a, (0.2 * fs).toInt(), 2.0 * s);
    if (peaks.length < 3) return double.nan;
    final rr = Float64List(peaks.length - 1);
    var kept = 0;
    for (var i = 1; i < peaks.length; i++) {
      final d = (peaks[i] - peaks[i - 1]) / fs;
      if (d > 0) rr[kept++] = d;
    }
    if (kept == 0) return double.nan;
    return 60.0 / _median(Float64List.sublistView(rr, 0, kept));
  }

  /// scipy.signal.find_peaks(a, distance, prominence), in its order: the
  /// local maxima (a plateau at its middle), then the distance (from the
  /// highest peak down, stable by height, each peak still kept removes
  /// those under [distance] from it), then the prominence on the whole of
  /// [a] (each side's lowest point while a stays at or under the peak).
  static List<int> _findPeaks(Float64List a, int distance, double minProm) {
    final n = a.length;
    final maxima = <int>[];
    var i = 1;
    while (i < n - 1) {
      if (a[i - 1] < a[i]) {
        var j = i + 1;
        while (j < n - 1 && a[j] == a[i]) {
          j++;
        }
        if (a[j] < a[i]) {
          maxima.add((i + j - 1) ~/ 2);
          i = j;
        }
      }
      i++;
    }
    final m = maxima.length;
    final order = List<int>.generate(m, (k) => k);
    _stableSortBy(order, (k) => a[maxima[k]]);
    final keep = List<bool>.filled(m, true);
    for (var r = m - 1; r >= 0; r--) {
      final j = order[r];
      if (!keep[j]) continue;
      for (var k = j - 1; k >= 0 && maxima[j] - maxima[k] < distance; k--) {
        keep[k] = false;
      }
      for (var k = j + 1; k < m && maxima[k] - maxima[j] < distance; k++) {
        keep[k] = false;
      }
    }
    final out = <int>[];
    for (var k = 0; k < m; k++) {
      if (!keep[k]) continue;
      final p = maxima[k];
      var left = a[p];
      for (var q = p; q >= 0 && a[q] <= a[p]; q--) {
        if (a[q] < left) left = a[q];
      }
      var right = a[p];
      for (var q = p; q < n && a[q] <= a[p]; q++) {
        if (a[q] < right) right = a[q];
      }
      if (a[p] - math.max(left, right) >= minProm) out.add(p);
    }
    return out;
  }

  /// A stable merge sort of [order] by [key], ascending.
  static void _stableSortBy(List<int> order, double Function(int) key) {
    if (order.length < 2) return;
    final mid = order.length ~/ 2;
    final l = order.sublist(0, mid), r = order.sublist(mid);
    _stableSortBy(l, key);
    _stableSortBy(r, key);
    var i = 0, j = 0, k = 0;
    while (i < l.length && j < r.length) {
      order[k++] = key(r[j]) < key(l[i]) ? r[j++] : l[i++];
    }
    while (i < l.length) {
      order[k++] = l[i++];
    }
    while (j < r.length) {
      order[k++] = r[j++];
    }
  }
}
