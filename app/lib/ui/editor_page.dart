// Editor shell: top bar, photo viewer (with before/after split and crop overlay),
// and a right-hand panel with one tab per tool, selected from a vertical rail.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../engine/engine.dart';
import 'adjust_tab.dart';
import 'agent_chat.dart';
import 'crop.dart';
import 'editor_controller.dart';
import 'export_options.dart';
import 'info_frame.dart';
import 'learn_tab.dart';
import 'looks_tab.dart';
import 'mask_tab.dart';
import 'organizer_page.dart';
import 'photo_info.dart';
import 'widgets.dart';

final _photoTypes = XTypeGroup(label: '사진', extensions: photoExtensions);

class EditorPage extends StatefulWidget {
  const EditorPage({super.key, this.initialPhoto, this.initialTab = 0});

  /// Photo to open at start (e.g. "Open with" from Explorer).
  final String? initialPhoto;
  final int initialTab;
  @override
  State<EditorPage> createState() => _EditorPageState();
}

/// One tool tab: rail label, icon, panel title and a one-line description.
typedef _Tool = (String, IconData, String, String);

const _tools = <_Tool>[
  ('자동', Icons.auto_fix_high, '자동 보정', '사진을 분석해 기본 보정과 어울리는 룩을 골라요'),
  ('룩', Icons.filter_vintage_outlined, '룩', 'LUT처럼 확실한 색감, 사진에 맞춰 세기를 자동 조절'),
  ('AI', Icons.auto_awesome_outlined, 'AI 보정', 'AI가 사진을 분석해 직접 보정해요 · 말로 부탁해도 돼요'),
  ('배우기', Icons.school_outlined, 'AI와 함께 배우며 보정', '어떤 값을 얼마나, 왜 만지는지 AI가 알려주고 직접 움직이며 배워요'),
  ('자르기', Icons.crop_rotate, '자르기 · 회전', '비율, 수평, 90° 회전, 반전'),
  ('마스크', Icons.layers_outlined, '부분 보정', '피사체·하늘·배경을 따로, 그라디언트·브러시로 원하는 곳만'),
  ('지우기', Icons.healing_outlined, 'AI 지우기', '지우고 싶은 곳을 칠하면 AI가 자연스럽게 채워요'),
  ('빛', Icons.wb_sunny_outlined, '빛', '노출 · 대비 · 톤'),
  ('색', Icons.palette_outlined, '색', '화이트 밸런스 · 채도 · 색상 혼합'),
  ('커브', Icons.show_chart, '톤 커브', 'RGB · 채널별 커브'),
  ('그레이딩', Icons.contrast, '컬러 그레이딩', '섀도우 · 미드톤 · 하이라이트 색'),
  ('효과', Icons.grain, '효과', '디테일 · 노이즈 · 필름 · 렌즈'),
];
const _cropTab = 4;
const _maskTab = 5;
const _eraseTab = 6;

class _EditorPageState extends State<EditorPage> {
  final c = EditorController();
  int tab = 0;
  bool dragOver = false;

  @override
  void initState() {
    super.initState();
    c.addListener(_onChange);
    c.loadFavorites();
    c.loadRecent();
    c.refreshModels();
    tab = widget.initialTab.clamp(0, _tools.length - 1);
    final first = widget.initialPhoto;
    if (first != null) {
      c.openPhoto(first).then((_) {
        if (tab == _cropTab) c.setCropping(true);
      });
    } else {
      c.refreshTemplateThumbs();
    }
  }

