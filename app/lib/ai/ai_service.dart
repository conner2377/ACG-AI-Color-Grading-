// AI color grading: the model reads the photo (small JPEG), its statistics and the
// user's request, analyzes it like a colorist and answers with edit VALUES (slider deltas,
// HSL, color wheels, curve) for 3 variations; a second pass lets it look at its own result
// and correct it. The histogram baseline is computed by the engine. The engine then applies
// them at full resolution, so the photo is never regenerated and never loses quality.

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/recipe.dart';
import 'knowledge.dart';

enum AiProvider { gemini, claude, openai }

extension AiProviderInfo on AiProvider {
  String get label => switch (this) {
        AiProvider.gemini => 'Gemini',
        AiProvider.claude => 'Claude',
        AiProvider.openai => 'ChatGPT',
      };
  String get defaultModel => switch (this) {
        AiProvider.gemini => 'gemini-2.5-flash',
        AiProvider.claude => 'claude-opus-5-5',
        AiProvider.openai => 'gpt-5-mini',
      };
  String get keyHelpUrl => switch (this) {
        AiProvider.gemini => 'https://aistudio.google.com/apikey',
        AiProvider.claude => 'https://console.anthropic.com/settings/keys',
        AiProvider.openai => 'https://platform.openai.com/api-keys',
      };
}

class AiSettings {
  AiSettings({required this.provider, required this.model, required this.apiKey});
  AiProvider provider;
  String model;
  String apiKey;

  static const _secure = FlutterSecureStorage();

  static Future<AiSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final p = AiProvider.values.firstWhere((e) => e.name == prefs.getString('ai.provider'),
        orElse: () => AiProvider.gemini);
    final model = prefs.getString('ai.model.${p.name}') ?? p.defaultModel;
    final key = await _secure.read(key: 'ai.key.${p.name}') ?? '';
    return AiSettings(provider: p, model: model, apiKey: key);
  }

  static Future<AiSettings> loadFor(AiProvider p) async {
    final prefs = await SharedPreferences.getInstance();
    return AiSettings(
      provider: p,
      model: prefs.getString('ai.model.${p.name}') ?? p.defaultModel,
      apiKey: await _secure.read(key: 'ai.key.${p.name}') ?? '',
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ai.provider', provider.name);
    await prefs.setString('ai.model.${provider.name}', model.trim().isEmpty ? provider.defaultModel : model.trim());
    await _secure.write(key: 'ai.key.${provider.name}', value: apiKey.trim());
  }
}

class AiException implements Exception {
  AiException(this.message);
  final String message;
  @override
  String toString() => message;
}

