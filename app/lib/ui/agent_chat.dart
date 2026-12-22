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
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/ai_service.dart';
import '../engine/engine.dart';
import '../engine/geo.dart';
import '../engine/recipe.dart';
import '../search/photo_search.dart';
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
  "actions": [ ... ]  (instead of "action", only when the user asks for several steps in one
     message and "multi" is enabled: up to 5 actions run in this order, e.g. straighten →
     crop → edit; put "apply_now": true on the first action to run them all now),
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
  Only when the user asks about framing, composition, crop or ratio: never add a crop to a
  color or tone request. The image you see is already cropped, so a crop can only cut more.
- {"type": "crop", "original": true}: back to the original, uncropped framing (removes the
  crop and straightening, keeps every color and tone edit). Use it when the user wants the
  original size, ratio or framing back ("원본 크기", "원래 비율", "자른 거 취소").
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
- {"type": "pick_best", "query": ""}: the user wants the best photo(s) of a folder. The app
  ranks the folder and opens the winner. "query" (optional, needs "search"): only photos
  matching words like "노을", "바다", "사람" are considered. Reply with one short line.
- {"type": "batch", "query": ""}: the user wants other photos edited in the same style as
  the current edit. The app shows the folder's photos to choose from; with "query" (needs
  "search") the matching photos come first, already ticked. Only when a photo is open.
- {"type": "erase", "what": "전봇대", "points": [[x, y], ...]}: remove an object the user
  names (needs "erase"). 1-4 points ON the object, in 0..1 of the image you SEE (top-left
  origin); the app outlines it in red in the 지우기 tab and the user confirms. If you can't
  see it, ask where it is instead.
- {"type": "export", "preset": "insta_feed" | "insta_grid" | "insta_square" | "insta_story" |
  "web" | "wallpaper" | "print"}: save a copy for a use (needs "export"): Instagram feed 4:5
  1080x1350, Instagram 3:4 1080x1440, square 1080, story 9:16 1080x1920, web/blog 2048px,
  desktop wallpaper 16:9 3840px, print = full-size 16-bit TIFF. Crops to the ratio from the
  center of the current framing; the edit itself does not change.
- {"type": "match_reference", "request": "원하는 점"}: the user attached a reference photo
  (see the request) and wants this photo to look like it (needs "reference"). The AI tab
  makes 3 variations that follow its colors.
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
Features listed as disabled in the request are turned off by the user: don't use them; if
asked, say it is turned off in the agent settings (⚙ in the chat).

