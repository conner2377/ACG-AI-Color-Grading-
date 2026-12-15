// Export finishing options (like Lightroom's Export dialog): size, output sharpening,
// a text watermark and the file-name ending. The last choice is remembered.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widgets.dart';

class ExportSettings {
  int longSide = 0; // 0 = original size
  double sharpen = 0; // 0 none .. 1 strong
  String watermark = ''; // text; empty = none
  String watermarkPos = 'br';
  String suffix = '_ACG';

  static const _key = 'export.settings';

  static Future<ExportSettings> load() async {
    final s = ExportSettings();
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null) return s;
    final m = jsonDecode(raw) as Map<String, dynamic>;
    s
      ..longSide = (m['long_side'] as num?)?.toInt() ?? 0
      ..sharpen = (m['sharpen'] as num?)?.toDouble() ?? 0
      ..watermark = m['watermark'] as String? ?? ''
      ..watermarkPos = m['watermark_pos'] as String? ?? 'br'
      ..suffix = m['suffix'] as String? ?? '_ACG';
    return s;
  }

  Future<void> save() async => (await SharedPreferences.getInstance()).setString(
      _key, jsonEncode({'long_side': longSide, 'sharpen': sharpen, 'watermark': watermark, 'watermark_pos': watermarkPos, 'suffix': suffix}));

  bool get plain => longSide == 0 && sharpen == 0 && watermark.trim().isEmpty;

  /// Engine options (io::ExportOptions); renders the watermark text to a PNG first.
  Future<Map<String, dynamic>> toEngine(int quality) async {
    final o = <String, dynamic>{'quality': quality, 'long_side': longSide, 'sharpen': sharpen};
    final text = watermark.trim();
    if (text.isNotEmpty) {
      o['watermark'] = await _renderText(text);
      o['watermark_pos'] = watermarkPos;
      o['watermark_size'] = (0.025 * text.length).clamp(0.12, 0.45);
      o['watermark_opacity'] = 0.85;
    }
    return o;
  }

  static Future<String> _renderText(String text) async {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: const TextStyle(color: Colors.white, fontSize: 96, fontWeight: FontWeight.w600, shadows: [Shadow(blurRadius: 8, color: Colors.black54)]),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final rec = ui.PictureRecorder();
    tp.paint(Canvas(rec), const Offset(12, 12));
    final img = await rec.endRecording().toImage(tp.width.ceil() + 24, tp.height.ceil() + 24);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    final f = File('${Directory.systemTemp.path}${Platform.pathSeparator}acg_watermark.png');
    await f.writeAsBytes(png!.buffer.asUint8List());
    return f.path;
  }
}

/// The finishing part of the export dialog.
class ExportOptionsForm extends StatefulWidget {
  const ExportOptionsForm({super.key, required this.s, this.batch = false});
  final ExportSettings s;
  final bool batch;
  @override
  State<ExportOptionsForm> createState() => _ExportOptionsFormState();
}

class _ExportOptionsFormState extends State<ExportOptionsForm> {
  late final _wm = TextEditingController(text: widget.s.watermark);
  late final _suffix = TextEditingController(text: widget.s.suffix);

  @override
  void dispose() {
    _wm.dispose();
    _suffix.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    Widget row(String label, Widget child) => Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          child: Row(children: [SizedBox(width: 92, child: Text(label, style: const TextStyle(fontSize: 13))), Expanded(child: child)]),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      row(
        '크기',
        DropdownButton<int>(
          isExpanded: true,
          value: s.longSide,
          items: const [
            DropdownMenuItem(value: 0, child: Text('원본 그대로')),
            DropdownMenuItem(value: 3840, child: Text('긴 변 3840px (4K)')),
            DropdownMenuItem(value: 2048, child: Text('긴 변 2048px (SNS 고화질)')),
            DropdownMenuItem(value: 1080, child: Text('긴 변 1080px (메신저)')),
          ],
          onChanged: (v) => setState(() => s.longSide = v ?? 0),
        ),
      ),
      row(
        '출력 선명도',
        DropdownButton<double>(
          isExpanded: true,
          value: s.sharpen,
          items: const [
            DropdownMenuItem(value: 0.0, child: Text('없음')),
            DropdownMenuItem(value: 0.3, child: Text('약하게')),
            DropdownMenuItem(value: 0.6, child: Text('보통 (화면·SNS 추천)')),
            DropdownMenuItem(value: 1.0, child: Text('강하게 (인쇄)')),
          ],
          onChanged: (v) => setState(() => s.sharpen = v ?? 0),
        ),
      ),
      row(
        '워터마크',
        TextField(
          controller: _wm,
          decoration: const InputDecoration(isDense: true, hintText: '예: © 내 이름 (비우면 없음)'),
          onChanged: (v) => setState(() => s.watermark = v),
        ),
      ),
      if (s.watermark.trim().isNotEmpty)
        row(
          '위치',
          DropdownButton<String>(
            isExpanded: true,
            value: s.watermarkPos,
            items: const [
              DropdownMenuItem(value: 'br', child: Text('오른쪽 아래')),
              DropdownMenuItem(value: 'bl', child: Text('왼쪽 아래')),
              DropdownMenuItem(value: 'tr', child: Text('오른쪽 위')),
              DropdownMenuItem(value: 'tl', child: Text('왼쪽 위')),
              DropdownMenuItem(value: 'c', child: Text('가운데')),
            ],
            onChanged: (v) => setState(() => s.watermarkPos = v ?? 'br'),
          ),
        ),
      if (widget.batch)
        row(
          '파일 이름 뒤',
          TextField(
            controller: _suffix,
            decoration: const InputDecoration(isDense: true, hintText: '_ACG'),
            onChanged: (v) => s.suffix = v.replaceAll(RegExp(r'[\\/:*?"<>|]'), ''),
          ),
        ),
      const Padding(
        padding: EdgeInsets.fromLTRB(8, 2, 8, 0),
        child: Text('마지막에 고른 설정을 기억해요.', style: TextStyle(color: textDim, fontSize: 11.5)),
      ),
    ]);
  }
}