const _systemPrompt = '''
You are a senior colorist operating a non-destructive photo editor. You NEVER generate,
redraw or retouch pixels: you only set slider values, curves and color wheels, and the
editor renders them at full resolution, so the photo keeps its original quality.

You do NOT pick presets. You analyze THIS photo and decide the edit yourself, the way a
human retoucher works in Lightroom, in this order:
1. Light: exposure, contrast, highlights, shadows, whites, blacks (fix what is wrong first:
   underexposed subject, blown sky, flat haze, crushed shadows).
2. Color: white balance (temperature, tint), vibrance, saturation, and per-color HSL
   (e.g. calmer greens, bluer sky, natural skin in orange/red).
3. Mood: tone curve, color grading wheels (shadows/midtones/highlights), fade, clarity,
   texture, dehaze, grain, halation, bloom, vignette.
The editor has already applied a neutral physical baseline from the histogram (exposure,
white balance, black/white points). The FIRST image is the photo with that baseline.
Your "adjust" values are DELTAS on top of it.

Reply with ONE JSON object and nothing else:
{
  "analysis": "한국어 2문장: 사진에서 본 것(장면·빛·색·문제점)과 보정 방향",
  "variations": [
    {
      "name": "짧은 한국어 이름",
      "reason": "한국어 한 줄: 무엇을 왜 바꿨는지",
      "adjust": { "exposure": 0.2, "shadows": 0.25, "temperature": 0.08 },
      "hsl": [ {"hue":0,"sat":0,"lum":0}, ... 8 bands ],
      "grade_shadows": {"hue": 210, "sat": 0.15},
      "grade_midtones": {"hue": 0, "sat": 0},
      "grade_highlights": {"hue": 45, "sat": 0.1},
      "curve": [[0,0.03],[0.25,0.22],[0.75,0.8],[1,0.98]],
      "monochrome": false
    }
  ]
}

Return EXACTLY 3 variations of the same direction: #1 your best edit, #2 a more styled take
(still clean, the kind a magazine would print), #3 a subtler, more natural take. All keys except name/reason/adjust are optional; omit
what you don't change.

Limits:
- adjust (deltas): exposure ±1.5; contrast, highlights, shadows, whites, blacks, temperature,
  tint, vibrance, saturation, clarity, texture, dehaze, vignette ±0.8;
  fade, grain, grain_size, halation, bloom, sharpen, noise_reduction, defringe 0..0.8;
  lens_blur 0..0.8 (blurs the background by distance, like a wide-open lens; only when the user
  asks for bokeh / shallow depth / a portrait look).
- hsl: 8 bands in order [red, orange, yellow, green, aqua, blue, purple, magenta],
  hue -45..45 degrees, sat -1..1, lum -1..1. Absolute values.
- grade_*: hue 0..360, sat 0..1 (0.05-0.25 is already visible). Absolute values.
- curve: 3-6 points [x,y] in 0..1, gentle; it multiplies with contrast, so don't double up.
- channel_mixer (optional): 3x3 row-major matrix in linear RGB, values -2..2, applied before
  monochrome (so with monochrome it is the B&W filter). Use only when a knowledge card calls
  for it (infrared, B&W filters).

Profile (optional "profile" on a variation): the base rendering under the sliders, like a
camera profile. One of "standard", "vivid", "portrait", "landscape", "flat", "mono". The
request says the current one. Pick it first (portrait for people, landscape for nature,
flat for a soft film or cinematic base, mono for B&W), then set the sliders on top of it;
the profile already adds some contrast and color, so don't double it. Omit to keep it.

Local adjustments (optional "masks" on a variation), like Lightroom masking. Use them
when one part of the photo needs something different from the rest: a dark subject
against a bright background, a blown or dull sky, a distracting bright background,
light falloff toward the edges. Each mask is applied ON TOP of the global edit:
  "masks": [
    {"target": "subject", "name": "인물 밝게", "adjust": {"exposure": 0.3, "shadows": 0.2}},
    {"target": "background", "name": "배경 차분하게", "adjust": {"exposure": -0.25, "saturation": -0.15, "temperature": -0.1}}
  ]
- targets: only the ones listed as available in the request. "top" = gradient from the top
  edge to the middle, "bottom" = bottom edge to the middle, "center" = soft oval in the
  middle, "near"/"far" = closest/farthest things (depth), "land:<part>" = a landscape part
  (sky, mountain, water, vegetation, ground, road, architecture), "person:<part>" = part of
  the main person (face_skin, body_skin, eyes, brows, lips, teeth, hair, clothes). Use
  person parts gently (eyes +texture/clarity, lips small vibrance, hair texture); never
  change skin color.
- adjust keys: exposure (±1), contrast, highlights, shadows, whites, blacks, temperature,
  tint, vibrance, saturation, texture, clarity, dehaze (±0.6), sharpen, noise_reduction (0..0.6).
- At most 3 masks, moderate values; leave "masks" out when the global edit is enough.
  Never use masks to change skin color.

How a professional finishes a photo (follow this):
- Correct problems first, then style. A clean, believable photo beats a filter. Most great
  edits are made of a few moderate moves, not many strong ones.
- Light: set exposure so the subject sits right, then use whites/blacks to set clean end
  points and highlights/shadows to recover detail. Shadows/highlights are local
  (edge-aware) in this editor, so they keep texture; contrast and curve are global.
- Don't stack contrast tools: pick contrast OR an S-curve as the main one; clarity and
  dehaze are seasoning (|clarity| <= 0.3, dehaze <= 0.3 unless the photo is truly hazy).
- Color: fix the white balance so whites and greys are neutral (unless the mood is warm or
  cool on purpose). Prefer vibrance over saturation. Use HSL to fix specific colors
  (skies, foliage, distracting neon) instead of raising global saturation.
- Grading: 0.05-0.2 saturation is plenty; complementary pairs (cool shadows / warm
  highlights) read as cinematic, same-hue pairs read as a tint. Keep skin out of the way.
- Skin: natural, healthy, never orange, grey or magenta (orange band hue within ±8, sat
  within ±0.2) unless asked otherwise; the editor also protects skin automatically.
- Effects (grain, halation, bloom, fade, vignette) only when the user's mood calls for them
  (film, vintage, dreamy...). For "just make it look its best", leave them at 0 (a light
  vignette up to -0.15 is fine).
- Watch the statistics: don't push highlights that are already near clipping, and don't
  crush shadows that are already dark. The editor checks the result and pulls back clipped
  highlights, crushed blacks and over-saturated colors, so aim for the look, not extremes.
- If the user asks for a mood (film, cinematic, infrared, flash, warm, moody), commit to it
  with these tools.
- When a <knowledge> block is given, it holds verified, sourced technique cards for this style
  and this photo (including skin-tone rules), written as recipe keys with ranges. Base your choices on it, but choose the amounts
  yourself for this photo. Skin rules always win over style rules.
- Skin of every tone sits on the same hue line; people differ in lightness and saturation.
  Never lighten, darken, desaturate or re-hue a person's skin toward some other tone.
- Keep the light of the FIRST image unless the request asks for a darker mood: midtones
  (statistics p50) should end up about as bright as the baseline, and textures in the
  mid and dark tones (wood grain, foliage, fabric) must stay readable. A RAW opens under
  its camera's own look, which already has contrast: don't add more by reflex. A soft,
  light, airy or low-contrast result is a valid, often better, choice; "more contrast"
  is not the same as "better".
- Before answering, picture the result: would a professional retoucher sign it? If it would
  look overdone, too dark, muddy or color-cast, reduce it.
''';

