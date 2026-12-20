// Shooting info (EXIF) shown next to the photo: a small glass pill with the essentials
// (camera · focal · f · shutter · ISO) that opens a full card with everything the file
// records (lens, exposure mode, white balance, date, size, GPS ...).

import 'dart:io';

import 'package:flutter/material.dart';

import '../engine/engine.dart';
import '../search/memo_view.dart';
import 'widgets.dart';

/// Formatted view of the engine's photo info JSON (engine/src/photoinfo.rs).
class PhotoInfo {
  PhotoInfo(this.m);
  final Map<String, dynamic> m;

  String? _s(String k) {
    final v = m[k];
    return v is String && v.trim().isNotEmpty ? v.trim() : null;
  }

  double? _d(String k) => (m[k] as num?)?.toDouble();
  int? _i(String k) => (m[k] as num?)?.toInt();

  static String _num(double v, [int digits = 1]) {
    final s = v.toStringAsFixed(digits);
    return s.contains('.') ? s.replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '') : s;
  }

  String get fileName => _s('file_name') ?? '';
  String get format => _s('format') ?? '';

  /// Brand name as it is usually written ("SONY", "Canon", "FUJIFILM" ...).
  String? get brand {
    final all = '${_s('make') ?? ''} ${_s('model') ?? ''}'.toLowerCase();
    if (all.trim().isEmpty) return null;
    for (final (key, name) in _brands) {
      if (all.contains(key)) return name;
    }
    final mk = _s('make');
    return mk?.split(RegExp(r'\s+')).first.toUpperCase();
  }

  static const _brands = [
    ('hasselblad', 'HASSELBLAD'),
    ('leica', 'Leica'),
    ('sony', 'SONY'),
    ('ilce-', 'SONY'),
    ('canon', 'Canon'),
    ('nikon', 'Nikon'),
    ('fujifilm', 'FUJIFILM'),
    ('fuji', 'FUJIFILM'),
    ('pentax', 'PENTAX'),
    ('ricoh', 'RICOH'),
    ('om digital', 'OM SYSTEM'),
    ('olympus', 'OLYMPUS'),
    ('panasonic', 'LUMIX'),
    ('sigma', 'SIGMA'),
    ('apple', 'Apple'),
    ('samsung', 'SAMSUNG'),
    ('google', 'Google'),
    ('xiaomi', 'Xiaomi'),
    ('dji', 'DJI'),
    ('gopro', 'GoPro'),
    ('insta360', 'Insta360'),
  ];

  /// Model as people call it: "ILCE-7M4" → "α7 IV", "NIKON Z 6_2" → "Z 6II".
  String? get model {
    var md = _s('model');
    if (md == null) return null;
    final sony = RegExp(r'^ILCE-(\d+)([A-Z]*?)(?:M(\d+))?([A-Z]*)$').firstMatch(md);
    if (sony != null) {
      final gen = sony.group(3) == null ? '' : ' ${_roman(int.parse(sony.group(3)!))}';
      return 'α${sony.group(1)}${sony.group(2)}$gen${sony.group(4)}';
    }
    final rx = RegExp(r'^DSC-(RX\d+)M(\d+)$').firstMatch(md);
    if (rx != null) return '${rx.group(1)} ${_roman(int.parse(rx.group(2)!))}';
    md = md.replaceAllMapped(RegExp(r'_(\d)$'), (x) => _roman(int.parse(x.group(1)!)));
    // Drop the maker's name when the model repeats it.
    final first = _s('make')?.split(RegExp(r'\s+')).first;
    for (final w in {?brand, ?first, 'NIKON', 'Canon', 'OLYMPUS', 'PENTAX'}) {
      if (md!.toLowerCase().startsWith('${w.toLowerCase()} ')) md = md.substring(w.length + 1).trim();
    }
    return md;
  }

  static String _roman(int n) => const ['', 'I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII', 'IX', 'X'][n.clamp(0, 10)];

  /// "SONY α7 IV".
  String? get camera {
    final b = brand, md = model;
    if (md == null) return b;
    if (b == null || b == 'Apple' || b == 'Google' || b == 'SAMSUNG' && md.startsWith('Galaxy')) return md;
    return '$b $md';
  }

  String? get lens {
    final l = _s('lens');
    if (l == null || l == '----' || l.startsWith('0.0')) return null;
    return l;
  }

  String? get focal {
    final f = _d('focal_mm');
    return f == null ? null : '${_num(f)}mm';
  }

  String? get focal35 {
    final f = _i('focal35_mm');
    if (f == null) return null;
    final real = _d('focal_mm');
    return real != null && (real - f).abs() < 1 ? null : '${f}mm (35mm 환산)';
  }

  String? get aperture {
    final f = _d('f_number');
    return f == null ? null : 'f/${_num(f)}';
  }

  String? get shutter {
    final t = _d('exposure_s');
    if (t == null) return null;
    if (t >= 0.3) return '${_num(t)}s';
    return '1/${(1 / t).round()}s';
  }

  String? get iso {
    final v = _i('iso');
    return v == null ? null : 'ISO $v';
  }

  String? get ev {
    final v = _d('exposure_bias');
    if (v == null) return null;
    if (v.abs() < 0.05) return '0 EV';
    return '${v > 0 ? '+' : '−'}${_num(v.abs())} EV';
  }

  /// "2026.12.20 13:59".
  String? get date {
    final d = _s('date_time');
    if (d == null) return null;
    final x = RegExp(r'^(\d{4})[:\-](\d{2})[:\-](\d{2})[ T](\d{2}):(\d{2})').firstMatch(d);
    if (x == null) return d;
    return '${x.group(1)}.${x.group(2)}.${x.group(3)} ${x.group(4)}:${x.group(5)}';
  }

  /// "2026.12.20".
  String? get day => date?.split(' ').first;

  String? get pixels {
    final w = _i('width'), h = _i('height');
    if (w == null || h == null) return null;
    final o = _i('orientation') ?? 1;
    final (a, b) = o >= 5 && o <= 8 ? (h, w) : (w, h);
    return '$a × $b · ${_num(a * b / 1e6)}MP';
  }

  String get fileSize {
    final b = _i('file_size') ?? 0;
    if (b >= 1 << 20) return '${_num(b / (1 << 20))} MB';
    return '${(b / 1024).round()} KB';
  }

  double? get lat => _d('gps_lat');
  double? get lon => _d('gps_lon');

  String? get gps {
    final a = lat, o = lon;
    if (a == null || o == null) return null;
    return '${a.abs().toStringAsFixed(5)}° ${a >= 0 ? 'N' : 'S'}, ${o.abs().toStringAsFixed(5)}° ${o >= 0 ? 'E' : 'W'}';
  }

  /// "35mm  f/2.8  1/250s  ISO 400".
  List<String> get exposure => [focal, aperture, shutter, iso].whereType<String>().toList();

  bool get hasShooting => camera != null || exposure.isNotEmpty;

  /// Every known field, grouped for the detail card: (group, [(label, value)]).
  List<(String, List<(String, String)>)> get groups {
    List<(String, String)> rows(List<(String, String?)> r) => [for (final (k, v) in r) if (v != null) (k, v)];
    final dist = _d('subject_distance_m');
    return [
      ('카메라', rows([('카메라', camera), ('렌즈', lens), ('일련번호', _s('body_serial'))])),
      (
        '노출',
        rows([
          ('초점거리', [focal, focal35].whereType<String>().join(' · ').ifEmpty),
          ('조리개', aperture),
          ('셔터 속도', shutter),
          ('ISO', _i('iso')?.toString()),
          ('노출 보정', ev),
          ('촬영 모드', _s('exposure_program')),
          ('노출 방식', _s('exposure_mode')),
          ('측광', _s('metering')),
          ('플래시', _s('flash')),
          ('화이트밸런스', [_s('white_balance'), _s('light_source')].whereType<String>().join(' · ').ifEmpty),
          ('장면', _s('scene')),
          ('피사체 거리', dist == null ? null : '${_num(dist, 2)} m'),
        ]),
      ),
      ('촬영', rows([('일시', date == null ? null : '$date${_s('offset') == null ? '' : '  (UTC${_s('offset')})'}'), ('위치', gps), if (_d('gps_alt_m') != null) ('고도', '${_d('gps_alt_m')!.round()} m')])),
      (
        '파일',
        rows([
          ('이름', fileName),
          ('형식', format.ifEmpty),
          ('해상도', pixels),
          ('용량', fileSize),
          ('색 공간', _s('color_space')),
          ('소프트웨어', _s('software')),
          ('작가', _s('artist')),
          ('저작권', _s('copyright')),
        ]),
      ),
    ].where((g) => g.$2.isNotEmpty).toList();
  }

  static Future<PhotoInfo?> load(String path) async {
    if (!File(path).existsSync()) return null;
    try {
      return PhotoInfo(await enginePhotoInfo(path));
    } catch (_) {
      return null;
    }
  }
}

