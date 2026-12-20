// AI 에이전트: a chat beside the editor. The person asks in plain words; the model answers
// and, when it fits, proposes one action the app carries out:
//   edit      – slider / curve / HSL / grading values, applied on "적용하기" (or right away
//               when the person said "해줘"). Values are validated like every AI edit.
//   pick_best – rank a folder (engine: sharpness, shake, exposure; AI: which shot is best)
//               and open the winner in the editor.
//   batch     – show the folder's photos to tick, then give them the current edit's style
//               on each photo's own baseline and save them (originals are never touched).
//   variations – run the AI tab's 3-style edit for a mood.
//   crop / straighten / look / lens / enhance / tab / app – the editor's other features
//               (composition crop, auto level, built-in looks, lens fix, AI detail, tool tabs,
//               export, save, organize…). Composition questions also get local knowledge
//               cards (assets/knowledge/composition_cards.json), only when asked.
// Like the rest of the app, the AI never draws pixels: it only chooses edit values.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../ai/ai_service.dart';
import '../engine/engine.dart';
import 'ai_settings.dart';
import 'editor_controller.dart';
import 'export_options.dart';
import 'widgets.dart';

const agentPrompt = '''
You are the color-grading assistant inside ACG, a Lightroom-like Korean photo editor. You
chat with the user (in Korean, friendly, short, no jargon without explaining it) and can
trigger ONE app action per answer. You NEVER generate or redraw pixels: edits are slider,
curve, HSL and color-wheel values the editor renders at full resolution.

Reply with ONE JSON object and nothing else:
{
  "reply": "한국어 답변 (질문에 대한 설명, 조언. 3-6문장 이내, 필요하면 줄바꿈 목록)",
  "action": null or one of the actions below,
  "suggestions": ["사용자가 이어서 누를 만한 짧은 한국어 요청", "..."]  (0-3)
}

Actions:
- {"type": "edit", "name": "짧은 이름", "reason": "한 줄 설명", "apply_now": false,
   "adjust": {"shadows": 0.2}, "curve": [[0,0.05],[0.25,0.2],[0.75,0.82],[1,1]],
   "hsl": [...8 bands...], "grade_shadows": {"hue":210,"sat":0.12}, "grade_midtones": {...},
   "grade_highlights": {...}, "profile": "flat"}
  Only when a photo is open. "adjust" values are DELTAS on the current values: exposure ±1.5,
  contrast/highlights/shadows/whites/blacks/temperature/tint/vibrance/saturation/clarity/
  texture/dehaze/vignette ±0.8, fade/grain/halation/bloom/sharpen 0..0.8. curve (3-6 points
  [x,y] in 0..1, x increasing), curve_r/curve_g/curve_b, hsl (8 bands red, orange, yellow,
  green, aqua, blue, purple, magenta: hue -45..45, sat -1..1, lum -1..1), grade_* (hue
  0..360, sat 0..1) are ABSOLUTE and replace the current ones. Omit what you don't change.
  When the user asks HOW to do something (e.g. how to shape the tone curve), explain it in
  "reply" (which points to move, up or down, and what that does) and attach the edit so they
  can apply it with one click; end the reply with "바로 적용해 드릴까요?".
  Set "apply_now": true only when the user clearly asked you to do it now ("해줘", "적용해").
  The edit may also carry "masks" (local adjustments, max 3):
  [{"target": "sky", "name": "하늘 깊게", "adjust": {"exposure": -0.3, "saturation": 0.15}}]
  targets: only those listed as available in the request; adjust keys exposure ±1,
  contrast, highlights, shadows, whites, blacks, temperature, tint, vibrance, saturation,
  texture, clarity, dehaze ±0.6. Use masks when only one part should change. Never change skin color.
- {"type": "crop", "crop": [x, y, w, h], "angle": 0.0, "apply_now": false}: a better framing.
  x, y, w, h in 0..1 of the image you SEE (top-left origin). "angle" (optional, -10..10
  degrees) only for a slightly tilted horizon. Explain why in "reply" (what moves where).
- {"type": "straighten", "verticals": false}: level the horizon automatically (verticals: true
  also straightens converging building lines).
- {"type": "look", "name": "<one of the built-in look names listed>"}: apply a built-in look.
- {"type": "lens", "on": true}: automatic lens correction (distortion, vignetting) on/off.
- {"type": "enhance", "mode": 0 | 2 | 4}: AI detail on a copy of the photo: 0 = remove noise,
  2 / 4 = enlarge 2x / 4x. Only if "AI detail available" says yes. It takes a while.
- {"type": "tab", "tab": "<tool tab name>"}: open a tool so the user can do it by hand
  (e.g. 지우기 for removing objects: the user paints what to erase there).
- {"type": "app", "command": "export" | "batch_export" | "save_work" | "saved_works" |
  "organize" | "merge" | "open" | "compare" | "undo" | "redo" | "reset"}: app commands
  (save/export the photo, export many, save or load a work, photo organizer, HDR/panorama
  merge, open a photo, before/after compare, undo, redo, back to the original).
- {"type": "pick_best"}: the user wants the best photo(s) of a folder. The app ranks the
  folder and opens the winner. Reply with one short line (e.g. "폴더를 살펴볼게요").
- {"type": "batch"}: the user wants other photos edited in the same style as the current
  edit. The app shows the folder's photos to choose from. Only when a photo is open.
- {"type": "variations", "request": "원하는 분위기"}: the user wants several style options
  for a mood ("필름 느낌으로 몇 가지"). The AI tab will show 3 variations to pick from.
- null: questions, advice ("어떤 스타일이 좋을까?"), anything without an action. For style
  advice, look at the photo and suggest 2-3 concrete directions with why; offer them in
  "suggestions" so the user can pick one.

Composition feedback ("구도 어때?"): look at the photo, name what works and 1-3 concrete
fixes (where the subject sits, horizon, edges, space in the look direction, distractions),
based on the <composition> cards when given. If a crop or straighten would fix it, attach
that action (one) and end with "이렇게 잘라 드릴까요?". Some fixes need a new shot; say so.
If the user asks for something the app can't do, say so honestly and offer the closest thing.

Grading taste: correct problems first, then style; a few moderate moves beat many strong
ones; keep skin natural (never orange, grey or magenta); don't stack contrast tools.
''';