const _refinePrompt = '''
Look again. The FIRST image is the photo before editing (baseline), the SECOND is the
current edit. If the user gives a FOLLOW-UP request, change the current edit to satisfy it
while keeping everything else they already liked. A follow-up is a targeted fix on a
result the user mostly likes ("여기서 초록색만 강하게", "하늘만 파랗게"): change ONLY the
controls that the request is about (e.g. hsl green saturation, or a sky mask), leave every
other value exactly as it is (adjust deltas 0, hsl/grade/curves omitted), and when it names
one part of the photo, use a mask on that part rather than a global change. Without one, compare against the original
request and fix what is still off (too strong, too weak, color cast, clipped highlights,
muddy shadows, unnatural skin). Return the same JSON
format with EXACTLY 1 variation whose "adjust" values are DELTAS on top of the SECOND image,
and absolute hsl/grade/curve values only if you change them. If it already looks right, return
small or empty adjust. Put what you changed in "reason".
''';

/// Very small HTML-to-text for guide links.
String _htmlToText(String html) {
  var s = html.replaceAll(RegExp(r'<(script|style)[^>]*>[\s\S]*?</\1>', caseSensitive: false), ' ');
  s = s.replaceAll(RegExp(r'<br\s*/?>|</p>|</li>|</h\d>', caseSensitive: false), '\n');
  s = s.replaceAll(RegExp(r'<[^>]+>'), ' ');
  s = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");
  s = s.replaceAll(RegExp(r'[ \t]+'), ' ').replaceAll(RegExp(r'\n\s*\n+'), '\n');
  return s.trim();
}

/// Fetch a color-grading guide page and return readable text (truncated to a safe size
/// for the prompt; the user is told the page was long).
Future<String> fetchGuideText(String url) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    throw AiException('올바른 링크(http/https)가 아닙니다.');
  }
  final res = await http.get(uri).timeout(const Duration(seconds: 20));
  if (res.statusCode >= 400) throw AiException('링크를 불러오지 못했습니다 (${res.statusCode}).');
  final text = _htmlToText(utf8.decode(res.bodyBytes, allowMalformed: true));
  const max = 30000;
  return text.length > max ? text.substring(0, max) : text;
}

class AiService {
  AiService(this.settings, {this.knowledge});
  final AiSettings settings;

  /// Curated grading knowledge; the entries that fit the request and photo go into the
  /// prompt (see knowledge.dart). Null = no knowledge base.
  final KnowledgeBase? knowledge;

