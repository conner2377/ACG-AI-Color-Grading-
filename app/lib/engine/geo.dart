// Maps points between the framed preview (after crop / straighten / rotate / flip) and the
// original photo, where masks and erase strokes are stored. Mirrors the engine's
// `pipeline::source_uv` (and its inverse), all in normalized 0..1 coordinates.

import 'dart:math' as math;
import 'dart:ui';

class GeoMap {
  GeoMap(Map<String, dynamic> r, this.iw, this.ih)
      : turns = ((r['rotate90'] as num?)?.toInt() ?? 0) % 4,
        fh = r['flip_h'] == true,
        fv = r['flip_v'] == true,
        angle = (r['angle'] as num?)?.toDouble() ?? 0,
        dist = ((r['distortion'] as num?)?.toDouble() ?? 0).clamp(-1.0, 1.0) * 0.25,
        vert = ((r['vertical'] as num?)?.toDouble() ?? 0).clamp(-1.0, 1.0) * 0.5,
        horz = ((r['horizontal'] as num?)?.toDouble() ?? 0).clamp(-1.0, 1.0) * 0.5 {
    final c = r['crop'];
    final crop = c is List && c.length == 4 ? [for (final v in c) (v as num).toDouble().clamp(0.0, 1.0)] : [0.0, 0.0, 1.0, 1.0];
    cx = crop[0];
    cy = crop[1];
    cw = crop[2].clamp(0.01, 1 - cx);
    ch = crop[3].clamp(0.01, 1 - cy);
    rw = turns.isOdd ? ih : iw;
    rh = turns.isOdd ? iw : ih;
    if (angle.abs() < 1e-3) {
      s = 1;
      sin = 0;
      cos = 1;
    } else {
      final t = angle.abs() * math.pi / 180;
      s = math.min(rw / (rw * math.cos(t) + rh * math.sin(t)), rh / (rw * math.sin(t) + rh * math.cos(t)));
      sin = math.sin(angle * math.pi / 180);
      cos = math.cos(angle * math.pi / 180);
    }
    var ls = 1.0;
    if (hasLens) {
      // Same zoom as the engine's lens_map: no empty border.
      final l = math.max(rw, rh) / 2, ex = rw / 2 / l, ey = rh / 2 / l;
      var m = 1.0;
      for (var i = 0; i <= 32; i++) {
        final t = i / 32 * 2 - 1;
        for (final q in [(t * ex, -ey), (t * ex, ey), (-ex, t * ey), (ex, t * ey)]) {
          final (sx, sy) = _rawLens(q.$1, q.$2);
          m = math.max(m, math.max(sx.abs() / ex, sy.abs() / ey));
        }
      }
      ls = 1 / m;
    }
    lensScale = ls;
  }

  final double dist, vert, horz;
  late final double lensScale;
  bool get hasLens => dist != 0 || vert != 0 || horz != 0;

  (double, double) _rawLens(double qx, double qy) {
    final den = math.max(1 + vert * qy + horz * qx, 0.2);
    final px = qx / den, py = qy / den;
    final k = 1 + dist * (px * px + py * py);
    return (px * k, py * k);
  }

  /// Corrected -> uncorrected pixel in the rotated/flipped frame (engine lens_map).
  (double, double) _lens(double x, double y) {
    final l = math.max(rw, rh) / 2;
    final (sx, sy) = _rawLens((x - rw / 2) / l * lensScale, (y - rh / 2) / l * lensScale);
    return (sx * l + rw / 2, sy * l + rh / 2);
  }

  /// Inverse of [_lens] by Newton steps with a numeric Jacobian.
  (double, double) _unlens(double x, double y) {
    var gx = x, gy = y;
    for (var i = 0; i < 20; i++) {
      final (fx, fy) = _lens(gx, gy);
      final ex = fx - x, ey = fy - y;
      if (ex.abs() + ey.abs() < 1e-3) break;
      const e = 0.5;
      final (ax, ay) = _lens(gx + e, gy);
      final (bx, by) = _lens(gx, gy + e);
      final j00 = (ax - fx) / e, j10 = (ay - fy) / e, j01 = (bx - fx) / e, j11 = (by - fy) / e;
      final det = j00 * j11 - j01 * j10;
      if (det.abs() < 1e-9) break;
      gx -= (j11 * ex - j01 * ey) / det;
      gy -= (-j10 * ex + j00 * ey) / det;
    }
    return (gx, gy);
  }

  final double iw, ih;
  final int turns;
  final bool fh, fv;
  final double angle;
  late final double cx, cy, cw, ch, rw, rh, s, sin, cos;

  /// Framed (u, v) -> original photo (u, v).
  Offset toSource(Offset f) {
    final nx = cx + f.dx * cw - 0.5, ny = cy + f.dy * ch - 0.5;
    final gx = nx * rw * s, gy = ny * rh * s;
    var px = gx * cos - gy * sin + rw / 2, py = gx * sin + gy * cos + rh / 2;
    if (hasLens) (px, py) = _lens(px, py);
    if (fh) px = rw - px;
    if (fv) py = rh - py;
    final (ox, oy) = switch (turns) {
      1 => (py, ih - px),
      2 => (iw - px, ih - py),
      3 => (iw - py, px),
      _ => (px, py),
    };
    return Offset(ox / iw, oy / ih);
  }

  /// Original photo (u, v) -> framed (u, v).
  Offset toFramed(Offset o) {
    final ox = o.dx * iw, oy = o.dy * ih;
    var (px, py) = switch (turns) {
      1 => (ih - oy, ox),
      2 => (iw - ox, ih - oy),
      3 => (oy, iw - ox),
      _ => (ox, oy),
    };
    if (fh) px = rw - px;
    if (fv) py = rh - py;
    if (hasLens) (px, py) = _unlens(px, py);
    final sx = px - rw / 2, sy = py - rh / 2;
    final gx = sx * cos + sy * sin, gy = -sx * sin + sy * cos;
    final nx = gx / (rw * s), ny = gy / (rh * s);
    return Offset((nx + 0.5 - cx) / cw, (ny + 0.5 - cy) / ch);
  }

  /// Long side of the original photo, in framed-image widths (to size brushes on screen).
  double get longSideInFramedWidths => math.max(iw, ih) / (rw * s * cw);
}
