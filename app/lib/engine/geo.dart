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
        angle = (r['angle'] as num?)?.toDouble() ?? 0 {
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
    final sx = px - rw / 2, sy = py - rh / 2;
    final gx = sx * cos + sy * sin, gy = -sx * sin + sy * cos;
    final nx = gx / (rw * s), ny = gy / (rh * s);
    return Offset((nx + 0.5 - cx) / cw, (ny + 0.5 - cy) / ch);
  }

  /// Long side of the original photo, in framed-image widths (to size brushes on screen).
  double get longSideInFramedWidths => math.max(iw, ih) / (rw * s * cw);
}
