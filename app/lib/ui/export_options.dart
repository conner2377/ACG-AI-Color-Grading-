// Export finishing options (like Lightroom's Export dialog): size, output sharpening,
// a text watermark and the file-name ending. The last choice is remembered.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/engine.dart';

import 'info_frame.dart';
import 'photo_info.dart';
import 'widgets.dart';

/// Output canvas shapes: id → (label, width / height).
const canvasShapes = <String, (String, double)>{
  '4:5': ('인스타 4:5', 4 / 5),
  '1:1': ('정사각 1:1', 1),
  '3:4': ('인스타 3:4', 3 / 4),
  '9:16': ('스토리 9:16', 9 / 16),
};

class ExportSettings {
  int longSide = 0; // 0 = original size
  double sharpen = 0; // 0 none .. 1 strong
  String watermark = ''; // text; empty = none
  String watermarkPos = 'br';
  String suffix = '_ACG';
  bool hiddenOn = false; // invisible watermark (engine/src/watermark.rs)
  String hidden = ''; // e.g. @insta_id · me@mail.com
  final frame = FrameOptions();

  /// Final canvas shape id (see [canvasShapes]); '' keeps the photo's shape. The photo and
  /// its frame are centered on a border of that shape, so nothing is cut.
  String canvas = '';
  double get canvasAspect => canvasShapes[canvas]?.$2 ?? 0;

  /// Longest hidden text, in UTF-8 bytes (watermark::MAX_TEXT).
  static const hiddenMax = 32;
  bool get hiddenUsed => hiddenOn && hidden.trim().isNotEmpty;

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
      ..suffix = m['suffix'] as String? ?? '_ACG'
      ..hiddenOn = m['hidden_on'] as bool? ?? false
      ..hidden = m['hidden'] as String? ?? ''
      ..canvas = canvasShapes.containsKey(m['canvas']) ? m['canvas'] as String : '';
    s.frame.read((m['frame'] as Map?)?.cast<String, dynamic>());
    return s;
  }

  Future<void> save() async => (await SharedPreferences.getInstance()).setString(
      _key, jsonEncode({'long_side': longSide, 'sharpen': sharpen, 'watermark': watermark, 'watermark_pos': watermarkPos, 'suffix': suffix, 'hidden_on': hiddenOn, 'hidden': hidden, 'frame': frame.toJson(), 'canvas': canvas}));

  bool get plain => longSide == 0 && sharpen == 0 && watermark.trim().isEmpty && !frame.on && !hiddenUsed && canvasAspect == 0;

  /// [toEngine] plus the info frame for [photo] (needs the photo's own shooting info).
  Future<Map<String, dynamic>?> forPhoto(Map<String, dynamic>? base, int quality, String photo, EngineSession s, Map<String, dynamic> recipe) async {
    if (!frame.on) return base;
    return addFrameOptions(base ?? await toEngine(quality), frame, photo, s, recipe, longSide: longSide);
  }

  /// Engine options (io::ExportOptions); renders the watermark text to a PNG first.
  Future<Map<String, dynamic>> toEngine(int quality) async {
    final o = <String, dynamic>{'quality': quality, 'long_side': longSide, 'sharpen': sharpen};
    if (hiddenUsed) o['hidden_mark'] = hidden.trim();
    if (canvasAspect > 0) o['canvas_aspect'] = canvasAspect;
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
  const ExportOptionsForm({super.key, required this.s, this.batch = false, this.preview, this.photo});
  final ExportSettings s;
  final bool batch;

  /// The current photo (for the frame preview).
  final ui.Image? preview;
  final String? photo;
  @override
  State<ExportOptionsForm> createState() => _ExportOptionsFormState();
}

class _ExportOptionsFormState extends State<ExportOptionsForm> {
  late final _wm = TextEditingController(text: widget.s.watermark);
  late final _suffix = TextEditingController(text: widget.s.suffix);
  late final _extra = TextEditingController(text: widget.s.frame.extra);
  late final _hidden = TextEditingController(text: widget.s.hidden);
  PhotoInfo? info;
  ui.Image? logo;

