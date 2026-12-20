import 'package:acg/ui/photo_info.dart';
import 'package:flutter_test/flutter_test.dart';

PhotoInfo sony() => PhotoInfo({
      'file_name': 'DSC01234.ARW', 'file_size': 25 * 1024 * 1024, 'format': 'ARW', 'width': 7008, 'height': 4672,
      'make': 'SONY', 'model': 'ILCE-7M4', 'lens': 'FE 35mm F1.8', 'focal_mm': 35.0, 'f_number': 2.8,
      'exposure_s': 0.004, 'iso': 400, 'exposure_bias': -0.7, 'date_time': '2026:12:20 13:59:58',
    });

void main() {
  test('model names', () {
    PhotoInfo m(String make, String model) => PhotoInfo({'make': make, 'model': model});
    expect(m('SONY', 'ILCE-7M4').model, 'α7 IV');
    expect(m('SONY', 'ILCE-7RM4A').model, 'α7R IVA');
    expect(m('SONY', 'ILCE-6400').model, 'α6400');
    expect(m('SONY', 'ILCE-7CR').model, 'α7CR');
    expect(m('NIKON CORPORATION', 'NIKON Z 6_2').model, 'Z 6II');
    expect(m('Canon', 'Canon EOS R5').camera, 'Canon EOS R5');
    expect(m('FUJIFILM', 'X-T5').camera, 'FUJIFILM X-T5');
    expect(m('Apple', 'iPhone 16 Pro').camera, 'iPhone 16 Pro');
    expect(sony().exposure, ['35mm', 'f/2.8', '1/250s', 'ISO 400']);
    expect(sony().ev, '−0.7 EV');
    expect(sony().date, '2026.12.20 13:59');
  });
}