  void _onChange() {
    final want = c.requestTab;
    if (want != null) {
      c.requestTab = null;
      final i = _tools.indexWhere((t) => t.$1 == want);
      if (i >= 0 && i != tab) WidgetsBinding.instance.addPostFrameCallback((_) => _setTab(i));
    }
    if (c.notice != null) {
      final msg = c.notice!;
      c.notice = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
      });
    }
    if (c.error != null) {
      final msg = c.error!;
      c.error = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      });
    }
    setState(() {});
  }

  @override
  void dispose() {
    c.removeListener(_onChange);
    c.flushAutosave();
    c.session?.close();
    super.dispose();
  }

  void _setTab(int i) {
    if (tab == _maskTab && i != _maskTab && c.selectedMask != null) c.selectMask(null);
    // Open the AI models while the user looks at the tool (the erase model takes ~10 s).
    if (i == _eraseTab && c.models['erase'] == true) engineWarmup(2);
    if (i == _eraseTab && c.models['pick'] == true) engineWarmup(3).then((_) => engineWarmup(4));
    if (i == _maskTab && c.models['subject'] == true) engineWarmup(0);
    setState(() => tab = i);
    if (c.cropping != (i == _cropTab)) c.setCropping(i == _cropTab);
  }

  Future<void> _openPath(String path) async {
    if (tab == _cropTab) _setTab(0);
    await c.openPhoto(path);
  }

  /// Photo merge: HDR from bracketed exposures, or a panorama from overlapping frames.
  Future<void> _merge() async {
    final files = await openFiles(acceptedTypeGroups: [_photoTypes]);
    if (files.length < 2 || !mounted) {
      if (files.length == 1) c.setError('합칠 사진을 2장 이상 골라 주세요');
      return;
    }
    final paths = [for (final f in files) f.path]..sort();
    final pano = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('사진 ${paths.length}장 합치기'),
        content: const SizedBox(
          width: 380,
          child: Text(
              'HDR: 같은 자리에서 밝기만 다르게 찍은 사진을 합쳐, 하늘도 안 날아가고 그늘도 안 뭉개지게 만들어요.\n\n'
              '파노라마: 몸을 돌려 가며 옆으로(또는 위아래로) 겹치게 찍은 사진을 한 장으로 이어 붙여요. 파일 이름 순서대로 이어요.\n\n'
              '결과는 첫 사진 옆에 16비트 PNG로 저장되고 바로 열려요.',
              style: TextStyle(height: 1.5, fontSize: 13)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          OutlinedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('파노라마')),
          FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('HDR')),
        ],
      ),
    );
    if (pano == null) return;
    final first = paths.first;
    final out = p.join(p.dirname(first), '${p.basenameWithoutExtension(first)}_${pano ? '파노라마' : 'HDR'}.png');
    final ok = await c.withBusy(pano ? '파노라마를 이어 붙이는 중…' : 'HDR로 합치는 중…', () async {
      await engineMerge(panorama: pano, paths: paths, out: out);
      return true;
    });
    if (ok == true && mounted) await _openPath(out);
  }

  Future<void> _open() async {
    final f = await openFile(acceptedTypeGroups: [_photoTypes]);
    if (f != null) await _openPath(f.path);
  }

  /// 0 = 보정 (start screen / editor), 1 = 사진 정리.
  int mode = 0;

  /// AI 에이전트 chat beside the editor; the history stays when it is closed. Open by
  /// default on wide windows so it is the first thing people see.
  bool agentOpen = false;
  bool _agentDefaulted = false;

  /// Editor shows the photo as it will be exported (info frame, ratio, watermark).
  bool frameView = false;
  ExportSettings? _frameSettings;
  PhotoInfo? _frameInfo;
  String? _frameInfoPath;
  ui.Image? _frameLogo;

  Future<void> _loadFrameView() async {
    final st = await ExportSettings.load();
    final path = c.path;
    PhotoInfo? info = _frameInfoPath == path ? _frameInfo : null;
    if (path != null && info == null) info = await PhotoInfo.load(path).catchError((_) => null);
    final logo = info != null && st.frame.logo ? await FrameLogos.load(info.brand, dark: frameStyleById(st.frame.style)?.dark ?? false) : null;
    if (!mounted) return;
    setState(() {
      _frameSettings = st;
      _frameInfo = info;
      _frameInfoPath = path;
      _frameLogo = logo;
    });
  }

  Future<void> _toggleFrameView() async {
    if (frameView) {
      setState(() => frameView = false);
      return;
    }
    await _loadFrameView();
    if (!mounted) return;
    setState(() => frameView = true);
    final st = _frameSettings;
    if (st != null && !st.frame.on && st.canvasAspect == 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('정보 프레임·비율이 꺼져 있어요. 내보내기 창에서 프레임 스타일이나 인스타 비율을 고르면 여기에도 바로 보여요.')));
    }
  }
  final agent = AgentSession();

  void _organize() => setState(() => mode = 1);

  Future<void> _editFromOrganizer(String path) async {
    setState(() => mode = 0);
    await _openPath(path);
  }

  Future<void> _saveWork() async {
    if (!c.hasPhoto) return;
    final now = DateTime.now();
    final ctrl = TextEditingController(
        text: '${(c.recipe['name'] as String?)?.isNotEmpty == true ? '${c.recipe['name']} · ' : ''}'
            '${now.month}/${now.day} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}');
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('작업 저장'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(labelText: '이름')),
          const SizedBox(height: 10),
          const Text('이 사진의 지금 보정 상태를 저장해요. 나중에 사진을 다시 열고 "저장한 작업"에서 언제든 불러올 수 있어요. '
              '마지막 작업은 따로 저장하지 않아도 자동으로 이어져요.',
              style: TextStyle(color: textDim, fontSize: 12, height: 1.5)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('저장')),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) await c.saveWork(name);
  }

  Future<void> _savedWorks() async {
    if (!c.hasPhoto) return;
    await showDialog<void>(context: context, builder: (_) => _SavedWorksDialog(c: c, onSaveNew: _saveWork));
  }

  void _toggleCompare() {
    if (!c.hasPhoto) return;
    c.compareSplit = !c.compareSplit;
    c.touch();
  }

  Future<void> _export() async {
    if (!c.hasPhoto) return;
    final settings = await ExportSettings.load();
    if (!mounted) return;
    final choice = await showDialog<(String, int)>(context: context, builder: (_) => _ExportDialog(settings: settings, preview: c.preview, photo: c.path));
    if (choice == null) return;
    final (ext, quality) = choice;
    await settings.save();
    var options = settings.plain ? null : await settings.toEngine(quality);
    final base = p.basenameWithoutExtension(c.path!);
    final loc = await getSaveLocation(
      suggestedName: '${base}_ACG.$ext',
      acceptedTypeGroups: [XTypeGroup(label: ext.toUpperCase(), extensions: [ext])],
    );
    if (loc == null) return;
    var out = loc.path;
    if (p.extension(out).isEmpty) out = '$out.$ext';
    final ok = await c.withBusy('원본 해상도로 저장하는 중…', () async {
      options = await settings.forPhoto(options, quality, c.path!, c.session!, c.recipe);
      await c.session!.export(c.recipe, out, jpegQuality: quality, options: options);
      return true;
    });
    if (frameView) unawaited(_loadFrameView());
    if (ok == true && mounted) {
      // Read the hidden signature back from the saved file, so the user knows it is in.
      String note = '';
      if (settings.hiddenUsed) {
        final t = await engineReadMark(out).catchError((_) => null);
        note = t != null ? ' · 숨은 서명 확인됨 ($t)' : ' · 숨은 서명을 읽지 못했어요';
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('저장했어요: $out$note'),
        action: settings.hiddenUsed ? SnackBarAction(label: '서명 보기', onPressed: () => showMarkChecker(context, path: out)) : null,
      ));
    }
  }

  /// Apply the current look to many photos at once.
  Future<void> _batch() async {
    if (!c.hasPhoto) return;
    final files = await openFiles(acceptedTypeGroups: [_photoTypes]);
    if (files.isEmpty || !mounted) return;
    final preset = c.activePreset;
    final settings = await ExportSettings.load();
    if (!mounted) return;
    final choice = await showDialog<(String, int, bool)>(
      context: context,
      builder: (_) => _ExportDialog.batch(count: files.length, lookName: preset?['name'] as String? ?? '지금 보정',
          settings: settings, preview: c.preview, photo: c.path),
    );
    if (choice == null) return;
    await settings.save();
    final dir = await getDirectoryPath(confirmButtonText: '여기에 저장');
    if (dir == null) return;
    final (ext, quality, perPhoto) = choice;
    final options = settings.plain ? null : await settings.toEngine(quality);
    final n = await c.withBusy('여러 장 저장하는 중… 0/${files.length}', () {
      return c.batchExport([for (final f in files) f.path], dir, ext, quality,
          perPhotoBase: perPhoto, options: options, settings: settings, suffix: settings.suffix, onProgress: (d) {
        c.busy = '여러 장 저장하는 중… $d/${files.length}';
        c.touch();
      });
    });
    if (n != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$n장을 저장했어요: $dir')));
    }
  }

  // ---------------------------------------------------------------- viewer

  Widget _viewer() {
    final img = c.showOriginal ? c.original : c.preview;
    if (img == null) {
      return const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: accent)));
    }
    final picture = SizedBox.expand(child: RawImage(image: img, fit: BoxFit.contain, filterQuality: FilterQuality.medium));
    if (c.cropping && !c.showOriginal) {
      return Stack(children: [
        Positioned.fill(child: picture),
        Positioned.fill(child: CropOverlay(c: c, image: img)),
      ]);
    }
    if (c.pickMode != null && !c.showOriginal) {
      return Stack(children: [
        Positioned.fill(child: picture),
        Positioned.fill(
          child: LayoutBuilder(builder: (context, box) {
            final iw = img.width.toDouble(), ih = img.height.toDouble();
            final k = math.min(box.maxWidth / iw, box.maxHeight / ih);
            final rect = Rect.fromLTWH((box.maxWidth - iw * k) / 2, (box.maxHeight - ih * k) / 2, iw * k, ih * k);
            return MouseRegion(
              cursor: SystemMouseCursors.precise,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) {
                  final p = d.localPosition;
                  if (rect.contains(p)) c.pickAt(Offset((p.dx - rect.left) / rect.width, (p.dy - rect.top) / rect.height));
                },
              ),
            );
          }),
        ),
      ]);
    }
    if ((tab == _maskTab || tab == _eraseTab) && !c.showOriginal) {
      return Stack(children: [
        Positioned.fill(child: picture),
        Positioned.fill(child: MaskCanvas(c: c, image: img, erase: tab == _eraseTab)),
      ]);
    }
    final fs = _frameSettings;
    if (frameView && fs != null && !c.showOriginal) {
      return Center(
        child: OutputPreview(
          image: img,
          info: _frameInfoPath == c.path ? _frameInfo : null,
          o: fs.frame,
          logo: _frameLogo,
          canvasAspect: fs.canvasAspect,
          watermark: fs.watermark,
          watermarkPos: fs.watermarkPos,
        ),
      );
    }
    final before = c.original;
    if (c.compareSplit && before != null && c.preview != null) {
      return LayoutBuilder(builder: (context, box) {
        final x = box.maxWidth * c.splitPos;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (d) {
            c.splitPos = (c.splitPos + d.delta.dx / box.maxWidth).clamp(0.02, 0.98);
            c.touch();
          },
          onTapDown: (d) {
            c.splitPos = (d.localPosition.dx / box.maxWidth).clamp(0.02, 0.98);
            c.touch();
          },
          child: Stack(children: [
            Positioned.fill(child: RawImage(image: c.preview, fit: BoxFit.contain, filterQuality: FilterQuality.medium)),
            Positioned.fill(
              child: ClipRect(
                clipper: _LeftClipper(x),
                child: SizedBox.expand(child: RawImage(image: before, fit: BoxFit.contain, filterQuality: FilterQuality.medium)),
              ),
            ),
            Positioned(left: x - 0.75, top: 0, bottom: 0, child: Container(width: 1.5, color: Colors.white)),
            Positioned(
              left: x - 16,
              top: box.maxHeight / 2 - 16,
              child: Container(
                width: 32,
                height: 32,
                decoration: const BoxDecoration(
                    color: Colors.white, shape: BoxShape.circle, boxShadow: [BoxShadow(blurRadius: 8, color: Colors.black45)]),
                child: const Icon(Icons.unfold_more, color: Colors.black87, size: 18, textDirection: TextDirection.ltr),
              ),
            ),
            const Positioned(left: 12, top: 12, child: _Tag('원본')),
            const Positioned(right: 12, top: 12, child: _Tag('보정')),
          ]),
        );
      });
    }
    return GestureDetector(
      onLongPressStart: (_) => setState(() => c.showOriginal = true),
      onLongPressEnd: (_) => setState(() => c.showOriginal = false),
      child: InteractiveViewer(maxScale: 8, child: picture),
    );
  }

  Widget _viewerArea() => Stack(children: [
        Positioned.fill(child: Padding(padding: const EdgeInsets.all(28), child: _viewer())),
        // Viewfinder frame lines around the photo area.
        const Positioned.fill(child: FrameCorners(color: Color(0x26FFFFFF), length: 20, width: 1.5, inset: 12)),
        if (c.busy != null)
          Positioned(
            top: 16,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                decoration: BoxDecoration(
                  color: glassColor,
                  borderRadius: BorderRadius.circular(100),
                  boxShadow: const [BoxShadow(color: Color(0x80000000), blurRadius: 24, offset: Offset(0, 6))],
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const ApertureSpinner(size: 15),
                  const SizedBox(width: 10),
                  Text(c.busy!, style: readout.copyWith(fontSize: 12.5)),
                ]),
              ),
            ),
          ),
        if (c.showOriginal) const Positioned(left: 28, top: 28, child: _Tag('원본')),
      // Shooting info (EXIF) of the photo, next to it.
      if (c.path != null && !c.cropping && c.pickMode == null && tab != _maskTab && tab != _eraseTab)
        Positioned(left: 20, bottom: 18, child: PhotoInfoOverlay(path: c.path!)),
      ]);

  // ---------------------------------------------------------------- tools

  Widget _panel() => switch (tab) {
        0 => AutoPanel(c),
        1 => LooksPanel(c),
        2 => AiPanel(c),
        3 => LearnPanel(c),
        4 => CropPanel(c),
        5 => MaskPanel(c),
        6 => ErasePanel(c),
        7 => LightPanel(c),
        8 => ColorPanel(c),
        9 => CurvePanel(c),
        10 => GradingPanel(c),
        _ => EffectsPanel(c),
      };

  Widget _panelHeader() {
    final t = _tools[tab];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 18, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(t.$3, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, letterSpacing: -0.6)),
        const SizedBox(height: 4),
        Text(t.$4, style: const TextStyle(color: textDim, fontSize: 12)),
      ]),
    );
  }

  /// Vertical tool rail (desktop).
  Widget _rail() => Container(
        width: 76,
        color: bgColor,
        child: Material(type: MaterialType.transparency, child: ListView(padding: const EdgeInsets.symmetric(vertical: 10), children: [
          for (var i = 0; i < _tools.length; i++) ...[
            if (i == _cropTab || i == _eraseTab + 1) const Divider(height: 14, indent: 22, endIndent: 22, color: borderColor),
            _RailItem(tool: _tools[i], selected: tab == i, onTap: () => _setTab(i)),
          ],
        ])),
      );

  /// Horizontal tool strip (narrow windows).
  Widget _strip() => SizedBox(
        height: 66,
        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 8), children: [
          for (var i = 0; i < _tools.length; i++)
            SizedBox(width: 62, child: _RailItem(tool: _tools[i], selected: tab == i, onTap: () => _setTab(i), compact: true)),
        ]),
      );

  // ---------------------------------------------------------------- top bar

  Widget _iconBtn(String tip, IconData icon, VoidCallback? onTap, {bool active = false}) => IconButton(
        tooltip: tip,
        onPressed: onTap,
        style: IconButton.styleFrom(
          backgroundColor: active ? accentDim : null,
          shape: const CircleBorder(),
          hoverColor: const Color(0x14FFFFFF),
        ),
        icon: Icon(icon, size: 19, color: active ? accent : null),
      );

  Widget _modeTab(String label, IconData icon, int m, bool wide) {
    final on = mode == m;
    return GestureDetector(
      onTap: () => setState(() => mode = m),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: EdgeInsets.symmetric(horizontal: wide ? 16 : 11, vertical: 7),
          decoration: BoxDecoration(
            color: on ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(100),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (wide) ...[Icon(icon, size: 16, color: on ? onAccent : textDim), const SizedBox(width: 7)],
            Text(label, style: TextStyle(fontSize: 13, fontWeight: on ? FontWeight.w700 : FontWeight.w500, color: on ? onAccent : textDim)),
          ]),
        ),
      ),
    );
  }

  Widget _modeSwitch(bool wide) => Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(color: fieldColor, borderRadius: BorderRadius.circular(100)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          _modeTab('보정', Icons.tune, 0, wide),
          _modeTab('사진 정리', Icons.photo_library_outlined, 1, wide),
        ]),
      );

  Widget _topBar(bool wide) {
    final has = c.hasPhoto && mode == 0;
    return Container(
      height: 60,
      padding: const EdgeInsets.only(left: 14, right: 14),
      color: bgColor,
      child: Row(children: [
        InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () {
            setState(() => mode = 0);
            if (c.hasPhoto) c.closePhoto();
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: AcgLogo(size: 15, showText: wide),
          ),
        ),
        SizedBox(width: wide ? 18 : 2),
        _modeSwitch(wide),
        if (has && wide)
          Flexible(
            child: Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(p.basename(c.path!),
                  overflow: TextOverflow.ellipsis, style: const TextStyle(color: textDim, fontSize: 12.5)),
            ),
          ),
        const Spacer(),
        if (mode == 0) ...[
          _AgentButton(open: agentOpen, wide: wide, onTap: () => setState(() => agentOpen = !agentOpen)),
          const SizedBox(width: 6),
        ],
        if (mode == 0 && wide) _iconBtn('사진 열기 (Ctrl+O)', Icons.folder_open_outlined, _open),
        if (mode == 0 && wide) _iconBtn('여러 장 합치기 (HDR·파노라마)', Icons.layers_outlined, _merge),
        if (mode == 0 && wide) _iconBtn('숨은 서명 확인 (사진 고르기)', Icons.fingerprint, () => showMarkChecker(context)),
        if (has) ...[
          _iconBtn('되돌리기 (Ctrl+Z)', Icons.undo, c.canUndo ? c.undo : null),
          if (wide) _iconBtn('다시 하기 (Ctrl+Y)', Icons.redo, c.canRedo ? c.redo : null),
          if (wide) _iconBtn('처음으로', Icons.restart_alt, c.reset),
          _iconBtn('전후 비교 (\\)', Icons.compare, _toggleCompare, active: c.compareSplit),
          _iconBtn('정보 프레임·비율 보기 (저장될 모습)', Icons.crop_portrait, _toggleFrameView, active: frameView),
          _iconBtn('날아간 곳·뭉개진 곳 표시', Icons.warning_amber_rounded, c.toggleClipWarning, active: c.clipWarning),
          if (wide) ...[
            _iconBtn('작업 저장 (Ctrl+S)', Icons.bookmark_add_outlined, _saveWork),
            _iconBtn('저장한 작업 ${c.savedWorks.isEmpty ? '' : '(${c.savedWorks.length})'}', Icons.history, _savedWorks),
            _iconBtn('같은 보정으로 여러 장 내보내기', Icons.burst_mode_outlined, _batch),
          ] else
            PopupMenuButton<int>(
              icon: const Icon(Icons.more_horiz, size: 19),
              onSelected: (v) => switch (v) {
                0 => c.reset(),
                1 => _saveWork(),
                2 => _savedWorks(),
                _ => _batch(),
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 1, child: Text('작업 저장')),
                PopupMenuItem(value: 2, child: Text('저장한 작업')),
                PopupMenuItem(value: 0, child: Text('처음으로')),
                PopupMenuItem(value: 3, child: Text('여러 장 내보내기')),
              ],
            ),
          SizedBox(width: wide ? 8 : 2),
          GradientButton(label: '내보내기', icon: wide ? Icons.ios_share : null, onPressed: _export),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final has = c.hasPhoto;
    if (!_agentDefaulted) {
      _agentDefaulted = true;
      agentOpen = MediaQuery.sizeOf(context).width >= 1200;
    }

    final Widget body;
    if (!has) {
      body = Stack(children: [
        Positioned.fill(child: StartScreen(c: c, onOpen: _open, onOpenPath: _openPath, onOrganize: _organize, onMerge: _merge)),
        if (c.busy != null)
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black54,
              child: Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.4, color: accent)),
                  const SizedBox(height: 12),
                  Text(c.busy!, style: readout.copyWith(fontSize: 13)),
                ]),
              ),
            ),
          ),
      ]);
    } else if (wide) {
      body = Row(children: [
        Expanded(child: _viewerArea()),
        Container(
          width: 360,
          margin: const EdgeInsets.only(bottom: 10),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: surfaceColor, borderRadius: BorderRadius.circular(16)),
          child: Material(type: MaterialType.transparency, child: Column(children: [_panelHeader(), Expanded(child: _panel())])),
        ),
        _rail(),
      ]);
    } else {
      body = Column(children: [
        Expanded(child: _viewerArea()),
        Container(
          height: 380,
          clipBehavior: Clip.antiAlias,
          decoration: const BoxDecoration(color: surfaceColor, borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
          child: SafeArea(
            top: false,
            child: Material(type: MaterialType.transparency, child: Column(children: [
              _strip(),
              const Divider(height: 1, color: borderColor),
              Expanded(child: _panel()),
            ])),
          ),
        ),
      ]);
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): c.undo,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): c.redo,
        const SingleActivator(LogicalKeyboardKey.keyO, control: true): _open,
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): _export,
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): _saveWork,
        const SingleActivator(LogicalKeyboardKey.backslash): _toggleCompare,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: bgColor,
          body: SafeArea(
            child: DropTarget(
              enable: mode == 0,
              onDragEntered: (_) => setState(() => dragOver = true),
              onDragExited: (_) => setState(() => dragOver = false),
              onDragDone: (d) {
                setState(() => dragOver = false);
                if (d.files.isNotEmpty) _openPath(d.files.first.path);
              },
              child: Container(
                foregroundDecoration: BoxDecoration(
                  border: Border.all(color: dragOver ? accent : Colors.transparent, width: 2),
                ),
                child: Column(children: [
                  _topBar(wide),
                  Expanded(
                    child: IndexedStack(index: mode, children: [
                      // Same tree with the chat open or closed, so the editor keeps its state.
                      Row(children: [
                        Expanded(child: body),
                        if (agentOpen)
                          Container(
                            width: wide ? 380 : 300,
                            margin: const EdgeInsets.only(left: 8, bottom: 10, right: 8),
                            clipBehavior: Clip.antiAlias,
                            decoration: BoxDecoration(borderRadius: BorderRadius.circular(16)),
                            child: AgentChat(
                              c: c,
                              session: agent,
                              onOpenPath: (path) async {
                                setState(() => mode = 0);
                                await _openPath(path);
                              },
                              onClose: () => setState(() => agentOpen = false),
                              onCommand: (cmd) => switch (cmd) {
                                'export' => _export(),
                                'batch_export' => _batch(),
                                'save_work' => _saveWork(),
                                'saved_works' => _savedWorks(),
                                'organize' => _organize(),
                                'merge' => _merge(),
                                'open' => _open(),
                                _ => _toggleCompare(),
                              },
                            ),
                          ),
                      ]),
                      OrganizerPage(embedded: true, onEditPhoto: _editFromOrganizer),
                    ]),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The AI 에이전트 entry in the top bar: a labeled lavender-outlined pill with a sparkle,
/// so it reads as the app's assistant at a glance instead of one more icon.
class _AgentButton extends StatefulWidget {
  const _AgentButton({required this.open, required this.wide, required this.onTap});
  final bool open;
  final bool wide;
  final VoidCallback onTap;
  @override
  State<_AgentButton> createState() => _AgentButtonState();
}

class _AgentButtonState extends State<_AgentButton> {
  bool hover = false;
  @override
  Widget build(BuildContext context) {
    final open = widget.open;
    return Tooltip(
      message: open ? 'AI 에이전트 닫기' : 'AI 에이전트 · 말로 부탁하면 보정·자르기·내보내기까지 해 줘요',
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => hover = true),
        onExit: (_) => setState(() => hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: EdgeInsets.symmetric(horizontal: widget.wide ? 14 : 10, vertical: 8),
            decoration: BoxDecoration(
              color: open ? selectedFill : (hover ? accentDim : Colors.transparent),
              borderRadius: BorderRadius.circular(100),
              border: Border.all(color: open || hover ? accent : accent.withValues(alpha: 0.55), width: 1.2),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.auto_awesome, size: 16, color: accent),
              if (widget.wide) ...[
                const SizedBox(width: 7),
                const Text('AI 에이전트', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Colors.white)),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({required this.tool, required this.selected, required this.onTap, this.compact = false});
  final _Tool tool;
  final bool selected;
  final VoidCallback onTap;
  final bool compact;
  @override
  Widget build(BuildContext context) {
    final color = selected ? accent : textDim;
    return Tooltip(
      message: tool.$3,
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: EdgeInsets.symmetric(vertical: compact ? 5 : 8),
          margin: EdgeInsets.symmetric(horizontal: compact ? 3 : 8, vertical: 2),
          decoration: BoxDecoration(color: selected ? raisedColor : null, borderRadius: BorderRadius.circular(12)),
          // Like a mode dial: the selected tool gets the lavender index mark.
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(tool.$2, size: 20, color: color),
            const SizedBox(height: 4),
            Text(tool.$1,
                style: TextStyle(fontSize: 10.5, color: selected ? Colors.white : textDim, fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
            const SizedBox(height: 4),
            Container(
              width: 4,
              height: 4,
              decoration: BoxDecoration(shape: BoxShape.circle, color: selected ? accent : Colors.transparent),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Wordmark: the aperture mark + "ACG".
class AcgLogo extends StatelessWidget {
  const AcgLogo({super.key, this.size = 15, this.showText = true});
  final double size;
  final bool showText;
  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        ApertureMark(size: size * 1.5),
        if (showText) ...[
          SizedBox(width: size * 0.6),
          Text('ACG', style: TextStyle(fontSize: size * 1.1, fontWeight: FontWeight.w800, letterSpacing: size * 0.02)),
        ],
      ]);
}

// ------------------------------------------------------------------ start screen

/// First screen, kept plain: the mark, the two main actions and recent photos.
class StartScreen extends StatelessWidget {
  const StartScreen({super.key, required this.c, required this.onOpen, required this.onOpenPath, required this.onOrganize, required this.onMerge});
  final VoidCallback onMerge;
  final EditorController c;
  final VoidCallback onOpen;
  final ValueChanged<String> onOpenPath;
  final VoidCallback onOrganize;

  @override
  Widget build(BuildContext context) {
    final recent = c.recent;
    return Stack(children: [
      Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const ApertureMark(size: 52),
              const SizedBox(height: 24),
              const Text('ACG', style: TextStyle(fontSize: 44, fontWeight: FontWeight.w800, letterSpacing: -1.2, height: 1)),
              const SizedBox(height: 10),
              const Text('사진을 읽고 색을 맞추는 AI 색보정', style: TextStyle(color: textDim, fontSize: 15, letterSpacing: -0.2)),
              const SizedBox(height: 44),
              Wrap(spacing: 14, runSpacing: 14, alignment: WrapAlignment.center, children: [
                _StartAction(
                  icon: Icons.tune,
                  title: '사진 보정',
                  subtitle: '사진을 열거나 끌어다 놓기',
                  hint: 'Ctrl+O',
                  primary: true,
                  onTap: onOpen,
                ),
                _StartAction(
                  icon: Icons.photo_library_outlined,
                  title: '사진 정리',
                  subtitle: '베스트 컷 고르기, 폴더 나누기',
                  onTap: onOrganize,
                ),
                _StartAction(
                  icon: Icons.layers_outlined,
                  title: '사진 합치기',
                  subtitle: 'HDR, 파노라마',
                  onTap: onMerge,
                ),
              ]),
              if (recent.isNotEmpty) ...[
                const SizedBox(height: 52),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('최근 사진', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, letterSpacing: -0.4)),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 104,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: recent.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (_, i) => _RecentTile(path: recent[i], onTap: () => onOpenPath(recent[i])),
                  ),
                ),
              ],
            ]),
          ),
        ),
      ),
    ]);
  }
}

class _StartAction extends StatefulWidget {
  const _StartAction(
      {required this.icon, required this.title, required this.subtitle, required this.onTap, this.hint, this.primary = false});
  final IconData icon;
  final String title;
  final String subtitle;
  final String? hint;
  final VoidCallback onTap;
  final bool primary;
  @override
  State<_StartAction> createState() => _StartActionState();
}

class _StartActionState extends State<_StartAction> {
  bool hover = false;
  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => hover = true),
        onExit: (_) => setState(() => hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: 300,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: hover ? raisedColor : cardColor,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Row(children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: widget.primary ? accent : const Color(0xFF2C2C31),
                  shape: BoxShape.circle,
                ),
                child: Icon(widget.icon, size: 22, color: widget.primary ? onAccent : Colors.white),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(widget.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
                  const SizedBox(height: 3),
                  Text(widget.subtitle, style: const TextStyle(color: textDim, fontSize: 12.5)),
                ]),
              ),
              if (widget.hint != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: const Color(0xFF2C2C31), borderRadius: BorderRadius.circular(6)),
                  child: Text(widget.hint!, style: readout.copyWith(fontSize: 10.5, color: textDim)),
                ),
            ]),
          ),
        ),
      );
}

