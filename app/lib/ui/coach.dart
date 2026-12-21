// AI 코치: for people who don't know color grading. They say what bothers them or what
// they want; the AI answers in plain Korean with the controls to move (and where), a
// starting value, and why. The person moves the sliders themselves. Every slider also
// has a short "이건 뭐예요?" explanation.

import 'package:flutter/foundation.dart';

import '../engine/recipe.dart';

/// Plain-language help for each slider, keyed by its label.
const sliderHelp = <String, String>{
  '노출': '사진 전체의 밝기예요. 카메라에서 빛을 더 받거나 덜 받은 것처럼 바뀌어요.',
  '대비': '밝은 곳은 더 밝게, 어두운 곳은 더 어둡게 해서 사진을 또렷하게(또는 부드럽게) 만들어요.',
  '하이라이트': '가장 밝은 부분(하늘, 창문, 흰 옷)만 조절해요. 낮추면 날아간 디테일이 돌아와요.',
  '섀도우': '어두운 부분만 조절해요. 올리면 그늘 속이 보이고, 내리면 분위기가 무거워져요.',
  '흰색 계열': '사진에서 가장 하얀 점의 위치예요. 올리면 화사해지고, 너무 올리면 하얗게 날아가요.',
  '검정 계열': '사진에서 가장 까만 점의 위치예요. 내리면 단단하고 진해지고, 올리면 물 빠진 느낌이 나요.',
  '페이드 (매트 블랙)': '검은색을 살짝 회색으로 띄워서 필름 사진 같은 차분한 느낌을 줘요.',
  '디헤이즈': '뿌연 안개나 먼지 낀 느낌을 걷어내요. 반대로 내리면 몽환적으로 뿌옇게 돼요.',
  '색온도': '사진의 따뜻함이에요. 오른쪽은 노랗고 따뜻하게, 왼쪽은 파랗고 차갑게.',
  '색조': '초록빛과 분홍빛 사이를 맞춰요. 형광등 아래 초록빛이 돌 때 오른쪽으로 옮겨요.',
  '생동감': '흐린 색만 골라 살려요. 피부는 덜 건드려서 사람 사진에 안전해요.',
  '채도': '모든 색을 똑같이 진하게(또는 옅게) 해요. 많이 올리면 금방 촌스러워져요.',
  '피부톤 보호': '색감을 바꿀 때 피부색은 덜 바뀌게 지켜줘요.',
  '텍스처': '피부결, 나뭇잎 같은 잔 디테일만 살리거나 부드럽게 해요.',
  '부분 대비': '중간 밝기의 입체감을 키워요. 풍경은 또렷해지고, 인물은 많이 올리면 거칠어 보여요.',
  '부분 대비 (클래리티)': '중간 밝기의 입체감을 키워요. 풍경은 또렷해지고, 인물은 많이 올리면 거칠어 보여요.',
  '선명도': '윤곽선을 날카롭게 해요. 확대해서 보며 조금씩 올리세요.',
  '선명하게': '윤곽선을 날카롭게 해요. 확대해서 보며 조금씩 올리세요.',
  '비네팅': '사진 가장자리를 어둡게(또는 밝게) 해서 시선을 가운데로 모아요.',
  '그레인': '필름 같은 입자를 넣어요.',
  '할레이션': '밝은 빛 주변에 붉은 번짐을 넣어요. 필름 느낌이 나요.',
  '블룸': '밝은 곳이 부드럽게 빛나는 몽환적인 느낌을 줘요.',
  '마스크 세기': '이 마스크의 보정을 얼마나 세게 적용할지예요.',
};

/// The slider the coach is pointing at (its label), shown with a lavender outline.
final coachHighlight = ValueNotifier<String?>(null);

/// Set with [coachHighlight] to scroll that slider into view once.
String? coachScrollTo;

/// Keys the coach may suggest, with the tab and slider label where they live.
const coachKeys = <String, (String, String)>{
  'exposure': ('빛', '노출'),
  'contrast': ('빛', '대비'),
  'highlights': ('빛', '하이라이트'),
  'shadows': ('빛', '섀도우'),
  'whites': ('빛', '흰색 계열'),
  'blacks': ('빛', '검정 계열'),
  'fade': ('빛', '페이드 (매트 블랙)'),
  'dehaze': ('빛', '디헤이즈'),
  'temperature': ('색', '색온도'),
  'tint': ('색', '색조'),
  'vibrance': ('색', '생동감'),
  'saturation': ('색', '채도'),
  'texture': ('효과', '텍스처'),
  'clarity': ('효과', '부분 대비'),
  'sharpen': ('효과', '선명도'),
  'vignette': ('효과', '비네팅'),
  'grain': ('효과', '그레인'),
};

