// Knowledge-base retrieval: pure Dart, no engine needed (flutter test test/knowledge_test.dart).

import 'dart:io';

import 'package:acg/ai/ai_service.dart';
import 'package:acg/ai/knowledge.dart';
import 'package:acg/engine/recipe.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final kb = KnowledgeBase.fromJsonString(File('assets/knowledge/technique_cards.json').readAsStringSync());
  Map<String, dynamic> stats({double skin = 0, String depth = 'none', String scene = 'General', double clipped = 0}) => {
        'p05': 0.08, 'p50': 0.45, 'p95': 0.9, 'clipped': clipped, 'cast_a': 0.0, 'cast_b': 0.0,
        'skin_fraction': skin, 'skin_depth': depth, 'scene': scene,
      };
  List<String> ids(KbRetrieval r) => [for (final e in r.entries) e.id];

  test('every entry is sourced, rated and unique', () {
    final seen = <String>{};
    for (final e in kb.entries) {
      expect(seen.add(e.id), isTrue, reason: 'duplicate ${e.id}');
      expect(e.sources, isNotEmpty, reason: '${e.id} has no source');
      for (final s in e.sources) {
        expect(s.url.startsWith('https://'), isTrue, reason: '${e.id}: ${s.url}');
      }
      expect(['A', 'B', 'C'], contains(e.credibility));
      expect(e.principles, isNotEmpty);
    }
    expect(kb.entries.where((e) => e.kind == 'style').length, greaterThanOrEqualTo(12));
  });

  test('every move and limit is valid recipe language, inside the editor ranges', () {
    void check(String id, KbMove m) {
      final p = m.key.split('.');
      if (m.key == 'monochrome') {
        expect(m.value, isA<bool>(), reason: id);
        return;
      }
      if (m.key == 'channel_mixer') {
        expect(m.toward?.length, 3, reason: id);
        expect(m.toward!.every((r) => r.length == 3 && r.every((v) => v.abs() <= 2)), isTrue, reason: id);
      } else if (p.length == 1) {
        final r = aiAdjustRanges[m.key];
        expect(r, isNotNull, reason: '$id: unknown key ${m.key}');
        expect(m.min! >= r!.$1 && m.max! <= r.$2, isTrue, reason: '$id: ${m.key} out of range');
      } else if (p[0] == 'hsl') {
        expect(hslBands, contains(p[1]), reason: '$id: ${m.key}');
        final lim = p[2] == 'hue' ? 45.0 : p[2] == 'sat' || p[2] == 'lum' ? 1.0 : -1.0;
        expect(lim, greaterThan(0), reason: '$id: ${m.key}');
        expect(m.min!.abs() <= lim && m.max!.abs() <= lim, isTrue, reason: '$id: ${m.key}');
      } else if (p[0].startsWith('grade_')) {
        expect(['grade_shadows', 'grade_midtones', 'grade_highlights'], contains(p[0]), reason: id);
        expect(m.min! >= 0 && m.max! <= (p[1] == 'hue' ? 360 : 1), isTrue, reason: '$id: ${m.key}');
      } else if (p[0] == 'curve') {
        expect(m.key, matches(RegExp(r'^curve\.y@(0|1|0\.\d+)$')), reason: id);
        expect(m.min! >= 0 && m.max! <= 1, isTrue, reason: '$id: ${m.key}');
      } else {
        fail('$id: unknown key ${m.key}');
      }
      if (m.min != null && m.max != null) expect(m.min! <= m.max!, isTrue, reason: '$id: ${m.key} min>max');
    }

    for (final e in kb.entries) {
      for (final m in [...e.moves, ...e.limits]) {
        check(e.id, m);
      }
      if (e.kind == 'style') expect(e.moves, isNotEmpty, reason: e.id);
    }
    // recipeRanges stays the source of truth for scalar keys.
    expect(aiAdjustRanges.keys.every(recipeRanges.containsKey), isTrue);
  });

  test('skin limits are enforced on AI answers only when the photo has people', () {
    final v = AiVariation(name: 't', absolute: {
      'hsl': [
        {'hue': 0, 'sat': 0, 'lum': 0},
        {'hue': 30, 'sat': 0.6, 'lum': 0.5}, // orange pushed far: fake tan + whitened skin
        for (var i = 0; i < 6; i++) {'hue': 0, 'sat': 0, 'lum': 0},
      ],
      'grade_midtones': {'hue': 160, 'sat': 0.4},
    });
    final withPeople = kb.retrieve(request: '틸 오렌지', stats: stats(skin: 0.2, depth: 'deep', scene: 'Portrait'));
    final fixed = withPeople.enforce(v);
    final orange = (fixed.absolute['hsl'] as List)[1] as Map;
    expect(orange['hue'], 8);
    expect(orange['sat'], lessThanOrEqualTo(0.12));
    expect(orange['lum'], 0.15);
    expect((fixed.absolute['grade_midtones'] as Map)['sat'], 0.15);
    expect((fixed.absolute['grade_midtones'] as Map)['hue'], 160);

    final noPeople = kb.retrieve(request: '틸 오렌지', stats: stats(scene: 'Landscape'));
    expect(identical(noPeople.enforce(v), v), isTrue);

    // Asking about skin itself loosens (not removes) the limits.
    final asked = kb.retrieve(request: '피부 더 밝게', stats: stats(skin: 0.2, depth: 'deep', scene: 'Portrait'));
    final o2 = (asked.enforce(v).absolute['hsl'] as List)[1] as Map;
    expect(o2['lum'], closeTo(0.3, 1e-9));
    expect(o2['hue'], 16);
  });

  test('cards render as recipe-language moves in the prompt', () {
    final p = kb.retrieve(request: '흑백', stats: stats()).toPrompt();
    expect(p, contains('monochrome = true'));
    expect(p, contains('channel_mixer = identity + t*'));
    expect(kb.retrieve(request: '무디', stats: stats()).toPrompt(), contains('hsl.green.sat: -0.5..-0.3'));
  });

  test('empty request on a landscape: core + scene, no random style', () {
    final r = kb.retrieve(request: '', stats: stats(scene: 'Landscape'));
    expect(ids(r), containsAll(['core.workflow', 'scene.landscape']));
    expect(r.entries.where((e) => e.kind == 'style'), isEmpty);
  });

  test('style comes from the request, in Korean or English', () {
    expect(ids(kb.retrieve(request: '적외선 사진처럼', stats: stats())), contains('style.infrared'));
    expect(ids(kb.retrieve(request: '플래시 터진 것처럼', stats: stats())), contains('style.flash'));
    expect(ids(kb.retrieve(request: 'Portra film look', stats: stats())), contains('style.portra'));
    expect(ids(kb.retrieve(request: '틸 오렌지 시네마틱', stats: stats())).first, 'core.workflow');
    expect(ids(kb.retrieve(request: '틸 오렌지 시네마틱', stats: stats())), contains('style.teal_orange'));
  });

  test('skin rules follow the tone seen in the photo and rank before styles', () {
    final deep = kb.retrieve(request: '무디하게', stats: stats(skin: 0.15, depth: 'deep', scene: 'Portrait'));
    final d = ids(deep);
    expect(d, containsAll(['skin.universal', 'skin.deep', 'style.moody']));
    expect(d, isNot(contains('skin.light')));
    expect(d.indexOf('skin.deep'), lessThan(d.indexOf('style.moody')));
    expect(deep.toPrompt(), contains('"deep"'));

    final light = ids(kb.retrieve(request: '', stats: stats(skin: 0.15, depth: 'light', scene: 'Portrait')));
    expect(light, containsAll(['skin.universal', 'skin.light']));
    expect(light, isNot(contains('skin.deep')));

    final none = ids(kb.retrieve(request: '', stats: stats()));
    expect(none.where((i) => i.startsWith('skin.')), isEmpty);
  });

  test('statistics pull in corrections and the prompt stays bounded', () {
    final r = kb.retrieve(request: '필름 빈티지 틸 오렌지 흑백 적외선 플래시', stats: stats(clipped: 0.05, skin: 0.1, depth: 'medium'));
    expect(ids(r), contains('fix.highlights'));
    expect(r.entries.where((e) => e.kind == 'style').length, lessThanOrEqualTo(3));
    expect(r.toPrompt().length, lessThan(11000));
    expect(r.toPrompt(), contains('<knowledge>'));
  });
}