  KbRetrieval? _retrieve(String query, Map<String, dynamic>? stats) =>
      knowledge == null || stats == null ? null : knowledge!.retrieve(request: query, stats: stats);

  /// Ask the model to analyze the photo and decide the edit itself: 3 variations of
  /// slider deltas + optional HSL / grading / curve values.
  Future<AiPlan> plan({
    required Map<String, dynamic> current,
    required String imageB64,
    required Map<String, dynamic> stats,
    String request = '',
    String? guideText,
    String? referenceImageB64,
    List<String> maskTargets = const [],
  }) async {
    _checkKey();
    final currentForPrompt = _forPrompt(current);
    final buf = StringBuffer()
      ..writeln('Photo statistics (original): ${jsonEncode(stats)}')
      ..writeln('Mask targets available on this PC: ${maskTargets.join(', ')}')
      ..writeln('Baseline already applied (your adjust values add to these): ${jsonEncode(currentForPrompt)}');
    if (guideText != null && guideText.isNotEmpty) {
      buf
        ..writeln('A color-grading guide the user wants applied (translate its steps into these controls):')
        ..writeln('<guide>')
        ..writeln(guideText)
        ..writeln('</guide>');
    }
    if (referenceImageB64 != null) {
      buf.writeln('The SECOND image is a reference photo whose color style the user wants. '
          'Reproduce its palette, contrast and mood with the controls, and set "reference_match" '
          '(0.2-0.6) on each variation so the engine also blends an exact color match.');
    }
    final kb = _retrieve(
        [request, if (guideText != null) guideText.substring(0, guideText.length.clamp(0, 2000))].join(' '), stats);
    if (kb != null && !kb.isEmpty) buf.writeln(kb.toPrompt());
    buf.writeln(request.trim().isEmpty
        ? 'User request: (none) 사진을 분석해서 가장 좋아 보이도록 전문가처럼 보정해 주세요.'
        : 'User request: $request');
    final text = await _ask(_systemPrompt, buf.toString(), [imageB64, ?referenceImageB64]);
    return _enforce(AiPlan.fromJson(_extractJson(text)), kb);
  }

  /// Second pass (RetouchLLM-style feedback loop): the model sees before/after and corrects.
  Future<AiPlan> refine({
    required String beforeB64,
    required String afterB64,
    required Map<String, dynamic> currentRecipe,
    String request = '',
    String followUp = '',
    Map<String, dynamic>? stats,
    List<String> maskTargets = const [],
  }) async {
    _checkKey();
    final r = _forPrompt(currentRecipe)..['mask_targets_available'] = maskTargets;
    final kb = _retrieve('$request $followUp', stats);
    final prompt = '${kb == null || kb.isEmpty ? '' : kb.toPrompt()}'
        'Current edit values: ${jsonEncode(r)}\n'
        'Original request: ${request.trim().isEmpty ? '(none) 가장 좋아 보이게' : request}\n'
        '${followUp.trim().isEmpty ? 'No follow-up: just review and polish.' : 'FOLLOW-UP request on the current edit: $followUp'}';
    final text = await _ask('$_systemPrompt\n$_refinePrompt', prompt, [beforeB64, afterB64]);
    return _enforce(AiPlan.fromJson(_extractJson(text), max: 1), kb);
  }

  /// Free-form JSON question about the photo (used by the AI coach).
  Future<Map<String, dynamic>> askJson(String system, String prompt, List<String> images) async {
    _checkKey();
    return _extractJson(await _ask(system, prompt, images));
  }

  /// Recipe for a prompt, without LUT data or brush points.
  static Map<String, dynamic> forPrompt(Map<String, dynamic> recipe) => _forPrompt(recipe);

  /// Recipe as shown to the model: no LUT data, masks summarized (no brush points), no erase.
  static Map<String, dynamic> _forPrompt(Map<String, dynamic> recipe) {
    final r = cloneRecipe(recipe)
      ..remove('lut')
      ..remove('erase');
    final masks = (r.remove('masks') as List?) ?? const [];
    if (masks.isNotEmpty) {
      r['masks'] = [
        for (final m in masks.whereType<Map>())
          {'name': m['name'], 'by_ai': m['by_ai'] == true, 'adjust': m['adjust'], 'target': m['target'] ?? ((m['components'] as List?)?.firstOrNull as Map?)?['type']}
      ];
    }
    return r;
  }