  @override
  void initState() {
    super.initState();
    final path = widget.photo;
    if (path != null) {
      PhotoInfo.load(path).then((i) {
        if (!mounted) return;
        setState(() => info = i);
        _loadLogo();
      });
    }
  }

  Future<void> _loadLogo() async {
    final st = frameStyleById(widget.s.frame.style);
    final l = await FrameLogos.load(info?.brand, dark: st?.dark ?? false);
    if (mounted) setState(() => logo = l);
  }

  @override
  void dispose() {
    _wm.dispose();
    _suffix.dispose();
    _extra.dispose();
    _hidden.dispose();
    super.dispose();
  }

  Widget _hiddenSection() {
    final s = widget.s;
    final bytes = utf8.encode(s.hidden.trim()).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Expanded(child: Text('숨은 서명 (보이지 않는 워터마크)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
          Switch(value: s.hiddenOn, onChanged: (v) => setState(() => s.hiddenOn = v)),
        ]),
        const Text('눈에 보이지 않게 사진 속 픽셀에 글자를 숨겨요. ACG로 보정했다는 표시도 함께 들어가요. '
            '크기를 줄이거나 SNS에 올려도 남지만, 사진을 자르거나 돌리면 사라져요.',
            style: TextStyle(color: textDim, fontSize: 11.5)),
        if (s.hiddenOn) ...[
          const SizedBox(height: 6),
          TextField(
            controller: _hidden,
            decoration: InputDecoration(
              isDense: true,
              hintText: '예: @내인스타 · me@mail.com',
              errorText: bytes > ExportSettings.hiddenMax ? '너무 길어요. 영문 ${ExportSettings.hiddenMax}자(한글 약 10자)까지 들어가요' : null,
              helperText: '$bytes / ${ExportSettings.hiddenMax} (영문 1, 한글 3씩)',
            ),
            onChanged: (v) => setState(() => s.hidden = v),
          ),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.fingerprint, size: 16),
            label: const Text('사진에서 숨은 서명 확인'),
            onPressed: _checkPhoto,
          ),
        ),
      ]),
    );
  }

  Future<void> _checkPhoto() => showMarkChecker(context);

  Widget _frameSection() {
    final f = widget.s.frame;
    final chips = [('', '없음', '프레임 없이 사진만'), for (final st in frameStyles) (st.id, st.name, st.desc)];
    final i = info;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('정보 프레임', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        const SizedBox(height: 2),
        const Text('사진 한쪽에 카메라·렌즈·노출값·날짜·로고를 넣어요', style: TextStyle(color: textDim, fontSize: 11.5)),
        const SizedBox(height: 8),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final (id, name, desc) in chips)
            Tooltip(
              message: desc,
              waitDuration: const Duration(milliseconds: 400),
              child: ChoiceChip(
                label: Text(name, style: const TextStyle(fontSize: 12.5)),
                selected: f.style == id,
                showCheckmark: false,
                selectedColor: accentDim,
                side: BorderSide(color: f.style == id ? accent : borderColor),
                onSelected: (_) {
                  setState(() => f.style = id);
                  _loadLogo();
                },
              ),
            ),
        ]),
        if (f.on) ...[
          const SizedBox(height: 10),
          SegmentedButton<String>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: const [
              ButtonSegment(value: 'bottom', label: Text('아래'), icon: Icon(Icons.border_bottom, size: 16)),
              ButtonSegment(value: 'top', label: Text('위'), icon: Icon(Icons.border_top, size: 16)),
              ButtonSegment(value: 'left', label: Text('왼쪽'), icon: Icon(Icons.border_left, size: 16)),
              ButtonSegment(value: 'right', label: Text('오른쪽'), icon: Icon(Icons.border_right, size: 16)),
            ],
            selected: {f.side},
            onSelectionChanged: (v) => setState(() => f.side = v.first),
          ),
          const SizedBox(height: 4),
          Row(children: [
            const Expanded(child: Text('브랜드 로고', style: TextStyle(fontSize: 13))),
            Switch(value: f.logo, onChanged: (v) => setState(() => f.logo = v)),
          ]),
          TextField(
            controller: _extra,
            decoration: const InputDecoration(isDense: true, hintText: '추가 문구 (예: @내계정, 사진 제목) · 비워도 돼요'),
            onChanged: (v) => setState(() => f.extra = v),
          ),
          if (i != null && !i.hasShooting)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('이 사진에는 촬영 정보(EXIF)가 없어서 파일 정보만 들어가요.', style: TextStyle(color: textDim, fontSize: 11.5)),
            ),
          if (widget.batch)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('여러 장 저장할 때는 사진마다 자기 촬영 정보가 들어가요.', style: TextStyle(color: textDim, fontSize: 11.5)),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('실제 로고를 쓰려면 ${FrameLogos.dir.path} 에 sony.png, canon.png 같은 이름으로 넣어 주세요.',
                style: const TextStyle(color: textDim, fontSize: 11)),
          ),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    Widget row(String label, Widget child) => Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          child: Row(children: [SizedBox(width: 92, child: Text(label, style: const TextStyle(fontSize: 13))), Expanded(child: child)]),
        );
    final img = widget.preview;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (img != null) ...[
        const Padding(
          padding: EdgeInsets.fromLTRB(8, 0, 8, 6),
          child: Text('저장될 모습', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        ),
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280, maxWidth: 400),
            child: DecoratedBox(
              decoration: const BoxDecoration(boxShadow: [BoxShadow(color: Color(0x80000000), blurRadius: 16, offset: Offset(0, 4))]),
              child: OutputPreview(
                image: img,
                info: info,
                o: s.frame,
                logo: s.frame.logo ? logo : null,
                canvasAspect: s.canvasAspect,
                watermark: s.watermark,
                watermarkPos: s.watermarkPos,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('비율', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final (id, label) in [('', '사진 그대로'), for (final e in canvasShapes.entries) (e.key, e.value.$1)])
              ChoiceChip(label: Text(label), selected: s.canvas == id, showCheckmark: false, onSelected: (_) => setState(() => s.canvas = id)),
          ]),
          const SizedBox(height: 4),
          const Text('사진을 자르지 않고 여백(정보 프레임 색)을 붙여 비율을 맞춰요. 정보 프레임과 함께 인스타에 그대로 올릴 수 있어요.',
              style: TextStyle(color: textDim, fontSize: 11.5)),
        ]),
      ),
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
      const Divider(height: 18),
      _hiddenSection(),
      const Divider(height: 18),
      _frameSection(),
      const Divider(height: 18),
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


