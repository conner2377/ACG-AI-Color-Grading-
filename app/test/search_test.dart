import 'package:acg/search/photo_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('query terms drop particles and filler words', () {
    expect(queryTerms('구름이 있는 사진'), ['구름']);
    expect(queryTerms('언리얼엔진 시험 설명 이미지'), ['언리얼엔진', '시험', '설명']);
    expect(queryTerms('Unreal Engine'), ['unreal', 'engine']);
  });

  test('memo and photo text match, spaces ignored', () {
    final docs = [
      SearchDoc(path: r'C:\p\a.jpg', memo: PhotoMemo(memo: '언리얼 엔진 시험 문제를 설명하는 슬라이드', tags: ['슬라이드', 'unreal'])),
      SearchDoc(path: r'C:\p\b.jpg', ocr: '구름 많음 오후 3시'),
      SearchDoc(path: r'C:\p\c.jpg', memo: PhotoMemo(memo: '바닷가 노을')),
    ];
    final a = rankPhotos('언리얼엔진 시험 설명 이미지', docs);
    expect(a.map((h) => h.path), [r'C:\p\a.jpg']);
    expect(a.first.why, contains('메모'));
    final b = rankPhotos('구름', docs);
    expect(b.map((h) => h.path), [r'C:\p\b.jpg']);
    expect(b.first.why, ['사진 속 글자']);
  });

  test('visual match needs to stand out from the folder', () {
    final docs = [
      for (var i = 0; i < 20; i++) SearchDoc(path: 'p$i.jpg', sim: 0.02 + (i % 5) * 0.002),
      SearchDoc(path: 'cloud.jpg', sim: 0.12),
    ];
    final hits = rankPhotos('구름', docs);
    expect(hits.map((h) => h.path), ['cloud.jpg']);
    expect(hits.first.why, ['이미지']);
  });

  test('keyword hit ranks above a visual-only hit', () {
    final docs = [
      for (var i = 0; i < 20; i++) SearchDoc(path: 'p$i.jpg', sim: 0.02),
      SearchDoc(path: 'v.jpg', sim: 0.12),
      SearchDoc(path: 'k.jpg', sim: 0.03, memo: PhotoMemo(memo: '하늘에 뭉게구름')),
    ];
    expect(rankPhotos('구름', docs).map((h) => h.path).first, 'k.jpg');
  });
}
