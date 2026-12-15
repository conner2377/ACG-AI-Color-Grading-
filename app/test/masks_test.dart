import 'package:acg/ai/ai_service.dart';
import 'package:acg/engine/geo.dart';
import 'package:acg/ui/coach.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('GeoMap round-trips framed <-> source for every framing', () {
    for (final r in <Map<String, dynamic>>[
      {},
      {'rotate90': 1},
      {'rotate90': 2, 'flip_h': true},
      {'rotate90': 3, 'flip_v': true, 'crop': [0.1, 0.2, 0.6, 0.5]},
      {'angle': 7.5, 'crop': [0.05, 0.0, 0.9, 0.8]},
      {'angle': -3.0, 'vertical': 0.6, 'distortion': -0.4, 'horizontal': 0.2, 'rotate90': 1},
    ]) {
      final g = GeoMap(r, 6000, 4000);
      for (final p in const [Offset(0.1, 0.2), Offset(0.5, 0.5), Offset(0.9, 0.7)]) {
        final back = g.toFramed(g.toSource(p));
        expect((back - p).distance, lessThan(1e-6), reason: '$r $p');
      }
    }
    // Quarter turn: the framed top-left is the source bottom-left.
    final t = GeoMap({'rotate90': 1}, 6000, 4000).toSource(Offset.zero);
    expect((t - const Offset(0, 1)).distance, lessThan(1e-6));
  });

  test('AI masks are validated and clamped', () {
    final m = aiMasks([
      {'target': 'subject', 'name': '인물', 'adjust': {'exposure': 3, 'nope': 1}},
      {'target': 'moon', 'adjust': {'exposure': 0.2}},
      {'target': 'top', 'adjust': {'highlights': -0.4}},
      {'target': 'center', 'adjust': {}},
    ]);
    expect(m.length, 2);
    expect(m[0]['adjust'], {'exposure': 1.0});
    expect(m[0]['by_ai'], true);
    expect((m[1]['components'] as List).first['type'], 'linear');
  });

  test('AI variation replaces only AI masks', () {
    final base = {
      'masks': [
        {'name': 'mine', 'components': [{'type': 'brush', 'strokes': []}], 'adjust': {'exposure': 0.1}},
        {'name': 'old ai', 'by_ai': true, 'components': [{'type': 'sky'}], 'adjust': {'exposure': -0.1}},
      ]
    };
    final v = AiVariation(name: 'x', masks: aiMasks([{'target': 'background', 'adjust': {'saturation': -0.2}}]));
    final r = v.toRecipe(base);
    expect([for (final m in r['masks'] as List) m['name']], ['mine', 'AI 마스크']);
  });

  test('AI profile is validated and kept on the recipe', () {
    final plan = AiPlan.fromJson({
      'analysis': '',
      'variations': [
        {'name': 'a', 'profile': 'portrait'},
        {'name': 'b', 'profile': 'hacker'},
      ],
    });
    expect(plan.variations[0].toRecipe({})['profile'], 'portrait');
    expect(plan.variations[1].toRecipe({'profile': 'flat'})['profile'], 'flat');
  });

  test('coach plan drops unknown controls', () {
    final p = CoachPlan.fromJson({
      'summary': 's',
      'steps': [
        {'key': 'highlights', 'value': -0.4, 'why': 'w'},
        {'key': 'magic', 'value': 1},
        {'mask': 'sky', 'key': 'exposure', 'value': -5},
        {'mask': 'sky', 'key': 'grain', 'value': 0.2},
      ],
    });
    expect(p.steps.length, 2);
    expect(p.steps[0].tab, '빛');
    expect(p.steps[1].tab, '마스크');
    expect(p.steps[1].suggest, -2.0);
  });
}