  /// Skin cards' hard limits applied to every variation, and the cards' titles for the UI.
  AiPlan _enforce(AiPlan plan, KbRetrieval? kb) {
    if (kb == null) return plan;
    return AiPlan(plan.analysis, [for (final v in plan.variations) kb.enforce(v)])..knowledge = kb.titles;
  }

  void _checkKey() {
    if (settings.apiKey.trim().isEmpty) {
      throw AiException('${settings.provider.label} API 키를 설정에서 입력해 주세요.');
    }
  }

  Future<String> _ask(String system, String prompt, List<String> images) => switch (settings.provider) {
        AiProvider.gemini => _gemini(system, prompt, images),
        AiProvider.claude => _claude(system, prompt, images),
        AiProvider.openai => _openai(system, prompt, images),
      };

  Map<String, dynamic> _extractJson(String text) {
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) throw AiException('AI 응답에서 보정값을 찾지 못했습니다.');
    try {
      return jsonDecode(text.substring(start, end + 1)) as Map<String, dynamic>;
    } catch (_) {
      throw AiException('AI 응답 형식이 올바르지 않습니다. 다시 시도해 주세요.');
    }
  }

  Never _httpError(http.Response r) {
    String msg = r.body;
    try {
      final j = jsonDecode(r.body);
      msg = (j['error']?['message'] ?? j['error'] ?? r.body).toString();
    } catch (_) {}
    if (msg.length > 300) msg = '${msg.substring(0, 300)}…';
    throw AiException('${settings.provider.label} 오류 (${r.statusCode}): $msg');
  }

  Future<String> _gemini(String system, String prompt, List<String> images) async {
    final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/${settings.model}:generateContent');
    final body = {
      'systemInstruction': {
        'parts': [
          {'text': system}
        ]
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            for (final b64 in images) {'inline_data': {'mime_type': 'image/jpeg', 'data': b64}},
            {'text': prompt},
          ]
        }
      ],
      'generationConfig': {'responseMimeType': 'application/json', 'temperature': 0.4},
    };
    final r = await http
        .post(uri, headers: {'content-type': 'application/json', 'x-goog-api-key': settings.apiKey}, body: jsonEncode(body))
        .timeout(const Duration(seconds: 120));
    if (r.statusCode != 200) _httpError(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    final parts = (j['candidates'] as List?)?.firstOrNull?['content']?['parts'] as List?;
    if (parts == null) throw AiException('Gemini가 응답하지 않았습니다: ${j['promptFeedback'] ?? ''}');
    return parts.map((p) => p['text'] ?? '').join();
  }

  Future<String> _claude(String system, String prompt, List<String> images) async {
    final body = {
      'model': settings.model,
      'max_tokens': 16000,
      'output_config': {'effort': 'low'},
      'fallbacks': 'default',
      'system': system,
      'messages': [
        {
          'role': 'user',
          'content': [
            for (final b64 in images)
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': 'image/jpeg', 'data': b64}
              },
            {'type': 'text', 'text': prompt},
          ]
        }
      ],
    };
    final r = await http
        .post(Uri.parse('https://api.anthropic.com/v1/messages'),
            headers: {
              'content-type': 'application/json',
              'x-api-key': settings.apiKey,
              'anthropic-version': '2026-10-21',
              'anthropic-beta': 'server-side-fallback-2026-07-01',
            },
            body: jsonEncode(body))
        .timeout(const Duration(seconds: 180));
    if (r.statusCode != 200) _httpError(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j['stop_reason'] == 'refusal') throw AiException('Claude가 이 요청을 처리하지 않았습니다.');
    return (j['content'] as List).where((b) => b['type'] == 'text').map((b) => b['text']).join();
  }

  Future<String> _openai(String system, String prompt, List<String> images) async {
    final body = {
      'model': settings.model,
      'response_format': {'type': 'json_object'},
      'messages': [
        {'role': 'system', 'content': system},
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': prompt},
            for (final b64 in images)
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/jpeg;base64,$b64'}
              },
          ]
        }
      ],
    };
    final r = await http
        .post(Uri.parse('https://api.openai.com/v1/chat/completions'),
            headers: {'content-type': 'application/json', 'authorization': 'Bearer ${settings.apiKey}'},
            body: jsonEncode(body))
        .timeout(const Duration(seconds: 180));
    if (r.statusCode != 200) _httpError(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    return (j['choices'] as List).first['message']['content'] as String;
  }
}

