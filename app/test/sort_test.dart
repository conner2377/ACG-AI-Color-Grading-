import 'package:acg/ui/sort_view.dart';
import 'package:flutter_test/flutter_test.dart';

SortPhoto ph(String path, List<double> c, {double t = 0, List<double>? gps}) => SortPhoto(path, path, t, c, gps);

void main() {
  test('color, brightness, date and place sorting', () {
    expect(colorName([0.8, 0.1, 0.1]), '빨강');
    expect(colorName([0.1, 0.2, 0.8]), '파랑');
    expect(colorName([0.5, 0.5, 0.52]), '흑백·무채색');
    expect(colorName([0.05, 0.05, 0.08]), '어두운 사진');
    final ps = [
      ph('a', [0.1, 0.1, 0.1], t: 1765756800, gps: [37.5665, 126.978]), // 2025-12-15, Seoul
      ph('b', [0.9, 0.9, 0.9], t: 1765756800 + 3600, gps: [37.57, 126.98]),
      ph('c', [0.4, 0.4, 0.4], t: 1765756800 + 86400, gps: [35.1796, 129.0756]), // Busan
      ph('d', [0.4, 0.4, 0.4]),
    ];
    expect(sortByBrightness(ps).map((f) => f.$1), ['어두운 사진', '보통 밝기', '밝은 사진']);
    final dates = sortByDate(ps);
    expect(dates.firstWhere((f) => f.$1 == '2025-12-15').$2, ['a', 'b']);
    expect(dates.any((f) => f.$1 == '날짜 모름'), isTrue);
    final places = sortByPlace(ps);
    expect(places.length, 3); // Seoul (a, b), Busan (c), no GPS (d)
    expect(places.firstWhere((f) => f.$2.contains('a')).$2, ['a', 'b']);
  });
}