Grading taste: correct problems first, then style; a few moderate moves beat many strong
ones; keep skin natural (never orange, grey or magenta); don't stack contrast tools.
Keep the photo's brightness unless asked for a darker mood: midtones stay about as bright,
and textures in mid and dark tones (wood grain, foliage) stay readable. RAW photos open under
the camera's own look, which already has contrast; a light, soft result is a valid choice.
''';

class AgentMsg {
  AgentMsg(this.user, this.text);
  final bool user;
  String text;
  AiVariation? edit;
  bool applied = false;

  /// Proposed actions (label, run) and the button that runs them all in order.
  final steps = <(String, Future<void> Function())>[];
  bool changesLook = false;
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

/// The agent's features, each one switchable in the chat's ⚙ settings (saved on this PC).
class AgentPrefs {
  static const labels = <String, (String, String)>{
    'photo': ('AI에 사진 미리보기 보내기', '끄면 에이전트는 사진을 한 장도 보내지 않아요. 보정 수치와 통계만 보고 답하고, 베스트 고르기는 PC 측정으로만 해요. 구도 피드백, 말로 지우기, 참고 사진, 스타일 여러 개, 결과 점검은 쉬어요. 켜 둬도 원본 파일은 보내지 않아요.'),
    'multi': ('여러 단계 한 번에', '"수평 맞추고 4:5로 자른 다음 필름 느낌으로"처럼 한 번에 여러 작업을 해요.'),
    'reference': ('참고 사진 따라 하기', '📎로 사진을 붙이고 "이 느낌으로"라고 하면 그 색감을 따라 보정해요.'),
    'erase': ('말로 지우기', '"오른쪽 전봇대 지워줘"라고 하면 지울 곳을 찾아 빨갛게 표시해요.'),
    'search': ('검색으로 사진 고르기', '"노을 사진만 같은 스타일로"처럼 사진 검색으로 골라요.'),
    'export': ('용도별 내보내기', '"인스타용으로 저장해줘"라고 하면 비율, 크기, 선명도를 맞춰 저장해요.'),
    'check': ('보정 후 결과 점검', '적용한 뒤 AI가 결과를 다시 보고 문제가 있으면 알려 줘요. AI 호출이 한 번 더 들어요.'),
  };
  final on = <String, bool>{for (final k in labels.keys) k: true};
  bool operator [](String k) => on[k] ?? true;

  static Future<AgentPrefs> load() async {
    final prefs = await SharedPreferences.getInstance();
    final a = AgentPrefs();
    for (final k in labels.keys) {
      a.on[k] = prefs.getBool('agent.$k') ?? true;
    }
    return a;
  }

  Future<void> set(String k, bool v) async {
    on[k] = v;
    await (await SharedPreferences.getInstance()).setBool('agent.$k', v);
  }

  List<String> get disabled => [for (final e in on.entries) if (!e.value) e.key];
}

/// Chat history, kept by the page so it survives closing the panel.
class AgentSession {
  final msgs = <AgentMsg>[];
  bool busy = false;
  AgentPrefs prefs = AgentPrefs();

  /// Reference photo attached with 📎 ("이 느낌으로"), until removed.
  String? reference;
}

/// Ready-made export targets: label, aspect (w/h, 0 = keep), long side (0 = original), output sharpening, format.
const exportPresets = <String, (String, double, int, double, String)>{
  'insta_feed': ('인스타 피드 4:5', 4 / 5, 1350, 0.3, 'jpg'),
  'insta_grid': ('인스타 3:4', 3 / 4, 1440, 0.3, 'jpg'),
  'insta_square': ('인스타 정사각', 1, 1080, 0.3, 'jpg'),
  'insta_story': ('인스타 스토리 9:16', 9 / 16, 1920, 0.3, 'jpg'),
  'web': ('블로그·웹', 0, 2048, 0.25, 'jpg'),
  'wallpaper': ('PC 배경화면 16:9', 16 / 9, 3840, 0.15, 'jpg'),
  'print': ('인화·인쇄용 TIFF', 0, 0, 0, 'tif'),
};

/// The centered crop of pixel [aspect] inside the current framing [cur] (x, y, w, h) of an
/// [iw]x[ih] photo turned by [turns] quarter turns.
List<double> aspectCrop(List<double> cur, double aspect, int iw, int ih, int turns) {
  final fw = (turns.isOdd ? ih : iw) * cur[2], fh = (turns.isOdd ? iw : ih) * cur[3];
  final na = aspect * fh / fw;
  final w = na >= 1 ? 1.0 : na, h = na >= 1 ? 1 / na : 1.0;
  return composeCrop(cur, [(1 - w) / 2, (1 - h) / 2, w, h]);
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

  static const _starters = ['이 폴더에서 가장 잘 나온 사진 골라줘', '어떤 스타일로 보정하면 좋을까?', '지금 보정 그대로 다른 사진들도 보정해줘', '하늘을 더 깊게 하려면 커브를 어떻게 만져?', '이 사진 구도 어때? 피드백 해줘', '수평 맞추고 인스타 4:5로 저장해줘'];

  @override
  void initState() {
    super.initState();
    AgentPrefs.load().then((v) {
      if (mounted) setState(() => s.prefs = v);
    });
  }

  Future<void> _attach() async {
    final f = await openFile(acceptedTypeGroups: [XTypeGroup(label: '사진', extensions: photoExtensions)]);
    if (f != null) setState(() => s.reference = f.path);
  }

  Future<void> _openPrefs() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('AI 에이전트 설정'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final e in AgentPrefs.labels.entries)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(e.value.$1),
                      subtitle: Text(e.value.$2, style: const TextStyle(fontSize: 12, color: textDim, height: 1.45)),
                      value: s.prefs[e.key],
                      onChanged: (v) async {
                        await s.prefs.set(e.key, v);
                        set(() {});
                        if (mounted) setState(() {});
                      },
                    ),
                  const SizedBox(height: 6),
                  const Text(
                    '사진과 상관없는 질문은 AI를 부르지 않고 바로 안내해요. 보정은 언제나 PC에서 원본 해상도로 하고, AI에는 작은 미리보기와 보정 수치만 보내요.',
                    style: TextStyle(fontSize: 12, color: textDim, height: 1.5),
                  ),
                ],
              ),
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('닫기'))],
        ),
      ),
    );
  }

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
      final pr = s.prefs;
      if (session != null && c.path != null) {
        if (pr['photo']) images.add(await session.aiThumbnail(c.recipe, size: 640));
        buf
          ..writeln('Open photo: ${p.basename(c.path!)} ${pr['photo'] ? '(the FIRST image is the current edit)' : '(the user turned off sending the photo: answer from the values and statistics; you cannot see it)'}')
          ..writeln('Photo statistics: ${jsonEncode(c.stats ?? await session.analyze())}')
          ..writeln('Current edit values: ${jsonEncode(AiService.forPrompt(c.recipe))}')
          ..writeln('Framing: ${c.recipe['crop'] is List || ((c.recipe['angle'] as num?) ?? 0) != 0 ? 'cropped/straightened (crop ${jsonEncode(c.recipe['crop'])}, angle ${c.recipe['angle'] ?? 0}); {"type":"crop","original":true} restores the full photo' : 'original (not cropped)'}')
          ..writeln('Mask targets available: ${aiMaskTargets(c.models).join(', ')}')
          ..writeln('AI detail available: ${c.models['upscale'] == true || c.models['upscale_fast'] == true ? 'yes' : 'no (models not downloaded)'}')
          ..writeln('Lens correction: ${c.lens == null ? 'no lens profile for this photo' : (c.lens!['on'] == true ? 'on' : 'off')}');
      } else {
        buf.writeln('No photo is open (only pick_best, open, organize, merge or advice are possible).');
      }
      buf
        ..writeln('Built-in looks: ${[for (final t in enginePresets()) t['name']].join(', ')}')
        ..writeln('Tool tabs: 자동, 룩, AI, 자르기, 마스크, 지우기, 빛, 색, 커브, 그레이딩, 효과')
        ..writeln('Disabled features: ${pr.disabled.isEmpty ? 'none' : pr.disabled.join(', ')}')
        ..write(await compositionKnowledge(text));
      final ref = s.reference;
      if (ref != null && pr['reference'] && pr['photo']) {
        images.add(await EngineSession.thumbnailOf(ref, size: 512));
        buf.writeln('The user attached a reference photo (${images.length == 1 ? 'the only image' : 'the LAST image'}). Compare it with their photo when they ask "이 느낌으로".');
      }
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
      var acts = [
        for (final x in (j['actions'] is List ? j['actions'] as List : [j['action']]))
          if (x is Map) x.cast<String, dynamic>(),
      ];
      if (!pr['multi']) acts = acts.take(1).toList();
      // A crop only when the user asked about framing: the model sometimes bundles one with
      // a color request, and with apply_now it would cut the photo unasked.
      final aboutFraming = _compositionWords.any(text.toLowerCase().replaceAll(RegExp(r'\s+'), '').contains);
      if (!aboutFraming) acts.removeWhere((a) => a['type'] == 'crop' && a['original'] != true);
      _add(m);
      setState(() => s.busy = false);
      for (final a in acts.take(5)) {
        await _act(m, a, st);
      }
      if (m.steps.isNotEmpty && acts.any((a) => a['apply_now'] == true)) await m.run!();
    } catch (e) {
      _add(AgentMsg(false, '답을 받지 못했어요: $e'));
    } finally {
      if (mounted) setState(() => s.busy = false);
    }
  }

  Future<void> _act(AgentMsg m, Map<String, dynamic>? a, AiSettings st) async {
    final pr = s.prefs;
    final query = pr['search'] && a?['query'] is String ? (a!['query'] as String).trim() : '';
    switch (a?['type']) {
      case 'edit' when c.hasPhoto:
        final AiVariation v;
        try {
          v = AiPlan.fromJson({
            'variations': [a],
          }, max: 1).variations.first;
        } catch (_) {
          return;
        }
        m.edit = v;
        _offer(m, a!, '보정 적용', () async => _apply(v), look: true);
      case 'erase' when c.hasPhoto && pr['erase'] && a!['points'] is List:
        final g = GeoMap(c.recipe, (c.session?.width ?? 1).toDouble(), (c.session?.height ?? 1).toDouble());
        final pts = [
          for (final q in (a['points'] as List).whereType<List>().take(4))
            if (q.length >= 2 && q[0] is num && q[1] is num) g.toSource(Offset((q[0] as num).toDouble().clamp(0, 1), (q[1] as num).toDouble().clamp(0, 1))),
        ].map((o) => [o.dx, o.dy]).toList();
        if (pts.isEmpty) return;
        final what = a['what'] is String ? ' (${a['what']})' : '';
        _offer(m, a, '지울 곳 표시하기$what', () async {
          c.requestTab = '지우기';
          c.touch();
          if (c.pickReady) {
            c.addPickPoints(pts);
          } else {
            await c.proposeEraseObject(pts);
          }
          if (mounted) setState(() => m.status = '빨갛게 표시한 곳이 맞으면 지우기 탭에서 "지우기"를 눌러 주세요. 다르면 그 탭에서 직접 고칠 수 있어요.');
        });
      case 'export' when c.hasPhoto && pr['export'] && exportPresets.containsKey(a!['preset']):
        final key = a['preset'] as String;
        _offer(m, a, '"${exportPresets[key]!.$1}"용으로 저장', () => _exportPreset(m, key));
      case 'match_reference' when c.hasPhoto && pr['reference'] && pr['photo'] && s.reference != null:
        final req = a!['request'] is String ? a['request'] as String : '';
        _offer(m, a, '참고 사진 느낌으로 보정', () async {
          await c.withBusy('${st.provider.label} · 참고 사진을 따라 보정하는 중…', () => c.runAi(settings: st, request: req, referencePath: s.reference));
          c.requestTab = 'AI';
          c.touch();
          if (mounted) setState(() => m.status = 'AI 탭에 3가지를 띄웠어요. 마음에 드는 걸 고르세요.');
        });
      case 'crop' when c.hasPhoto && a!['original'] == true:
        _offer(m, a, '원래 구도로 되돌리기 (색은 그대로)', () async {
          c.editGeometry((r) {
            r.remove('crop');
            r.remove('angle');
          }, commit: true);
          c.cropAspect = null;
          c.cropAspectLabel = '자유';
        });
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
        if (t != null) _offer(m, a!, '"${t['name']}" 룩 입히기', () => c.applyTemplate(t), look: true);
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
        if (dir != null) await _pickBest(m, dir, st, query: query);
      case 'batch':
        if (c.path == null) {
          setState(() => m.text = '${m.text}\n\n먼저 기준이 될 사진을 열고 보정해 주세요.');
        } else {
          await _showFolder(m, p.dirname(c.path!), query: query);
        }
      case 'variations' when c.hasPhoto && pr['photo']:
        final req = a!['request'] is String ? a['request'] as String : '';
        await c.withBusy('${st.provider.label} · 스타일 3가지를 만드는 중…', () => c.runAi(settings: st, request: req));
        c.requestTab = 'AI';
        c.touch();
        setState(() => m.status = 'AI 탭에 3가지 스타일을 띄웠어요. 마음에 드는 걸 눌러 고르세요.');
    }
  }

  /// Add a step to [m]'s button (one button runs all steps in order). The caller runs it
  /// right away when the user asked for it. A step that changes the look ([look]) gets the
  /// AI's after-check when that is on.
  void _offer(AgentMsg m, Map<String, dynamic> a, String label, Future<void> Function() run, {bool look = false}) {
    m.steps.add((label, run));
    if (look) m.changesLook = true;
    setState(() {
      m.runLabel = m.steps.length == 1 ? label : '${m.steps.length}단계 모두 실행: ${[for (final x in m.steps) x.$1].join(' → ')}';
      m.run = () async {
        for (final x in m.steps) {
          await x.$2();
        }
        if (mounted) setState(() => m.applied = true);
        if (m.changesLook) await _check();
      };
    });
  }

  void _apply(AiVariation v) {
    if (!c.hasPhoto) return;
    c.setRecipe(v.toRecipe(c.recipe));
    if (v.absolute.keys.any((k) => k.startsWith('curve'))) {
      c.requestTab = '커브';
      c.touch();
    }
  }

  // ---------- 결과 점검 (7) ----------

  static const _checkPrompt = '''