/// Keys a mask can carry, with their label in the mask panel.
const coachMaskKeys = <String, String>{
  'exposure': '노출',
  'contrast': '대비',
  'highlights': '하이라이트',
  'shadows': '섀도우',
  'temperature': '색온도',
  'tint': '색조',
  'vibrance': '생동감',
  'saturation': '채도',
  'texture': '텍스처',
  'clarity': '부분 대비 (클래리티)',
  'dehaze': '디헤이즈',
};

class CoachStep {
  CoachStep({required this.key, required this.suggest, required this.why, this.mask, this.maskName});
  final String key;
  final double suggest;
  final String why;

  /// For a local step: subject / sky / background / top / bottom / center.
  final String? mask;
  final String? maskName;

  String get tab => mask != null ? '마스크' : coachKeys[key]!.$1;
  String get label => mask != null ? coachMaskKeys[key]! : coachKeys[key]!.$2;
}

class CoachPlan {
  CoachPlan(this.summary, this.steps, this.tip, {this.concept = ''});
  final String summary;
  final List<CoachStep> steps;
  final String tip;

  /// The idea behind the answer (why these controls), so the user learns the principle.
  final String concept;

  /// Parse and validate the model's answer (unknown keys dropped, values clamped).
  factory CoachPlan.fromJson(Map<String, dynamic> j) {
    final steps = <CoachStep>[];
    for (final s in (j['steps'] as List? ?? const []).whereType<Map>()) {
      final key = s['key'];
      final mask = s['mask'] is String && (s['mask'] as String).isNotEmpty ? s['mask'] as String : null;
      final ok = mask == null ? coachKeys.containsKey(key) : coachMaskKeys.containsKey(key) && const ['subject', 'sky', 'background', 'top', 'bottom', 'center'].contains(mask);
      if (!ok || s['value'] is! num) continue;
      final range = recipeRanges[key] ?? (-1.0, 1.0);
      final lim = key == 'exposure' ? (-2.0, 2.0) : range;
      steps.add(CoachStep(
        key: key as String,
        suggest: (s['value'] as num).toDouble().clamp(lim.$1, lim.$2),
        why: s['why'] is String ? s['why'] as String : '',
        mask: mask,
        maskName: s['mask_name'] is String ? s['mask_name'] as String : null,
      ));
      if (steps.length == 5) break;
    }
    String str(String k) => j[k] is String ? j[k] as String : '';
    return CoachPlan(str('summary'), steps, str('tip'), concept: str('concept'));
  }
}

const coachPrompt = '''
You are a friendly photo-editing coach inside a Lightroom-like Korean editor. The user does
NOT know color grading. They tell you what they want or what bothers them; you look at the
photo (the image is the current edit) and teach them which controls to move. You do NOT
edit the photo yourself: the user will drag the sliders.

Reply with ONE JSON object and nothing else:
{
  "summary": "한국어 1-2문장: 사진에서 본 것과, 원하는 걸 하려면 무엇을 하면 되는지 쉬운 말로",
  "concept": "한국어 2-3문장: 이 답의 원리. 왜 하필 이 슬라이더인지, 비슷한 슬라이더와 무엇이 다른지 (예: 노출은 전체를, 하이라이트는 밝은 곳만 움직여서 …)",
  "steps": [
    {"key": "highlights", "value": -0.4, "why": "한국어 한 문장, 전문용어 없이: 이걸 움직이면 무엇이 어떻게 바뀌는지"},
    {"mask": "sky", "mask_name": "하늘", "key": "exposure", "value": -0.3, "why": "..."}
  ],
  "tip": "한국어 한 문장: 직접 만질 때 눈여겨볼 점 (예: 하늘 구름 결이 살아나는지 보세요)"
}

- 1 to 4 steps, most important first. "value" is a good STARTING point (the slider's absolute
  value), the user will fine-tune it. Values: exposure -2..2, others -1..1 (fade, grain, sharpen 0..1).
- Global keys: exposure, contrast, highlights, shadows, whites, blacks, fade, dehaze,
  temperature, tint, vibrance, saturation, texture, clarity, sharpen, vignette, grain.
- When only one part of the photo should change, use a mask step: "mask" is one of the
  targets listed as available, plus top, bottom, center. Mask keys: exposure, contrast,
  highlights, shadows, temperature, tint, vibrance, saturation, texture, clarity, dehaze.
- Explain like to a friend who has never edited a photo. No jargon without explaining it.
- The goal is that the user LEARNS. "why" says what changes on screen when they drag it and
  why this control rather than another. "concept" teaches the principle they can reuse next time.
- If the user asks a general question ("하이라이트랑 흰색 계열 차이가 뭐야?"), answer it in
  "summary" and "concept"; steps may be empty or show where to try it on this photo.
- Earlier turns of the conversation may be given. Follow up on them naturally.
- If the user says they moved the sliders themselves and asks you to check, compare the
  current slider values (and the image) with what you suggested: praise what works, say
  plainly what is too much or too little and why, and give steps only for what to fix.
''';