final _maskAdjustRanges = <String, (double, double)>{
  'exposure': (-1, 1),
  for (final k in ['contrast', 'highlights', 'shadows', 'whites', 'blacks', 'temperature', 'tint', 'vibrance', 'saturation', 'texture', 'clarity', 'dehaze'])
    k: (-0.6, 0.6),
  'sharpen': (0, 0.6),
  'noise_reduction': (0, 0.6),
};

/// Camera-profile-like base renderings (engine Recipe.profile) and their Korean names.
const profiles = {
  'standard': '표준',
  'vivid': '선명하게',
  'portrait': '인물',
  'landscape': '풍경',
  'flat': '플랫',
  'mono': '흑백',
};

const _landParts = ['sky', 'mountain', 'water', 'vegetation', 'ground', 'road', 'architecture'];
const _personParts = ['face_skin', 'body_skin', 'eyes', 'brows', 'lips', 'teeth', 'hair', 'clothes'];

/// Mask targets the AI may use, given which local models are on this PC.
List<String> aiMaskTargets(Map<String, bool> models) => [
      if (models['subject'] == true) ...['subject', 'background'],
      if (models['sky'] == true) 'sky',
      if (models['depth'] == true) ...['near', 'far'],
      if (models['scene'] == true) for (final p in _landParts) 'land:$p',
      if (models['face'] == true) for (final p in _personParts) 'person:$p',
      'top', 'bottom', 'center',
    ];

/// Turn the model's {"target", "name", "adjust"} masks into engine masks. Unknown
/// targets and keys are dropped and values clamped, so a model can't break the edit.
List<Map<String, dynamic>> aiMasks(List list) {
  final out = <Map<String, dynamic>>[];
  for (final m in list.whereType<Map>()) {
    final comp = switch (m['target']) {
      'subject' || 'sky' || 'background' => {'type': m['target']},
      'top' => {'type': 'linear', 'x0': 0.5, 'y0': 0.0, 'x1': 0.5, 'y1': 0.55},
      'bottom' => {'type': 'linear', 'x0': 0.5, 'y0': 1.0, 'x1': 0.5, 'y1': 0.45},
      'center' => {'type': 'radial', 'cx': 0.5, 'cy': 0.5, 'rx': 0.35, 'ry': 0.4, 'angle': 0.0, 'feather': 0.7},
      'near' => {'type': 'depth', 'lo': 0.65, 'hi': 1.0, 'feather': 0.15},
      'far' => {'type': 'depth', 'lo': 0.0, 'hi': 0.35, 'feather': 0.15},
      final String t when t.startsWith('land:') && _landParts.contains(t.substring(5)) => {'type': 'landscape', 'part': t.substring(5)},
      final String t when t.startsWith('person:') && _personParts.contains(t.substring(7)) => {'type': 'person', 'part': t.substring(7)},
      _ => null,
    };
    if (comp == null || m['adjust'] is! Map) continue;
    final adjust = <String, double>{};
    (m['adjust'] as Map).forEach((k, v) {
      final lim = _maskAdjustRanges[k];
      if (lim != null && v is num && v != 0) adjust[k as String] = v.toDouble().clamp(lim.$1, lim.$2);
    });
    if (adjust.isEmpty) continue;
    out.add({
      'name': m['name'] is String && (m['name'] as String).isNotEmpty ? m['name'] : 'AI 마스크',
      'components': [comp],
      'adjust': adjust,
      'by_ai': true,
    });
    if (out.length == 3) break;
  }
  return out;
}