class AgentMsg {
  AgentMsg(this.user, this.text);
  final bool user;
  String text;
  AiVariation? edit;
  bool applied = false;

  /// A proposed action and its button label ("바로 적용하기", "이 구도로 자르기"…).
  Future<void> Function()? run;
  String runLabel = '바로 적용하기';

  /// pick_best: ranked photos (best first). batch: the folder's photos to choose from.
  List<String> photos = const [];
  String? kind;
  final Set<String> selected = {};
  String? status;
  String? outDir;
  List<String> chips = const [];
}

/// Chat history, kept by the page so it survives closing the panel.
class AgentSession {
  final msgs = <AgentMsg>[];
  bool busy = false;
}

final _thumbCache = <String, Future<Uint8List>>{};
Future<void> _thumbQueue = Future.value();

/// Small JPEG of any photo (RAW too), decoded one at a time so a big folder stays smooth.
Future<Uint8List> _thumb(String path) => _thumbCache.putIfAbsent(path, () {
  final f = _thumbQueue.then((_) => enginePhotoThumb(path, 220)).then(base64Decode);
  _thumbQueue = f.then((_) {}, onError: (_) {});
  return f;
});

/// Words that show a message is about photos or editing (spaces ignored, lower case).
const _photoWords = [
  '구도', '크롭', '자르', '잘라', '수평', '기울', '회전', '여백', '비율', '업스케일', '키워', '키우', '합치', 'hdr', '파노라마', '정리',
  '검색', '저장', '열어', '비교', '워터마크', '액자', '프레임', '지우', '원본', '룩', 'crop', 'composition',
  '사진', '보정', '편집', '색', '톤', '밝', '어둡', '어두', '노출', '대비', '채도', '생동', '커브', '곡선', '그래프', '하늘', '구름', '노을', '바다',
  '피부', '얼굴', '인물', '풍경', '야경', '필름', '스타일', '느낌', '감성', '분위기', '무드', '룩', '프리셋', '템플릿', '폴더', '베스트', '잘나온', '잘찍',
  '적용', '되돌', '흑백', '따뜻', '따듯', '차갑', '차가', '쨍', '선명', '흐릿', '뿌옇', '노이즈', '그레인', '비네팅', '하이라이트', '섀도', '그림자', '화이트',
  '블랙', '온도', '틴트', '마스크', '배경', '피사체', '내보내', '카메라', '렌즈', '촬영', '빛', '조명', '플래시', '플래쉬', '적외선', '시네마', '영화',
  '빈티지', '레트로', '파랗', '빨갛', '초록', '노랗', '주황', '보라', '분홍', '핑크', '청량', '화사', '몽환', '디테일', '화질', '샤픈', '클래리티', '디헤이즈',
  'hsl', 'lut', 'raw', 'jpg', 'jpeg', 'photo', 'picture', 'image', 'edit', 'color', 'colour', 'curve', 'tone', 'grade', 'grading', 'exposure',
  'contrast', 'film', 'style', 'look', 'preset',
];