You are a strict senior retoucher reviewing an edit in a non-destructive editor. The FIRST
image is the photo before this edit, the SECOND is after. Look for visible problems only:
unnatural skin (orange, grey, magenta), blown highlights, crushed shadows, a color cast that
looks unintended, halos, overdone saturation, clarity or contrast. Taste differences are not
problems. Reply with ONE JSON object:
{"ok": true/false, "comment": "한국어 1-2문장: 좋아진 점 또는 문제와 고칠 방향",
 "fix": null or {"name": "짧은 이름", "reason": "한 줄", "adjust": {...deltas...}, ...same edit keys as the editor...}}
Only set "fix" when ok is false; keep it small (it is applied on top of the SECOND image).
''';

  /// After the agent changed the look: the AI compares before/after and flags real problems.
  Future<void> _check() async {
    final session = c.session;
    if (!s.prefs['check'] || !s.prefs['photo'] || session == null || !mounted) return;
    final st = await AiSettings.load();
    if (st.apiKey.isEmpty) return;
    final m = AgentMsg(false, '')..status = '결과를 다시 보는 중…';
    _add(m);
    try {
      final before = await session.aiThumbnail(EditorController.withGeometryOf(c.autoBase ?? emptyRecipe(), c.recipe), size: 512);
      final after = await session.aiThumbnail(c.recipe, size: 512);
      final j = await AiService(st).askJson(_checkPrompt, 'Edit values now: ${jsonEncode(AiService.forPrompt(c.recipe))}', [before, after]);
      final ok = j['ok'] != false;
      setState(() {
        m.status = null;
        m.text = '결과 점검: ${j['comment'] is String ? j['comment'] : (ok ? '괜찮아 보여요.' : '')}';
      });
      if (!ok && j['fix'] is Map) {
        final v = AiPlan.fromJson({
          'variations': [j['fix']],
        }, max: 1).variations.first;
        m.edit = v;
        // The fix itself is not checked again, so this can't loop.
        setState(() {
          m.steps.add(('고쳐서 적용', () async => _apply(v)));
          m.runLabel = '고쳐서 적용';
          m.run = () async {
            _apply(v);
            if (mounted) setState(() => m.applied = true);
          };
        });
      }
    } catch (e) {
      setState(() {
        m.status = null;
        m.text = '결과 점검을 하지 못했어요: $e';
      });
    }
  }

  // ---------- 용도별 내보내기 (6) ----------

  Future<void> _exportPreset(AgentMsg m, String key) async {
    final session = c.session, src = c.path;
    if (session == null || src == null) return;
    final (label, aspect, longSide, sharpen, ext) = exportPresets[key]!;
    final r = cloneRecipe(c.recipe);
    final settings = await ExportSettings.load()
      ..longSide = longSide
      ..sharpen = sharpen;
    // With the info frame on, the frame + photo together get the ratio (padded, not cut),
    // so the post keeps its frame; otherwise the photo itself is cropped to the ratio.
    if (aspect > 0 && settings.frame.on) {
      settings.canvas = canvasShapes.entries.firstWhere((e) => (e.value.$2 - aspect).abs() < 1e-3, orElse: () => const MapEntry('', ('', 0))).key;
    } else if (aspect > 0) {
      settings.canvas = '';
      final cur = r['crop'] is List ? [for (final v in r['crop'] as List) (v as num).toDouble()] : [0.0, 0.0, 1.0, 1.0];
      r['crop'] = aspectCrop(cur, aspect, session.width, session.height, ((r['rotate90'] as num?)?.toInt() ?? 0) % 4);
    }
    final quality = ext == 'jpg' ? 95 : 100;
    var out = p.join(p.dirname(src), '${p.basenameWithoutExtension(src)}_$label.$ext');
    for (var i = 2; File(out).existsSync(); i++) {
      out = p.join(p.dirname(src), '${p.basenameWithoutExtension(src)}_$label ($i).$ext');
    }
    final ok = await c.withBusy('"$label"용으로 저장하는 중…', () async {
      final o = await settings.forPhoto(settings.plain ? null : await settings.toEngine(quality), quality, src, session, r);
      await session.export(r, out, jpegQuality: quality, options: o);
      return true;
    });
    if (ok == true && mounted) {
      setState(() {
        m.status = '저장했어요 (원본과 보정은 그대로예요): $out';
        m.kind = 'done';
        m.outDir = p.dirname(out);
      });
    }
  }

  // ---------- 베스트 사진 고르기 ----------

  /// Photos of [paths] that match [query] (photo search: local image model, text in the
  /// photo, memos), best first. Indexes the ones not indexed yet.
  Future<List<String>> _search(AgentMsg m, List<String> paths, String query) async {
    await indexPhotos(paths, (d, t) {
      if (mounted && d < t) setState(() => m.status = '"$query" 찾을 준비 중… $d/$t');
    }, () => !mounted);
    final hits = await searchPhotos(query, paths);
    return [for (final h in hits) h.path];
  }

  Future<void> _pickBest(AgentMsg m, String dir, AiSettings st, {String query = ''}) async {
    var paths = folderPhotos(dir);
    if (query.isNotEmpty && paths.isNotEmpty) {
      final found = await _search(m, paths, query);
      if (found.isEmpty) {
        setState(() => m.status = '"$query"에 맞는 사진을 찾지 못해서 폴더 전체에서 골랐어요.');
      } else {
        paths = found;
      }
    }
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
    // Photos go to the AI only when the user allows it; otherwise the engine's ranking stands.
    if (order.length > 1 && s.prefs['photo']) {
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

  Future<void> _showFolder(AgentMsg m, String dir, {String query = ''}) async {
    var all = folderPhotos(dir).where((x) => x != c.path).toList();
    var found = const <String>[];
    if (query.isNotEmpty && all.isNotEmpty) {
      setState(() => m.status = '"$query" 사진을 찾는 중…');
      found = await _search(m, all, query);
      all = [...found, ...all.where((x) => !found.contains(x))];
    }
    setState(() {
      m.kind = 'batch';
      m.outDir = dir;
      m.photos = all;
      m.selected
        ..clear()
        ..addAll(found);
      m.status = all.isEmpty
          ? '이 폴더에는 다른 사진이 없어요. "다른 폴더"를 눌러 보세요.'
          : query.isEmpty
          ? '같은 스타일로 보정할 사진을 골라 주세요.'
          : '"$query" 사진 ${found.length}장을 찾아 미리 골라 뒀어요. 더 넣거나 빼 주세요.';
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
                IconButton(tooltip: '에이전트 설정 (기능 켜고 끄기)', onPressed: _openPrefs, icon: const Icon(Icons.settings_outlined, size: 18)),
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
          if (s.reference != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 40,
                      height: 40,
                      child: FutureBuilder<Uint8List>(
                        future: _thumb(s.reference!),
                        builder: (_, snap) => snap.hasData ? Image.memory(snap.data!, fit: BoxFit.cover) : const ColoredBox(color: Colors.white10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('참고 사진: ${p.basename(s.reference!)}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: textDim)),
                  ),
                  IconButton(tooltip: '참고 사진 빼기', onPressed: () => setState(() => s.reference = null), icon: const Icon(Icons.close, size: 16)),
                ],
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
                prefixIcon: s.prefs['reference']
                    ? IconButton(tooltip: '참고 사진 붙이기 ("이 느낌으로")', icon: const Icon(Icons.attach_file, size: 18), onPressed: _attach)
                    : null,
                suffixIcon: IconButton(icon: const Icon(Icons.arrow_upward, size: 18), onPressed: s.busy ? null : _send),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
