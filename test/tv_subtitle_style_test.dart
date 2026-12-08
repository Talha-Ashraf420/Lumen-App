import 'package:flutter_test/flutter_test.dart';
import 'package:lumen_tv/tv_subtitle_style.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'TV captions default to clear and tolerate unknown stored choices',
    () async {
      SharedPreferences.setMockInitialValues({
        'lumen_tv_sub_box': 'removed',
        'lumen_tv_sub_size': 2,
      });
      final style = await TvSubtitleStyle.load();
      expect(
        (style.size, style.color, style.box),
        ('Medium', 'White', 'Clear'),
      );
    },
  );

  test('TV caption choices survive reopening the player', () async {
    SharedPreferences.setMockInitialValues({});
    await const TvSubtitleStyle(
      size: 'Large',
      color: 'Yellow',
      box: 'Light',
    ).save();
    final style = await TvSubtitleStyle.load();
    expect((style.size, style.color, style.box), ('Large', 'Yellow', 'Light'));
  });
}