class _RecentTile extends StatefulWidget {
  const _RecentTile({required this.path, required this.onTap});
  final String path;
  final VoidCallback onTap;
  @override
  State<_RecentTile> createState() => _RecentTileState();
}

class _RecentTileState extends State<_RecentTile> {
  bool hover = false;
  @override
  Widget build(BuildContext context) => Tooltip(
        message: p.basename(widget.path),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => hover = true),
          onExit: (_) => setState(() => hover = false),
          child: GestureDetector(
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 140,
              transform: Matrix4.diagonal3Values(hover ? 1.03 : 1, hover ? 1.03 : 1, 1),
              transformAlignment: Alignment.center,
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(12),
              ),
              clipBehavior: Clip.antiAlias,
              child: Image.file(
                File(widget.path),
                fit: BoxFit.cover,
                cacheWidth: 300,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, _, _) => const Icon(Icons.image_outlined, color: textDim),
              ),
            ),
          ),
        ),
      );
}

class _SavedWorksDialog extends StatefulWidget {
  const _SavedWorksDialog({required this.c, required this.onSaveNew});
  final EditorController c;
  final Future<void> Function() onSaveNew;
  @override
  State<_SavedWorksDialog> createState() => _SavedWorksDialogState();
}

class _SavedWorksDialogState extends State<_SavedWorksDialog> {
  @override
  Widget build(BuildContext context) {
    final c = widget.c;
    String t(DateTime d) => '${d.year}.${d.month}.${d.day} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    return AlertDialog(
      title: const Text('저장한 작업'),
      content: SizedBox(
        width: 420,
        child: c.savedWorks.isEmpty
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text('이 사진에 저장한 작업이 아직 없어요. Ctrl+S로 지금 상태를 저장할 수 있어요.',
                    style: TextStyle(color: textDim, fontSize: 13, height: 1.5)),
              )
            : ListView(shrinkWrap: true, children: [
                for (final w in c.savedWorks)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.bookmark_outline, color: accent, size: 20),
                    title: Text(w.name, style: const TextStyle(fontSize: 13.5)),
                    subtitle: Text(t(w.time), style: const TextStyle(fontSize: 11.5, color: textDim)),
                    onTap: () {
                      c.loadWork(w);
                      Navigator.pop(context);
                    },
                    trailing: IconButton(
                      tooltip: '삭제',
                      icon: const Icon(Icons.delete_outline, size: 18, color: textDim),
                      onPressed: () async {
                        await c.deleteWork(w);
                        setState(() {});
                      },
                    ),
                  ),
              ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
        FilledButton.icon(
          onPressed: () async {
            await widget.onSaveNew();
            setState(() {});
          },
          icon: const Icon(Icons.bookmark_add_outlined, size: 17),
          label: const Text('지금 작업 저장'),
        ),
      ],
    );
  }
}

