// Knowledge-base retrieval: pure Dart, no engine needed (flutter test test/knowledge_test.dart).

import 'dart:io';

import 'package:acg/ai/knowledge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final kb = KnowledgeBase.fromJsonString(File('assets/knowledge/grading_kb.json').readAsStringSync());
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
