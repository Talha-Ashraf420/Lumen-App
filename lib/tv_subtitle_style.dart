import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The native TV player reads the same three string preferences.
class TvSubtitleStyle {
  static const sizes = {
    'Small': .8,
    'Medium': 1.0,
    'Large': 1.25,
    'Extra large': 1.6,
  };
  static const colors = {
    'White': Colors.white,
    'Yellow': Color(0xffffff00),
    'Cyan': Color(0xff00ffff),
  };
  static const backgrounds = {
    'Clear': Colors.transparent,
    'Light': Color(0x40000000),
    'Dark': Color(0x99000000),
    'Solid': Colors.black,
  };

  final String size;
  final String color;
  final String box;
  const TvSubtitleStyle({
    this.size = 'Medium',
    this.color = 'White',
    this.box = 'Clear',
  });

  static Future<TvSubtitleStyle> load() async {
    final prefs = await SharedPreferences.getInstance();
    // Native Media3 may have changed these since Flutter last used its cache.
    await prefs.reload();
    String read(String key, Iterable<String> choices, String fallback) {
      final value = prefs.get('lumen_tv_sub_$key');
      return value is String && choices.contains(value) ? value : fallback;
    }

    return TvSubtitleStyle(
      size: read('size', sizes.keys, 'Medium'),
      color: read('color', colors.keys, 'White'),
      box: read('box', backgrounds.keys, 'Clear'),
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setString('lumen_tv_sub_size', size),
      prefs.setString('lumen_tv_sub_color', color),
      prefs.setString('lumen_tv_sub_box', box),
    ]);
  }
}