/// Cheap local check before any AI call: is this about photos or editing? Short replies in
/// an ongoing chat ("응 해줘", "더 강하게") count as follow-ups. Anything else is answered
/// locally, so off-topic questions never spend API tokens.
bool agentOnTopic(String text, {required bool inConversation}) {
  final t = text.toLowerCase().replaceAll(RegExp(r'\s+'), '');
  if (_photoWords.any(t.contains)) return true;
  return inConversation && t.length <= 15;
}

const _compositionWords = ['구도', '크롭', '자르', '잘라', '프레이밍', '배치', '수평', '기울', '여백', '비율', '3분할', '삼분할', '시선', 'composition', 'crop', 'framing'];

List<Map<String, dynamic>>? _compositionCards;

/// Composition knowledge for the prompt, only when the message is about composition.
Future<String> compositionKnowledge(String text) async {
  final t = text.toLowerCase().replaceAll(RegExp(r'\s+'), '');
  if (!_compositionWords.any(t.contains)) return '';
  _compositionCards ??= ((jsonDecode(await rootBundle.loadString('assets/knowledge/composition_cards.json')) as Map)['cards'] as List)
      .cast<Map<String, dynamic>>();
  final buf = StringBuffer('<composition>\n');
  for (final c in _compositionCards!) {
    buf.writeln('## ${c['title_ko']}');
    for (final x in c['principles'] as List) {
      buf.writeln('- $x');
    }
    buf.writeln('- 크롭: ${c['crop_hint']}');
  }
  return (buf..writeln('</composition>')).toString();
}

/// [crop] (x, y, w, h) chosen on the image as shown, inside the photo's current [current] crop.
List<double> composeCrop(List<double> current, List<double> crop) {
  final x = crop[0].clamp(0.0, 0.95), y = crop[1].clamp(0.0, 0.95);
  final w = crop[2].clamp(0.05, 1.0 - x), h = crop[3].clamp(0.05, 1.0 - y);
  return [current[0] + x * current[2], current[1] + y * current[3], w * current[2], h * current[3]];
}

List<String> folderPhotos(String dir) {
  final exts = {for (final e in photoExtensions) '.$e'};
  return Directory(dir)
      .listSync(followLinks: false)
      .whereType<File>()
      .map((f) => f.path)
      .where((f) => exts.contains(p.extension(f).toLowerCase()) && !p.basename(f).startsWith('.'))
      .toList()
    ..sort();
}

/// Technical quality from the organizer's measurements: sharp subject, no shake, no clipping.
double shotQuality(Map<String, dynamic> m) {
  double n(String k) => (m[k] as num?)?.toDouble() ?? 0;
  return n('subject_sharp') * (1 - n('motion') * 0.5) * (1 - (3 * (n('clip_high') + n('clip_low'))).clamp(0.0, 0.9));
}

class AgentChat extends StatefulWidget {
  const AgentChat({super.key, required this.c, required this.session, required this.onOpenPath, required this.onClose, required this.onCommand});
  final EditorController c;