class _LeftClipper extends CustomClipper<Rect> {
  _LeftClipper(this.x);
  final double x;
  @override
  Rect getClip(Size size) => Rect.fromLTWH(0, 0, x, size.height);
  @override
  bool shouldReclip(_LeftClipper old) => old.x != x;
}

class _Tag extends StatelessWidget {
  const _Tag(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: glassColor, borderRadius: BorderRadius.circular(100)),
        child: Text(text, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
      );
}

class _ExportDialog extends StatefulWidget {
  const _ExportDialog({required this.settings, this.preview, this.photo}) : count = null, lookName = null;
  const _ExportDialog.batch({required int this.count, this.lookName, required this.settings, this.preview, this.photo});
  final ExportSettings settings;
  final ui.Image? preview;
  final String? photo;
  final int? count;
  final String? lookName;
  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  String fmt = 'jpg';
  double quality = 100;
  late bool perPhoto = widget.lookName != null;

  @override
  Widget build(BuildContext context) {
    final batch = widget.count != null;
    return AlertDialog(
      title: Text(batch ? '${widget.count}장 한꺼번에 저장' : '저장'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          RadioGroup<String>(
            groupValue: fmt,
            onChanged: (v) => setState(() => fmt = v!),
            child: const Column(children: [
              RadioListTile(value: 'jpg', title: Text('JPEG'), subtitle: Text('가장 흔한 형식')),
              RadioListTile(value: 'tif', title: Text('TIFF 16비트'), subtitle: Text('무손실 · 인쇄나 추가 편집용')),
              RadioListTile(value: 'png', title: Text('PNG 16비트'), subtitle: Text('무손실')),
            ]),
          ),
          if (fmt == 'jpg')
            AdjustSlider(
              label: 'JPEG 품질',
              value: quality,
              min: 70,
              max: 100,
              reset: 100,
              display: (v) => v.round().toString(),
              onChanged: (v) => setState(() => quality = v),
              onChangeEnd: (_) {},
            ),
          const Divider(height: 18),
          ExportOptionsForm(s: widget.settings, batch: batch, preview: widget.preview, photo: widget.photo),
          if (batch && widget.lookName != null)
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              title: const Text('같은 스타일로 사진마다 맞춤'),
              subtitle: Text('각 사진의 밝기·색을 먼저 맞춘 뒤 "${widget.lookName}"의 스타일을 입혀요. 사진마다 노출이 달라도 같은 느낌으로 나와요. 끄면 지금 값을 그대로 써요.'),
              value: perPhoto,
              onChanged: (v) => setState(() => perPhoto = v),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 8, left: 8),
            child: Text(batch ? '자르기·회전은 적용하지 않아요.' : '크기를 "원본 그대로"로 두면 원본 해상도로 저장돼요.',
                style: const TextStyle(color: textDim, fontSize: 12)),
          ),
        ])),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(
          onPressed: () => batch
              ? Navigator.pop(context, (fmt, quality.round(), perPhoto))
              : Navigator.pop(context, (fmt, quality.round())),
          child: Text(batch ? '폴더 고르기' : '저장'),
        ),
      ],
    );
  }
}
