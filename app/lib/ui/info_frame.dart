// Info frame for export: the photo on a white (or black) border with the shooting info
// on one side (top / bottom / left / right): camera, lens, focal · f · shutter · ISO,
// date and the brand logo, like the "EXIF frame" photos people post online.
//
// The strip is drawn here (Flutter text, Pretendard) to a PNG; the engine scales it to
// the exported photo's edge and joins them at full resolution (io::ExportOptions.frame).
//
// Real brand logos: put PNGs in %APPDATA%\ACG\logos named after the brand (sony.png,
// canon.png, nikon.png, fujifilm.png, leica.png ...; optional sony_white.png for the dark
// styles). Without one, the brand is drawn as a styled wordmark.

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../engine/engine.dart';
import 'photo_info.dart';

class FrameStyle {
  const FrameStyle(this.id, this.name, this.desc,
      {required this.thick, required this.thickV, this.pad = 0, this.bg = Colors.white, this.fg = const Color(0xFF151515), this.sub = const Color(0xFF8C8C8C)});
  final String id, name, desc;

  /// Strip thickness as a fraction of the photo's short side (top/bottom, left/right).
  final double thick, thickV;

  /// Border around the other sides (fraction of the short side).
  final double pad;
  final Color bg, fg, sub;

  bool get dark => bg.computeLuminance() < 0.3;
  bool get mono => id == 'film';
}

const frameStyles = [
  FrameStyle('classic', '클래식', '왼쪽엔 기종·렌즈, 오른쪽엔 로고와 노출값. 가장 많이 쓰는 스타일', thick: 0.115, thickV: 0.36),
  FrameStyle('center', '센터 로고', '가운데 로고 아래로 노출값과 날짜', thick: 0.18, thickV: 0.36),
  FrameStyle('minimal', '미니멀 한 줄', '얇은 띠에 정보 한 줄', thick: 0.06, thickV: 0.24),
  FrameStyle('polaroid', '폴라로이드', '사방 흰 테두리 + 한쪽을 두껍게', thick: 0.17, thickV: 0.34, pad: 0.04),
  FrameStyle('gallery', '갤러리', '넓은 여백에 작은 캡션, 전시 액자 느낌', thick: 0.11, thickV: 0.3, pad: 0.075,
      fg: Color(0xFF2A2A2A), sub: Color(0xFF9A9A9A)),
  FrameStyle('dark', '블랙', '클래식 배치를 검은 바탕에', thick: 0.115, thickV: 0.36,
      bg: Color(0xFF0D0D0D), fg: Color(0xFFF2F2F2), sub: Color(0xFF8A8A8A)),
  FrameStyle('film', '필름 데이트', '필름 카메라 날짜 각인처럼 주황 숫자', thick: 0.1, thickV: 0.3,
      bg: Color(0xFF121212), fg: Color(0xFFFF9A3C), sub: Color(0xFFB0B0B0)),
];

FrameStyle? frameStyleById(String id) {
  for (final s in frameStyles) {
    if (s.id == id) return s;
  }
  return null;
}

/// What goes on the frame (kept with the export settings).
class FrameOptions {
  String style = ''; // '' = no frame
  String side = 'bottom';
  bool logo = true;
  String extra = ''; // e.g. "@my_account" or a title

  bool get on => frameStyleById(style) != null;
  bool get vertical => side == 'left' || side == 'right';

  Map<String, dynamic> toJson() => {'style': style, 'side': side, 'logo': logo, 'extra': extra};

  void read(Map<String, dynamic>? m) {
    if (m == null) return;
    style = m['style'] as String? ?? '';
    side = m['side'] as String? ?? 'bottom';
    logo = m['logo'] as bool? ?? true;
    extra = m['extra'] as String? ?? '';
  }
}

// ------------------------------------------------------------------- logos

class FrameLogos {
  static final _cache = <String, Future<ui.Image?>>{};

  static Directory get dir {
    final base = Platform.isWindows
        ? (Platform.environment['APPDATA'] ?? Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path)
        : p.join(Platform.environment['HOME'] ?? Directory.systemTemp.path, '.config');
    return Directory(p.join(base, 'ACG', 'logos'));
  }

