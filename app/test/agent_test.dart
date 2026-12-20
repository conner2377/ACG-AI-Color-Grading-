import 'package:acg/engine/recipe.dart';
import 'package:acg/ui/agent_chat.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('styleOf undoes the baseline so another photo gets the same look', () {
    final baseA = {'exposure': 0.6, 'temperature': 0.1, 'blacks': -0.05};
    final edit = layerRecipe(baseA, {'exposure': 0.2, 'contrast': 0.3, 'hsl': [for (var i = 0; i < 8; i++) {'hue': 0.0, 'sat': i == 5 ? 0.2 : 0.0, 'lum': 0.0}]})
      ..['crop'] = [0.1, 0.1, 0.9, 0.9]
      ..['masks'] = [{'name': 'x'}];
    final style = styleOf(edit, baseA);
    expect(style['exposure'], closeTo(0.2, 1e-9));
    expect(style['temperature'], closeTo(0, 1e-9));
    expect(style.containsKey('crop'), isFalse);
    expect(style.containsKey('masks'), isFalse);
    final onB = layerRecipe({'exposure': -0.4}, style);
    expect(onB['exposure'], closeTo(-0.2, 1e-9));
    expect(onB['contrast'], closeTo(0.3, 1e-9));
    expect(getNum(onB, 'hsl.5.sat'), closeTo(0.2, 1e-9));
  });

  test('best shot ranking prefers a sharp, steady, unclipped photo', () {
    final sharp = {'subject_sharp': 1.0, 'motion': 0.05, 'clip_high': 0.0, 'clip_low': 0.0};
    final shaky = {'subject_sharp': 1.0, 'motion': 0.8, 'clip_high': 0.0, 'clip_low': 0.0};
    final blown = {'subject_sharp': 1.0, 'motion': 0.05, 'clip_high': 0.2, 'clip_low': 0.0};
    expect(shotQuality(sharp), greaterThan(shotQuality(shaky)));
    expect(shotQuality(sharp), greaterThan(shotQuality(blown)));
  });

  test('off-topic questions are stopped before the AI', () {
    expect(agentOnTopic('이 폴더에서 가장 잘 나온 사진 골라줘', inConversation: false), isTrue);
    expect(agentOnTopic('하늘을 더 깊게 하려면 커브를 어떻게 만져?', inConversation: false), isTrue);
    expect(agentOnTopic('Make it look like film', inConversation: false), isTrue);
    expect(agentOnTopic('응 그렇게 해줘', inConversation: true), isTrue);
    expect(agentOnTopic('오늘 점심 메뉴 추천해줘', inConversation: false), isFalse);
    expect(agentOnTopic('파이썬으로 웹 크롤러 코드 짜줘 자세하게 설명도 같이', inConversation: true), isFalse);
  });

  test('a crop chosen on the shown (already cropped) image maps into the photo', () {
    expect(composeCrop([0, 0, 1, 1], [0.1, 0.2, 0.5, 0.6]), [0.1, 0.2, 0.5, 0.6]);
    final c = composeCrop([0.2, 0.2, 0.5, 0.5], [0.5, 0, 0.5, 1]);
    for (final (a, b) in [(c[0], 0.45), (c[1], 0.2), (c[2], 0.25), (c[3], 0.5)]) {
      expect(a, closeTo(b, 1e-9));
    }
    final out = composeCrop([0, 0, 1, 1], [0.9, 0.9, 0.5, 0.5]); // clamped inside the frame
    expect(out[0] + out[2], lessThanOrEqualTo(1.0));
    expect(out[1] + out[3], lessThanOrEqualTo(1.0));
  });

  test('composition cards are only fetched for composition questions', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    expect(await compositionKnowledge('하늘 색 더 진하게'), '');
    expect(await compositionKnowledge('이 사진 구도 피드백 해줘'), contains('3분할'));
  });

  test('export presets crop to the right pixel ratio inside the current framing', () {
    // 6000x4000 landscape, no crop -> 4:5 portrait from the center.
    final c = aspectCrop([0, 0, 1, 1], 4 / 5, 6000, 4000, 0);
    expect(c[2] * 6000 / (c[3] * 4000), closeTo(0.8, 1e-9));
    expect(c[3], closeTo(1, 1e-9));
    expect(c[0] + c[2] / 2, closeTo(0.5, 1e-9));
    // Turned a quarter: the frame is 4000x6000 (2:3), so 9:16 keeps the full height.
    final t = aspectCrop([0, 0, 1, 1], 9 / 16, 6000, 4000, 1);
    expect(t[3], closeTo(1, 1e-9));
    expect(t[2] * 4000 / (t[3] * 6000), closeTo(9 / 16, 1e-9));
  });
}