  /// Page-level commands: export, batch_export, save_work, saved_works, organize, merge, open, compare.
  final void Function(String command) onCommand;
  final AgentSession session;
  final Future<void> Function(String path) onOpenPath;
  final VoidCallback onClose;
  @override
  State<AgentChat> createState() => _AgentChatState();
}

class _AgentChatState extends State<AgentChat> {
  final input = TextEditingController();
  final scroll = ScrollController();
  EditorController get c => widget.c;
  AgentSession get s => widget.session;

  static const _starters = ['이 폴더에서 가장 잘 나온 사진 골라줘', '어떤 스타일로 보정하면 좋을까?', '지금 보정 그대로 다른 사진들도 보정해줘', '하늘을 더 깊게 하려면 커브를 어떻게 만져?', '이 사진 구도 어때? 피드백 해줘'];

  @override
  void dispose() {
    input.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _add(AgentMsg m) {
    setState(() => s.msgs.add(m));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scroll.hasClients) {
        scroll.animateTo(scroll.position.maxScrollExtent + 400, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  Future<AiSettings?> _settings() async {
    var st = await AiSettings.load();
    if (st.apiKey.isEmpty && mounted) {
      final r = await showDialog<AiSettings>(
        context: context,
        builder: (_) => AiSettingsDialog(initial: st),
      );
      if (r == null) return null;
      await r.save();
      st = r;
    }
    return st.apiKey.isEmpty ? null : st;
  }

  Future<void> _send([String? q]) async {
    final text = (q ?? input.text).trim();
    if (text.isEmpty || s.busy) return;
    input.clear();
    final history = [for (final m in s.msgs.reversed.take(10).toList().reversed) '${m.user ? '사용자' : 'AI'}: ${m.text}'];
    _add(AgentMsg(true, text));
    if (!agentOnTopic(text, inConversation: history.isNotEmpty)) {
      _add(AgentMsg(false, '저는 사진 고르기와 색보정만 도와드려요. 사진이나 보정에 관한 걸 물어봐 주세요.')..chips = _starters.take(3).toList());
      return;
    }
    final st = await _settings();
    if (st == null) {
      _add(AgentMsg(false, 'AI 키가 있어야 대화할 수 있어요. AI 탭의 설정에서 키를 넣어 주세요.'));
      return;
    }
    setState(() => s.busy = true);
    try {
      final session = c.session;
      final images = <String>[];
      final buf = StringBuffer();
      if (session != null && c.path != null) {
        images.add(await session.aiThumbnail(c.recipe, size: 640));
        buf
          ..writeln('Open photo: ${p.basename(c.path!)} (the image is the current edit)')
          ..writeln('Photo statistics: ${jsonEncode(c.stats ?? await session.analyze())}')
          ..writeln('Current edit values: ${jsonEncode(AiService.forPrompt(c.recipe))}')
          ..writeln('Mask targets available: ${aiMaskTargets(c.models).join(', ')}')
          ..writeln('AI detail available: ${c.models['upscale'] == true || c.models['upscale_fast'] == true ? 'yes' : 'no (models not downloaded)'}')
          ..writeln('Lens correction: ${c.lens == null ? 'no lens profile for this photo' : (c.lens!['on'] == true ? 'on' : 'off')}');
      } else {
        buf.writeln('No photo is open (only pick_best, open, organize, merge or advice are possible).');
      }
      buf
        ..writeln('Built-in looks: ${[for (final t in enginePresets()) t['name']].join(', ')}')
        ..writeln('Tool tabs: 자동, 룩, AI, 자르기, 마스크, 지우기, 빛, 색, 커브, 그레이딩, 효과')
        ..write(await compositionKnowledge(text));
      if (history.isNotEmpty) {
        buf
          ..writeln('Conversation so far:')
          ..writeln(history.join('\n'));
      }
      buf.writeln('사용자: $text');
      final j = await AiService(st).askJson(agentPrompt, buf.toString(), images);
      final m = AgentMsg(false, j['reply'] is String ? j['reply'] as String : '')
        ..chips = [
          for (final x in (j['suggestions'] as List? ?? const []))
            if (x is String) x,
        ].take(3).toList();
      final a = j['action'] is Map ? (j['action'] as Map).cast<String, dynamic>() : null;
      _add(m);
      setState(() => s.busy = false);
      await _act(m, a, st);
    } catch (e) {
      _add(AgentMsg(false, '답을 받지 못했어요: $e'));
    } finally {
      if (mounted) setState(() => s.busy = false);
    }
  }

  Future<void> _act(AgentMsg m, Map<String, dynamic>? a, AiSettings st) async {
    switch (a?['type']) {
      case 'edit' when c.hasPhoto:
        try {
          m.edit = AiPlan.fromJson({
            'variations': [a],
          }, max: 1).variations.first;
        } catch (_) {
          return;
        }
        _offer(m, a!, '바로 적용하기', () async => _apply(m));
      case 'crop' when c.hasPhoto && a!['crop'] is List && (a['crop'] as List).length == 4:
        final crop = [for (final v in a['crop'] as List) (v as num).toDouble()];
        final angle = (a['angle'] as num?)?.toDouble();
        _offer(m, a, '이 구도로 자르기', () async {
          final cur = c.recipe['crop'] is List ? [for (final v in c.recipe['crop'] as List) (v as num).toDouble()] : [0.0, 0.0, 1.0, 1.0];
          c.editGeometry((r) {
            r['crop'] = composeCrop(cur, crop);
            if (angle != null) r['angle'] = (angle.clamp(-10.0, 10.0) * 10).round() / 10;
          }, commit: true);
        });
      case 'straighten' when c.hasPhoto:
        _offer(m, a!, '수평 맞추기', () => c.autoUpright(verticals: a['verticals'] == true));
      case 'look' when c.hasPhoto:
        final t = enginePresets().where((t) => t['name'] == a!['name']).firstOrNull;
        if (t != null) _offer(m, a!, '"${t['name']}" 룩 입히기', () => c.applyTemplate(t));
      case 'lens' when c.hasPhoto && c.lens != null:
        final on = a!['on'] != false;
        _offer(m, a, on ? '렌즈 보정 켜기' : '렌즈 보정 끄기', () async => c.setLensCorrection(on));
      case 'enhance' when c.hasPhoto && const [0, 2, 4].contains(a!['mode']):
        final mode = a['mode'] as int;
        _offer(m, a, mode == 0 ? 'AI로 노이즈 지우기' : '화질 $mode배 키우기', () => c.enhance(mode));
      case 'tab' when c.hasPhoto && a!['tab'] is String:
        c.requestTab = a['tab'] as String;
        c.touch();
      case 'app':
        switch (a!['command']) {
          case 'undo' when c.canUndo:
            c.undo();
          case 'redo' when c.canRedo:
            c.redo();
          case 'reset' when c.hasPhoto:
            _offer(m, a, '처음 상태로 되돌리기', () async => c.reset());
          case final String cmd when const ['export', 'batch_export', 'save_work', 'saved_works', 'organize', 'merge', 'open', 'compare'].contains(cmd):
            widget.onCommand(cmd);
        }
      case 'pick_best':
        final dir = c.path != null ? p.dirname(c.path!) : await getDirectoryPath(confirmButtonText: '이 폴더에서 고르기');
        if (dir != null) await _pickBest(m, dir, st);
      case 'batch':
        if (c.path == null) {
          setState(() => m.text = '${m.text}\n\n먼저 기준이 될 사진을 열고 보정해 주세요.');
        } else {
          _showFolder(m, p.dirname(c.path!));
        }
      case 'variations' when c.hasPhoto:
        final req = a!['request'] is String ? a['request'] as String : '';
        await c.withBusy('${st.provider.label} · 스타일 3가지를 만드는 중…', () => c.runAi(settings: st, request: req));
        c.requestTab = 'AI';
        c.touch();
        setState(() => m.status = 'AI 탭에 3가지 스타일을 띄웠어요. 마음에 드는 걸 눌러 고르세요.');
    }
  }

  /// Show [label] as a button that runs [run]; run it right away when the user asked for it.
  void _offer(AgentMsg m, Map<String, dynamic> a, String label, Future<void> Function() run) {
    setState(() {
      m.runLabel = label;
      m.run = () async {
        await run();
        if (mounted) setState(() => m.applied = true);
      };
    });
    if (a['apply_now'] == true) m.run!();
  }

  void _apply(AgentMsg m) {
    final v = m.edit;
    if (v == null || !c.hasPhoto) return;
    c.setRecipe(v.toRecipe(c.recipe));
    if (v.absolute.keys.any((k) => k.startsWith('curve'))) {
      c.requestTab = '커브';
      c.touch();
    }
  }

  // ---------- 베스트 사진 고르기 ----------

  Future<void> _pickBest(AgentMsg m, String dir, AiSettings st) async {
    final paths = folderPhotos(dir);
    if (paths.isEmpty) {
      setState(() => m.status = '이 폴더에는 사진이 없어요.');
      return;
    }
    setState(() {
      m.kind = 'pick';
      m.outDir = dir;
      m.photos = const [];
    });
    final cache = Directory(p.join(Directory.systemTemp.path, 'acg_organizer'))..createSync(recursive: true);
    final metrics = <Map<String, dynamic>>[];
    for (var i = 0; i < paths.length; i += 8) {
      if (!mounted) return;
      setState(() => m.status = '사진 살펴보는 중… $i/${paths.length}');
      final r = await engineCullMeasure(paths.sublist(i, (i + 8).clamp(0, paths.length)), cache.path);
      metrics.addAll((r['metrics'] as List).cast<Map<String, dynamic>>());
    }
    // One recommended frame per burst, then the technically best ones.
    final groups = await engineCullGroup(metrics);
    final keep = {
      for (final g in groups)
        for (final it in (g['items'] as List).cast<Map<String, dynamic>>())
          if (it['verdict'] == 'best' || it['verdict'] == 'single') it['path'] as String,
    };
    final ranked = metrics.where((x) => keep.contains(x['path'])).toList()..sort((a, b) => shotQuality(b).compareTo(shotQuality(a)));
    var order = [for (final x in ranked.take(8)) x['path'] as String];
    if (order.isEmpty) order = paths.take(8).toList();
    var why = '흔들림 없이 선명하고 노출이 고른 사진이에요.';
    if (order.length > 1) {
      setState(() => m.status = 'AI가 후보 ${order.length}장 중에서 고르는 중…');
      try {
        final imgs = [for (final x in order) await enginePhotoThumb(x, 512)];
        final j = await AiService(st).askJson(
          'You are a photo editor choosing the best shot. Reply with ONE JSON object: {"order": [indexes best first], "why": "한국어 1-2문장: 왜 이 사진이 가장 좋은지 (구도, 표정, 빛, 순간)"}',
          'These ${order.length} images are candidates (index 0..${order.length - 1}, in the given order). '
              'All are already sharp and well exposed; choose by composition, moment, expression and light.',
          imgs,
        );
        final idx = [
          for (final x in (j['order'] as List? ?? const []))
            if (x is int && x >= 0 && x < order.length) x,
        ];
        order = [
          for (final i in {...idx, ...List.generate(order.length, (i) => i)}) order[i],
        ];
        if (j['why'] is String) why = j['why'] as String;
      } catch (_) {
        // The engine's ranking stands on its own.
      }
    }
    if (!mounted) return;
    setState(() {
      m.photos = order;
      m.status = '1위: ${p.basename(order.first)} · $why\n편집 화면으로 가져왔어요. 다른 후보를 누르면 그 사진으로 바꿔요.';
    });
    await widget.onOpenPath(order.first);
  }

  // ---------- 같은 스타일로 여러 장 ----------

  void _showFolder(AgentMsg m, String dir) {
    final all = folderPhotos(dir).where((x) => x != c.path).toList();
    setState(() {
      m.kind = 'batch';
      m.outDir = dir;
      m.photos = all;
      m.selected.clear();
      m.status = all.isEmpty ? '이 폴더에는 다른 사진이 없어요. "다른 폴더"를 눌러 보세요.' : '같은 스타일로 보정할 사진을 골라 주세요.';
    });
  }

  Future<void> _runBatch(AgentMsg m) async {
    final paths = m.photos.where(m.selected.contains).toList();
    if (paths.isEmpty || !c.hasPhoto) return;
    final out = Directory(p.join(m.outDir!, 'ACG 같은 스타일'))..createSync(recursive: true);
    final settings = await ExportSettings.load();
    final options = settings.plain ? null : await settings.toEngine(100);
    setState(() => m.status = '보정해서 저장하는 중… 0/${paths.length}');
    try {
      final n = await c.batchExport(
        paths,
        out.path,
        'jpg',
        100,
        perPhotoBase: true,
        options: options,
        settings: settings,
        suffix: settings.suffix,
        onProgress: (d) {
          if (mounted) setState(() => m.status = '보정해서 저장하는 중… $d/${paths.length}');
        },
      );
      setState(() {
        m.status = '$n장을 지금과 같은 스타일로 보정해 저장했어요 (사진마다 밝기·색은 먼저 맞췄어요). 원본은 그대로예요.\n${out.path}';
        m.kind = 'done';
        m.outDir = out.path;
      });
    } catch (e) {
      setState(() => m.status = '저장하다 멈췄어요: $e');
    }
  }

  // ---------- UI ----------

  Widget _photoTile(AgentMsg m, String path, int i) {
    final on = m.selected.contains(path);
    final best = m.kind == 'pick' && i == 0;
    return Tooltip(
      message: p.basename(path),
      child: GestureDetector(
        onTap: () {
          if (m.kind == 'pick') {
            widget.onOpenPath(path);
          } else {
            setState(() => on ? m.selected.remove(path) : m.selected.add(path));
          }
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: Colors.white10,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: on || (best && c.path == path) ? accent : Colors.transparent, width: 2),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                FutureBuilder<Uint8List>(
                  future: _thumb(path),
                  builder: (_, snap) => snap.hasData
                      ? Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true)
                      : snap.hasError
                      ? const Icon(Icons.broken_image_outlined, size: 18, color: textDim)
                      : const SizedBox.shrink(),
                ),
                if (m.kind == 'pick') Positioned(left: 4, top: 4, child: _badge(best ? '베스트' : '${i + 1}')),
                if (m.kind == 'batch' && on) const Positioned(right: 4, top: 4, child: Icon(Icons.check_circle, size: 18, color: accent)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _badge(String t) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(6)),
    child: Text(t, style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700)),
  );

  Widget _photos(AgentMsg m) {
    if (m.photos.isEmpty) return const SizedBox.shrink();
    final rows = (m.photos.length / 4).ceil();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: SizedBox(
        height: (rows.clamp(1, 3) * 76).toDouble(),
        child: GridView.builder(
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 4, mainAxisSpacing: 6, crossAxisSpacing: 6),
          itemCount: m.photos.length,
          itemBuilder: (_, i) => _photoTile(m, m.photos[i], i),
        ),
      ),
    );
  }

  Widget _bubble(AgentMsg m) {
    final st = TextStyle(fontSize: 13, height: 1.5, color: m.user ? onAccent : Colors.white);
    final busyBatch = m.kind == 'batch' && (m.status?.startsWith('보정해서') ?? false);
    return Align(
      alignment: m.user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 320),
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
        decoration: BoxDecoration(color: m.user ? accent : cardColor, borderRadius: BorderRadius.circular(14)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (m.text.isNotEmpty) SelectableText(m.text, style: st),
            if (m.run != null) ...[
              if (m.edit != null) ...[
                const SizedBox(height: 8),
                Text('${m.edit!.name}${m.edit!.reason.isEmpty ? '' : ' · ${m.edit!.reason}'}', style: const TextStyle(fontSize: 12, color: textDim)),
              ],
              const SizedBox(height: 6),
              m.applied
                  ? Row(
                      children: [
                        const Icon(Icons.check, size: 16, color: accent),
                        const SizedBox(width: 6),
                        const Text('했어요', style: TextStyle(fontSize: 12.5)),
                        const Spacer(),
                        TextButton(onPressed: c.canUndo ? c.undo : null, child: const Text('되돌리기')),
                      ],
                    )
                  : FilledButton.icon(onPressed: m.run, icon: const Icon(Icons.check, size: 16), label: Text(m.runLabel)),
            ],
            if (m.status != null) ...[const SizedBox(height: 6), Text(m.status!, style: const TextStyle(fontSize: 12, color: textDim, height: 1.45))],
            if (m.kind == 'pick' && m.photos.isEmpty) const Padding(padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
            if (m.kind == 'pick' || m.kind == 'batch') _photos(m),
            if (m.kind == 'batch') ...[
              const SizedBox(height: 8),
              if (busyBatch)
                const LinearProgressIndicator()
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton(
                      onPressed: m.selected.isEmpty ? null : () => _runBatch(m),
                      child: Text(m.selected.isEmpty ? '사진을 골라 주세요' : '${m.selected.length}장 같은 스타일로 보정'),
                    ),
                    TextButton(
                      onPressed: () => setState(() => m.selected.length == m.photos.length ? m.selected.clear() : m.selected.addAll(m.photos)),
                      child: Text(m.selected.length == m.photos.length && m.photos.isNotEmpty ? '선택 해제' : '모두 선택'),
                    ),
                    TextButton(
                      onPressed: () async {
                        final d = await getDirectoryPath(confirmButtonText: '이 폴더에서 고르기');
                        if (d != null) _showFolder(m, d);
                      },
                      child: const Text('다른 폴더'),
                    ),
                  ],
                ),
            ],
            if (m.kind == 'pick' && m.photos.isNotEmpty)
              TextButton(
                onPressed: () async {
                  final d = await getDirectoryPath(confirmButtonText: '이 폴더에서 고르기');
                  final st = d == null ? null : await _settings();
                  if (d != null && st != null) await _pickBest(m, d, st);
                },
                child: const Text('다른 폴더에서 고르기'),
              ),
            if (m.kind == 'done' && Platform.isWindows)
              TextButton(onPressed: () => Process.run('explorer', [m.outDir!]), child: const Text('저장한 폴더 열기')),
            if (m.chips.isNotEmpty && identical(m, s.msgs.last)) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final q in m.chips)
                    ActionChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(q, style: const TextStyle(fontSize: 11.5)),
                      onPressed: s.busy ? null : () => _send(q),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: surfaceColor,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 8, 6),
            child: Row(
              children: [
                const Icon(Icons.auto_awesome, size: 18, color: accent),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('AI 에이전트', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, letterSpacing: -0.4)),
                ),
                if (s.msgs.isNotEmpty)
                  IconButton(
                    tooltip: '대화 지우기',
                    onPressed: s.busy ? null : () => setState(s.msgs.clear),
                    icon: const Icon(Icons.delete_outline, size: 18),
                  ),
                IconButton(tooltip: '닫기', onPressed: widget.onClose, icon: const Icon(Icons.close, size: 18)),
              ],
            ),
          ),
          Expanded(
            child: s.msgs.isEmpty
                ? ListView(
                    padding: const EdgeInsets.all(18),
                    children: [
                      const Text(
                        '사진 고르기, 스타일 상담, 보정 방법 질문, 여러 장 같은 스타일로 보정까지 말로 부탁하세요. 보정은 사진을 새로 그리지 않고 값만 바꿔서 화질이 그대로예요.',
                        style: TextStyle(color: textDim, fontSize: 12.5, height: 1.55),
                      ),
                      const SizedBox(height: 14),
                      for (final q in _starters)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              alignment: Alignment.centerLeft,
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                            ),
                            onPressed: () => _send(q),
                            child: Text(q, style: const TextStyle(fontSize: 12.5)),
                          ),
                        ),
                    ],
                  )
                : ListView.builder(
                    controller: scroll,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    itemCount: s.msgs.length + (s.busy ? 1 : 0),
                    itemBuilder: (_, i) => i == s.msgs.length
                        ? const Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: EdgeInsets.all(10),
                              child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                            ),
                          )
                        : _bubble(s.msgs[i]),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
            child: TextField(
              controller: input,
              minLines: 1,
              maxLines: 4,
              enabled: !s.busy,
              onSubmitted: (_) => _send(),
              textInputAction: TextInputAction.send,
              decoration: InputDecoration(
                hintText: '무엇을 도와드릴까요?',
                suffixIcon: IconButton(icon: const Icon(Icons.arrow_upward, size: 18), onPressed: s.busy ? null : _send),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