  static String key(String brand) => brand.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  /// The user's logo image for [brand], if they put one in [dir].
  static Future<ui.Image?> load(String? brand, {bool dark = false}) {
    if (brand == null) return Future.value(null);
    final k = '${key(brand)}${dark ? '_white' : ''}';
    return _cache.putIfAbsent(k, () async {
      for (final name in [k, if (dark) key(brand)]) {
        for (final ext in ['png', 'jpg']) {
          final f = File(p.join(dir.path, '$name.$ext'));
          if (!f.existsSync()) continue;
          try {
            final codec = await ui.instantiateImageCodec(await f.readAsBytes());
            return (await codec.getNextFrame()).image;
          } catch (_) {}
        }
      }
      return null;
    });
  }
}

// ------------------------------------------------------------------- drawing

class _Piece {
  _Piece(this.w, this.h, this.draw);
  final double w, h;
  final void Function(Canvas c, Offset at) draw;
}

_Piece _text(String t, double size, Color color, {FontWeight weight = FontWeight.w500, double spacing = 0, bool mono = false, FontStyle? style, String? family, double? maxW}) {
  final tp = TextPainter(
    text: TextSpan(
      text: t,
      style: TextStyle(
        fontFamily: family ?? (mono ? 'Consolas' : 'Pretendard'),
        fontFamilyFallback: const ['Pretendard', 'Segoe UI', 'Malgun Gothic', 'sans-serif'],
        fontSize: size,
        color: color,
        fontWeight: weight,
        fontStyle: style,
        letterSpacing: spacing * size,
        height: 1.15,
      ),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 1,
    ellipsis: '…',
  )..layout(maxWidth: maxW ?? double.infinity);
  return _Piece(tp.width, tp.height, (c, at) => tp.paint(c, at));
}

/// Brand mark [h] tall: the user's logo image, or a wordmark styled after the brand.
_Piece _brand(String brand, double h, Color fg, ui.Image? logo, {double? maxW}) {
  if (logo != null) {
    var w = logo.width * h / logo.height;
    var hh = h;
    if (maxW != null && w > maxW) {
      hh = h * maxW / w;
      w = maxW;
    }
    return _Piece(w, hh, (c, at) {
      paintImage(canvas: c, rect: at & Size(w, hh), image: logo, filterQuality: FilterQuality.high);
    });
  }
  final size = h * 0.92;
  switch (brand) {
    case 'Leica':
      // Red dot with the name in white script-like italics.
      final t = _text('Leica', size * 0.42, Colors.white, weight: FontWeight.w700, style: FontStyle.italic, family: 'Georgia');
      return _Piece(h, h, (c, at) {
        c.drawCircle(at + Offset(h / 2, h / 2), h / 2, Paint()..color = const Color(0xFFE20612));
        t.draw(c, at + Offset((h - t.w) / 2, (h - t.h) / 2));
      });
    case 'Canon':
      return _fit(_text('Canon', size, const Color(0xFFCC0000), weight: FontWeight.w700, family: 'Georgia', spacing: -0.02), maxW);
    case 'SONY':
      return _fit(_text('SONY', size * 0.9, fg, weight: FontWeight.w700, family: 'Times New Roman', spacing: 0.14), maxW);
    case 'Nikon':
      return _fit(_text('Nikon', size, fg, weight: FontWeight.w900, style: FontStyle.italic, family: 'Arial Black', spacing: -0.03), maxW);
    case 'FUJIFILM':
      final t = _text('FUJIFILM', size * 0.82, fg, weight: FontWeight.w800, family: 'Arial Black', spacing: 0.02);
      return _fit(
          _Piece(t.w, t.h, (c, at) {
            t.draw(c, at);
            // The little red accent of the wordmark.
            c.drawRect(Rect.fromLTWH(at.dx + t.w * 0.495, at.dy + t.h * 0.2, t.w * 0.035, t.h * 0.14), Paint()..color = const Color(0xFFE60012));
          }),
          maxW);
    case 'HASSELBLAD':
      return _fit(_text('HASSELBLAD', size * 0.62, fg, weight: FontWeight.w500, spacing: 0.28), maxW);
    case 'LUMIX':
      return _fit(_text('LUMIX', size * 0.9, fg, weight: FontWeight.w800, spacing: 0.08), maxW);
    case 'Apple':
      return _fit(_text('Apple', size * 0.85, fg, weight: FontWeight.w600, family: 'Segoe UI'), maxW);
    default:
      return _fit(_text(brand, size * 0.8, fg, weight: FontWeight.w800, spacing: 0.06), maxW);
  }
}

_Piece _fit(_Piece pc, double? maxW) {
  if (maxW == null || pc.w <= maxW) return pc;
  final k = maxW / pc.w;
  return _Piece(maxW, pc.h * k, (c, at) {
    c.save();
    c.translate(at.dx, at.dy);
    c.scale(k);
    pc.draw(c, Offset.zero);
    c.restore();
  });
}

_Piece _column(List<_Piece> items, double gap, {bool center = false, bool right = false}) {
  final w = items.fold<double>(0, (a, e) => math.max(a, e.w));
  final h = items.fold<double>(0, (a, e) => a + e.h) + gap * math.max(0, items.length - 1);
  return _Piece(w, h, (c, at) {
    var y = at.dy;
    for (final e in items) {
      final x = center ? (w - e.w) / 2 : (right ? w - e.w : 0.0);
      e.draw(c, Offset(at.dx + x, y));
      y += e.h + gap;
    }
  });
}

_Piece _row(List<_Piece> items, double gap) {
  final w = items.fold<double>(0, (a, e) => a + e.w) + gap * math.max(0, items.length - 1);
  final h = items.fold<double>(0, (a, e) => math.max(a, e.h));
  return _Piece(w, h, (c, at) {
    var x = at.dx;
    for (final e in items) {
      e.draw(c, Offset(x, at.dy + (h - e.h) / 2));
      x += e.w + gap;
    }
  });
}

_Piece _rule(double w, double h, Color color) => _Piece(w, h, (c, at) => c.drawRect(at & Size(w, h), Paint()..color = color));

/// Draw the info strip of [style] filling [size] (the strip only, not the photo).
void paintInfoStrip(Canvas c, Size size, PhotoInfo info, FrameStyle style, FrameOptions o, ui.Image? logo) {
  c.drawRect(Offset.zero & size, Paint()..color = style.bg);
  final brand = info.brand;
  final showLogo = o.logo && brand != null;
  final model = (showLogo ? info.model : info.camera) ?? info.camera ?? '';
  final exposure = info.exposure;
  final extra = o.extra.trim();
  final fg = style.fg, sub = style.sub;
  final mono = style.mono;

  if (o.vertical) {
    final W = size.width, H = size.height;
    for (var k = 1.0; k > 0.3; k *= 0.9) {
      final u = W * k;
      final maxW = W * 0.8;
      final items = <_Piece>[
        if (showLogo) _brand(brand, u * 0.18, fg, logo, maxW: maxW),
        if (showLogo) _Piece(1, u * 0.07, (_, _) {}),
        if (model.isNotEmpty) _text(model, u * 0.09, style.id == 'film' ? Colors.white : fg, weight: FontWeight.w700, maxW: maxW),
        if (info.lens != null) _text(info.lens!, u * 0.06, sub, maxW: maxW),
        if (exposure.isNotEmpty) _Piece(1, u * 0.06, (_, _) {}),
        for (final e in exposure) _text(e, u * 0.085, fg, weight: FontWeight.w600, mono: mono, maxW: maxW),
        if (info.date != null) _Piece(1, u * 0.05, (_, _) {}),
        if (info.date != null) _text(mono ? _stamp(info) : info.date!, u * 0.06, mono ? fg : sub, mono: mono, maxW: maxW),
        if (extra.isNotEmpty) _text(extra, u * 0.06, sub, maxW: maxW),
      ];
      final col = _column(items, u * 0.025, center: true);
      if (col.h <= H * 0.9 || k < 0.35) {
        col.draw(c, Offset((W - col.w) / 2, (H - col.h) / 2));
        return;
      }
    }
    return;
  }

  final W = size.width, H = size.height;
  for (var k = 1.0; k > 0.25; k *= 0.92) {
    final u = H * k;
    final m = H * 0.36; // side margin
    switch (style.id) {
      case 'center':
        final parts = [model, if (info.lens != null) info.lens!, if (info.date != null) info.date!, if (extra.isNotEmpty) extra];
        final col = _column([
          if (showLogo) _brand(brand, u * 0.2, fg, logo, maxW: W * 0.5),
          if (exposure.isNotEmpty) _text(exposure.join('   '), u * 0.12, fg, weight: FontWeight.w600),
          _text(parts.where((s) => s.isNotEmpty).join('  ·  '), u * 0.085, sub),
        ], u * 0.07, center: true);
        if (col.w <= W - 2 * m || k < 0.3) return col.draw(c, Offset((W - col.w) / 2, (H - col.h) / 2));
      case 'minimal':
      case 'gallery':
        final gallery = style.id == 'gallery';
        final words = [
          if (model.isNotEmpty) model,
          if (exposure.isNotEmpty) exposure.join('  '),
          if (gallery && info.day != null) info.day!,
          if (extra.isNotEmpty) extra,
        ];
        final line = _row([
          if (showLogo) _brand(brand, u * (gallery ? 0.22 : 0.34), fg, logo, maxW: W * 0.3),
          _text(words.join(gallery ? '   —   ' : '   ·   '), u * (gallery ? 0.17 : 0.27), gallery ? sub : fg,
              weight: gallery ? FontWeight.w500 : FontWeight.w600, spacing: gallery ? 0.06 : 0),
        ], u * 0.3);
        if (line.w <= W - 2 * m || k < 0.3) return line.draw(c, Offset((W - line.w) / 2, (H - line.h) / 2));
      case 'film':
        final left = _column([
          _text(_stamp(info), u * 0.24, fg, weight: FontWeight.w700, mono: true, spacing: 0.08),
          if (extra.isNotEmpty) _text(extra, u * 0.12, sub),
        ], u * 0.06);
        final right = _column([
          if (exposure.isNotEmpty) _text(exposure.join('  '), u * 0.16, fg, mono: true, weight: FontWeight.w600),
          _text([if (showLogo) brand, model].where((s) => s.isNotEmpty).join(' '), u * 0.12, sub),
        ], u * 0.08, right: true);
        if (left.w + right.w + m * 3 <= W || k < 0.3) {
          left.draw(c, Offset(m, (H - left.h) / 2));
          right.draw(c, Offset(W - m - right.w, (H - right.h) / 2));
          return;
        }
      default: // classic, dark, polaroid
        final polaroid = style.id == 'polaroid';
        final ts = polaroid ? 0.8 : 1.0;
        final left = _column([
          if (model.isNotEmpty) _text(model, u * 0.2 * ts, fg, weight: FontWeight.w700),
          if (extra.isNotEmpty || info.lens != null) _text(extra.isNotEmpty ? extra : info.lens!, u * 0.135 * ts, sub),
        ], u * 0.06);
        final info2 = _column([
          if (exposure.isNotEmpty) _text(exposure.join('  '), u * 0.2 * ts, fg, weight: FontWeight.w700),
          if (info.date != null) _text(info.date!, u * 0.135 * ts, sub),
        ], u * 0.06);
        final right = _row([
          if (showLogo) _brand(brand, u * 0.3 * ts, fg, logo, maxW: W * 0.25),
          if (showLogo && !polaroid) _rule(math.max(1, u * 0.012), u * 0.42 * ts, style.dark ? const Color(0x40FFFFFF) : const Color(0x26000000)),
          info2,
        ], u * 0.18);
        if (left.w + right.w + m * 3 <= W || k < 0.3) {
          left.draw(c, Offset(m, (H - left.h) / 2));
          right.draw(c, Offset(W - m - right.w, (H - right.h) / 2));
          return;
        }
    }
  }
}

/// Film-camera date imprint: "'26 12 20".
String _stamp(PhotoInfo i) {
  final d = i.day;
  if (d == null) return '';
  final x = d.split('.');
  return x.length == 3 ? "'${x[0].substring(2)} ${x[1]} ${x[2]}" : d;
}

/// Sizes of the strip and border for a photo of [w] x [h] (pixels).
({double edge, double thick, double pad}) frameGeometry(FrameStyle s, FrameOptions o, double w, double h) {
  final short = math.min(w, h);
  final pad = short * s.pad;
  return o.vertical
      ? (edge: h + 2 * pad, thick: short * s.thickV, pad: pad)
      : (edge: w + 2 * pad, thick: short * s.thick, pad: pad);
}

/// Engine options for the frame of [photo] exported from [session] with [recipe].
Future<Map<String, dynamic>> addFrameOptions(Map<String, dynamic> options, FrameOptions o, String photo,
    EngineSession session, Map<String, dynamic> recipe, {int longSide = 0}) async {
  final style = frameStyleById(o.style);
  if (style == null) return options;
  final info = PhotoInfo(await enginePhotoInfo(photo).catchError((_) => <String, dynamic>{}));
  // Output shape: aspect of the rendered (cropped) photo, size of the original.
  final t = await session.renderThumb(recipe, size: 256);
  final aspect = t.width / math.max(1, t.height);
  var long = math.max(session.width, session.height).toDouble();
  if (longSide > 0) long = math.min(long, longSide.toDouble());
  final (w, h) = aspect >= 1 ? (long, long / aspect) : (long * aspect, long);
  final g = frameGeometry(style, o, w, h);
  // Draw at up to 6000 px along the edge; the engine scales it to the exact size.
  final k = math.min(1.0, 6000 / g.edge);
  final size = o.vertical ? Size(g.thick * k, g.edge * k) : Size(g.edge * k, g.thick * k);
  final logo = o.logo ? await FrameLogos.load(info.brand, dark: style.dark) : null;
  final rec = ui.PictureRecorder();
  paintInfoStrip(Canvas(rec), size, info, style, o, logo);
  final img = await rec.endRecording().toImage(size.width.round().clamp(1, 20000), size.height.round().clamp(1, 20000));
  final png = await img.toByteData(format: ui.ImageByteFormat.png);
  final f = File(p.join(Directory.systemTemp.path, 'acg_frame_${DateTime.now().microsecondsSinceEpoch}.png'));
  await f.writeAsBytes(png!.buffer.asUint8List());
  final bg = style.bg;
  return {
    ...options,
    'frame': f.path,
    'frame_side': o.side,
    'frame_pad': style.pad,
    'frame_bg': [bg.r, bg.g, bg.b],
  };
}

/// Live preview of the framed photo (export dialog).
class FramePreview extends StatelessWidget {
  const FramePreview({super.key, required this.image, required this.info, required this.o, this.logo});
  final ui.Image image;
  final PhotoInfo info;
  final FrameOptions o;
  final ui.Image? logo;

  @override
  Widget build(BuildContext context) {
    final style = frameStyleById(o.style);
    final w = image.width.toDouble(), h = image.height.toDouble();
    if (style == null) {
      return AspectRatio(aspectRatio: w / h, child: RawImage(image: image, fit: BoxFit.contain));
    }
    final g = frameGeometry(style, o, w, h);
    final cw = o.vertical ? w + 2 * g.pad + g.thick : w + 2 * g.pad;
    final ch = o.vertical ? h + 2 * g.pad : h + 2 * g.pad + g.thick;
    return AspectRatio(
      aspectRatio: cw / ch,
      child: CustomPaint(painter: _FramePainter(image, info, style, o, logo, g, cw, ch)),
    );
  }
}

class _FramePainter extends CustomPainter {
  _FramePainter(this.image, this.info, this.style, this.o, this.logo, this.g, this.cw, this.ch);
  final ui.Image image;
  final PhotoInfo info;
  final FrameStyle style;
  final FrameOptions o;
  final ui.Image? logo;
  final ({double edge, double thick, double pad}) g;
  final double cw, ch;

  @override
  void paint(Canvas c, Size size) {
    final k = size.width / cw;
    c.save();
    c.scale(k);
    c.drawRect(Rect.fromLTWH(0, 0, cw, ch), Paint()..color = style.bg);
    final w = image.width.toDouble(), h = image.height.toDouble();
    final (ix, iy, sx, sy) = switch (o.side) {
      'top' => (g.pad, g.thick + g.pad, 0.0, 0.0),
      'left' => (g.thick + g.pad, g.pad, 0.0, 0.0),
      'right' => (g.pad, g.pad, w + 2 * g.pad, 0.0),
      _ => (g.pad, g.pad, 0.0, h + 2 * g.pad),
    };
    paintImage(canvas: c, rect: Rect.fromLTWH(ix, iy, w, h), image: image, filterQuality: FilterQuality.medium);
    c.translate(sx, sy);
    paintInfoStrip(c, o.vertical ? Size(g.thick, g.edge) : Size(g.edge, g.thick), info, style, o, logo);
    c.restore();
  }

  @override
  bool shouldRepaint(_FramePainter old) => true;
}

/// The whole exported picture as it will be saved: the photo (with the text watermark),
/// the info frame when one is chosen, and the border that pads it to [canvasAspect]
/// (e.g. 4:5 for an Instagram feed post). Used by the export dialog and the editor's
/// "frame view", so what you see is what gets saved.
class OutputPreview extends StatelessWidget {
  const OutputPreview({super.key, required this.image, this.info, required this.o, this.logo, this.canvasAspect = 0, this.watermark = '', this.watermarkPos = 'br'});
  final ui.Image image;
  final PhotoInfo? info;
  final FrameOptions o;
  final ui.Image? logo;
  final double canvasAspect;
  final String watermark;
  final String watermarkPos;

  @override
  Widget build(BuildContext context) {
    final style = info == null ? null : frameStyleById(o.style);
    final w = image.width.toDouble(), h = image.height.toDouble();
    final g = style == null ? null : frameGeometry(style, o, w, h);
    final fw = g == null ? w : (o.vertical ? w + 2 * g.pad + g.thick : w + 2 * g.pad);
    final fh = g == null ? h : (o.vertical ? h + 2 * g.pad : h + 2 * g.pad + g.thick);
    final a = canvasAspect > 0 ? canvasAspect : fw / fh;
    final (cw, ch) = fw / fh > a ? (fw, fw / a) : (fh * a, fh);
    return AspectRatio(
      aspectRatio: cw / ch,
      child: CustomPaint(painter: _OutputPainter(this, style, g, fw, fh, cw, ch)),
    );
  }
}

class _OutputPainter extends CustomPainter {
  _OutputPainter(this.p, this.style, this.g, this.fw, this.fh, this.cw, this.ch);
  final OutputPreview p;
  final FrameStyle? style;
  final ({double edge, double thick, double pad})? g;
  final double fw, fh, cw, ch;

  @override
  void paint(Canvas c, Size size) {
    final k = size.width / cw;
    c.save();
    c.scale(k);
    c.drawRect(Rect.fromLTWH(0, 0, cw, ch), Paint()..color = style?.bg ?? Colors.white);
    c.translate((cw - fw) / 2, (ch - fh) / 2);
    final w = p.image.width.toDouble(), h = p.image.height.toDouble();
    final g = this.g;
    final (ix, iy, sx, sy) = g == null
        ? (0.0, 0.0, 0.0, 0.0)
        : switch (p.o.side) {
            'top' => (g.pad, g.thick + g.pad, 0.0, 0.0),
            'left' => (g.thick + g.pad, g.pad, 0.0, 0.0),
            'right' => (g.pad, g.pad, w + 2 * g.pad, 0.0),
            _ => (g.pad, g.pad, 0.0, h + 2 * g.pad),
          };
    paintImage(canvas: c, rect: Rect.fromLTWH(ix, iy, w, h), image: p.image, filterQuality: FilterQuality.medium);
    final text = p.watermark.trim();
    if (text.isNotEmpty) {
      // Same size rule as the export (ExportSettings.toEngine): width ∝ text length.
      final tw = w * (0.025 * text.length).clamp(0.12, 0.45);
      final tp = TextPainter(
        text: TextSpan(text: text, style: const TextStyle(color: Color(0xD9FFFFFF), fontSize: 96, fontWeight: FontWeight.w600, shadows: [Shadow(blurRadius: 8, color: Colors.black54)])),
        textDirection: TextDirection.ltr,
      )..layout();
      final s = tw / tp.width;
      final th = tp.height * s, m = math.min(w, h) * 0.03;
      final (x, y) = switch (p.watermarkPos) {
        'bl' => (m, h - th - m),
        'tr' => (w - tw - m, m),
        'tl' => (m, m),
        'c' => ((w - tw) / 2, (h - th) / 2),
        _ => (w - tw - m, h - th - m),
      };
      c.save();
      c.translate(ix + x, iy + y);
      c.scale(s);
      tp.paint(c, Offset.zero);
      c.restore();
    }
    if (style != null && g != null && p.info != null) {
      c.translate(sx, sy);
      paintInfoStrip(c, p.o.vertical ? Size(g.thick, g.edge) : Size(g.edge, g.thick), p.info!, style!, p.o, p.logo);
    }
    c.restore();
  }

  @override
  bool shouldRepaint(_OutputPainter old) => true;
}