/// Check a photo for the ACG hidden signature. With [path] it checks that file right away;
/// otherwise the user picks one.
Future<void> showMarkChecker(BuildContext context, {String? path}) async {
  var target = path;
  if (target == null) {
    final f = await openFile(acceptedTypeGroups: [
      const XTypeGroup(label: '사진', extensions: ['jpg', 'jpeg', 'png', 'tif', 'tiff', 'webp'])
    ]);
    if (f == null) return;
    target = f.path;
  }
  String msg;
  bool found = false;
  try {
    final t = await engineReadMark(target);
    found = t != null;
    msg = t == null ? '이 사진에서는 ACG 숨은 서명을 찾지 못했어요. (서명 없이 저장했거나, 자르거나 너무 작게 줄인 사진이에요)' : 'ACG로 보정된 사진이에요.\n숨은 서명: ${t.isEmpty ? '(글자 없음)' : t}';
  } catch (e) {
    msg = '사진을 읽지 못했어요: $e';
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      icon: Icon(found ? Icons.verified_outlined : Icons.fingerprint, color: found ? accent : textDim, size: 30),
      title: Text(target!.split(RegExp(r'[\\/]')).last),
      content: SelectableText(msg),
      actions: [
        TextButton(
          onPressed: () {
            Navigator.pop(c);
            showMarkChecker(context);
          },
          child: const Text('다른 사진 확인'),
        ),
        FilledButton(onPressed: () => Navigator.pop(c), child: const Text('닫기')),
      ],
    ),
  );
}