extension on String {
  String? get ifEmpty => isEmpty ? null : this;
}

/// Glass pill over the photo with the essentials; click it for every field.
class PhotoInfoOverlay extends StatefulWidget {
  const PhotoInfoOverlay({super.key, required this.path, this.openUp = true});
  final String path;

  /// Card opens above the pill (pill at the bottom) or below it (pill at the top).
  final bool openUp;

  /// Remembered across photos and screens while the app runs.
  static final expanded = ValueNotifier<bool>(false);

  @override
  State<PhotoInfoOverlay> createState() => _PhotoInfoOverlayState();
}

class _PhotoInfoOverlayState extends State<PhotoInfoOverlay> {
  PhotoInfo? info;
  String? loaded;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PhotoInfoOverlay old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _load();
  }

  Future<void> _load() async {
    final path = widget.path;
    final i = await PhotoInfo.load(path);
    if (!mounted || path != widget.path) return;
    setState(() {
      info = i;
      loaded = path;
    });
  }

  @override
  Widget build(BuildContext context) {
    final i = info;
    if (i == null || loaded != widget.path) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: PhotoInfoOverlay.expanded,
      builder: (context, open, _) {
        final pill = _pill(i, open);
        final card = AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          alignment: widget.openUp ? Alignment.bottomLeft : Alignment.topLeft,
          child: open ? _card(i) : const SizedBox(width: 0, height: 0),
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: widget.openUp ? [card, pill] : [pill, card],
        );
      },
    );
  }

  Widget _pill(PhotoInfo i, bool open) {
    final cam = i.camera;
    final exp = i.exposure;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => PhotoInfoOverlay.expanded.value = !open,
        child: Tooltip(
          message: open ? '촬영 정보 닫기' : '촬영 정보 모두 보기',
          waitDuration: const Duration(milliseconds: 600),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 7, 12, 7),
            decoration: BoxDecoration(
              color: glassColor,
              borderRadius: BorderRadius.circular(100),
              border: Border.all(color: open ? accent.withValues(alpha: 0.6) : const Color(0x14FFFFFF)),
              boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 18, offset: Offset(0, 4))],
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.camera_outlined, size: 15, color: open ? accent : Colors.white70),
              const SizedBox(width: 8),
              if (cam != null) Text(cam, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
              if (cam != null && exp.isNotEmpty) Container(width: 1, height: 12, margin: const EdgeInsets.symmetric(horizontal: 10), color: Colors.white24),
              if (exp.isNotEmpty) Text(exp.join('   '), style: readout.copyWith(fontSize: 12, color: Colors.white.withValues(alpha: 0.86))),
              if (!i.hasShooting) Text('${i.format}  ·  ${i.pixels ?? ''}  ·  ${i.fileSize}', style: readout.copyWith(fontSize: 12, color: textDim)),
              const SizedBox(width: 6),
              Icon(open ? Icons.expand_more : Icons.expand_less, size: 16, color: textDim),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _card(PhotoInfo i) {
    final groups = i.groups;
    return Container(
      width: 320,
      constraints: const BoxConstraints(maxHeight: 460),
      margin: EdgeInsets.only(bottom: widget.openUp ? 8 : 0, top: widget.openUp ? 0 : 8),
      decoration: BoxDecoration(
        color: glassColor,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: const Color(0x14FFFFFF)),
        boxShadow: const [BoxShadow(color: Color(0x80000000), blurRadius: 24, offset: Offset(0, 6))],
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // Header: the four numbers photographers read first, like a camera's info screen.
          if (i.exposure.isNotEmpty) ...[
            Row(children: [
              for (final (label, v) in [('mm', i.focal), ('F', i.aperture), ('S', i.shutter), ('ISO', i._i('iso')?.toString())])
                if (v != null)
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(label, style: const TextStyle(fontSize: 10, color: accent, fontWeight: FontWeight.w700, letterSpacing: 0.6)),
                      const SizedBox(height: 2),
                      Text(v.replaceAll('mm', '').replaceAll('f/', ''),
                          style: readout.copyWith(fontSize: 15, fontWeight: FontWeight.w700), overflow: TextOverflow.ellipsis),
                    ]),
                  ),
            ]),
            const SizedBox(height: 10),
            const Divider(height: 1, color: borderColor),
          ],
          // Search memo (AI-written once, or by hand): what the photo shows, for search.
          Padding(padding: const EdgeInsets.only(top: 10, bottom: 2), child: MemoSection(path: widget.path)),
          const Padding(padding: EdgeInsets.only(top: 8), child: Divider(height: 1, color: borderColor)),
          for (final (g, rows) in groups) ...[
            Padding(
              padding: const EdgeInsets.only(top: 10, bottom: 4),
              child: Text(g, style: const TextStyle(fontSize: 11, color: textDim, fontWeight: FontWeight.w700, letterSpacing: 0.4)),
            ),
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2.5),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: 82, child: Text(k, style: const TextStyle(fontSize: 12, color: textDim))),
                  Expanded(child: SelectableText(v, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500))),
                ]),
              ),
          ],
        ]),
      ),
    );
  }
}