/// Bounded deltas the AI may add on top of the baseline.
final aiAdjustRanges = <String, (double, double)>{
  'exposure': (-1.5, 1.5),
  for (final k in ['contrast', 'highlights', 'shadows', 'whites', 'blacks', 'temperature', 'tint', 'vibrance',
      'saturation', 'clarity', 'texture', 'dehaze', 'vignette'])
    k: (-0.8, 0.8),
  for (final k in ['fade', 'grain', 'grain_size', 'halation', 'bloom', 'sharpen', 'noise_reduction', 'defringe', 'lens_blur']) k: (-0.8, 0.8),
};

const _absoluteKeys = ['hsl', 'grade_shadows', 'grade_midtones', 'grade_highlights', 'curve', 'curve_r', 'curve_g', 'curve_b', 'monochrome', 'channel_mixer'];

class AiVariation implements AiVariationLike {
  AiVariation({
    required this.name,
    this.reason = '',
    this.adjust = const {},
    this.absolute = const {},
    this.referenceMatch = 0,
    this.masks,
    this.profile,
  });
  /// Camera-profile-like base ("standard", "vivid", …), or null to keep the current one.
  final String? profile;
  final String name;
  /// AI masks (already engine-shaped), or null to keep the current ones.
  final List<Map<String, dynamic>>? masks;
  final String reason;
  final Map<String, double> adjust;
  @override
  final Map<String, dynamic> absolute;
  final double referenceMatch;

  @override
  AiVariation withAbsolute(Map<String, dynamic> absolute) => AiVariation(
      name: name, reason: reason, adjust: adjust, absolute: absolute, referenceMatch: referenceMatch, masks: masks, profile: profile);

  /// base + deltas (clamped to the recipe ranges) + absolute HSL / grading / curve values.
  Map<String, dynamic> toRecipe(Map<String, dynamic> base) {
    var r = cloneRecipe(base);
    for (final e in adjust.entries) {
      final range = recipeRanges[e.key]!;
      r[e.key] = (getVal(r, e.key) + e.value).clamp(range.$1, range.$2);
    }
    if (absolute.isNotEmpty) r = mergeAiRecipe(r, absolute);
    final m = masks;
    if (m != null) {
      // Replace earlier AI masks, keep the user's own.
      final keep = ((r['masks'] as List?) ?? const []).whereType<Map>().where((x) => x['by_ai'] != true).toList();
      r['masks'] = [...keep, ...m.map(cloneRecipe)];
      if ((r['masks'] as List).isEmpty) r.remove('masks');
    }
    if (profile != null) r['profile'] = profile;
    r['name'] = name;
    r['category'] = 'AI';
    r['description'] = reason;
    return r;
  }
}

class AiPlan {
  AiPlan(this.analysis, this.variations);
  final String analysis;
  final List<AiVariation> variations;

  /// Titles of the knowledge-base entries the model was given (for the UI).
  List<String> knowledge = const [];

  factory AiPlan.fromJson(Map<String, dynamic> j, {int max = 4}) {
    double n(dynamic v, double d) => v is num ? v.toDouble() : d;
    final vars = <AiVariation>[];
    final list = j['variations'] is List ? j['variations'] as List : [j];
    for (final v in list.whereType<Map>()) {
      final adjust = <String, double>{};
      if (v['adjust'] is Map) {
        (v['adjust'] as Map).forEach((k, val) {
          final lim = aiAdjustRanges[k];
          if (lim != null && val is num) adjust[k as String] = val.toDouble().clamp(lim.$1, lim.$2);
        });
      }
      final absolute = <String, dynamic>{
        for (final k in _absoluteKeys)
          if (v[k] != null) k: v[k],
      };
      vars.add(AiVariation(
        name: v['name'] is String && (v['name'] as String).isNotEmpty ? v['name'] as String : 'AI 보정 ${vars.length + 1}',
        reason: v['reason'] is String ? v['reason'] as String : '',
        adjust: adjust,
        absolute: absolute,
        referenceMatch: n(v['reference_match'], 0).clamp(0.0, 1.0),
        masks: v['masks'] is List ? aiMasks(v['masks'] as List) : null,
        profile: profiles.containsKey(v['profile']) ? v['profile'] as String : null,
      ));
      if (vars.length == max) break;
    }
    if (vars.isEmpty) throw AiException('AI가 보정안을 만들지 못했습니다. 다시 시도해 주세요.');
    return AiPlan(j['analysis'] is String ? j['analysis'] as String : '', vars);
  }
}
