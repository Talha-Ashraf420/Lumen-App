import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Runtime device characteristics that materially change Lumen's workload.
///
/// Screen width alone is not enough to identify a television: desktop windows,
/// tablets and TVs can all be wide. Android reports its UI mode and hardware
/// features through the native bridge instead.
class DeviceProfile {
  DeviceProfile._();

  static const _channel = MethodChannel('lumen/device');
  static const _forceTelevisionForTesting = bool.fromEnvironment(
    'LUMEN_FORCE_TV',
  );

  static bool isTelevision = false;

  /// True for the installed phone/tablet application. Android TV is kept
  /// separate even though it shares Android as its operating system.
  static bool get isMobileApp =>
      !kIsWeb &&
      !isTelevision &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Native panel mode rather than Flutter's render-surface size. Several 4K
  /// Android TVs render applications into a 1080p surface, so MediaQuery alone
  /// cannot tell that their density needs normalising.
  static Size? televisionPanelSize;

  static Future<void> detect(List<String> arguments) async {
    // Lets local/emulator builds exercise the real TV paths without changing
    // production detection. The flag is absent from shipping builds.
    if (_forceTelevisionForTesting) {
      isTelevision = true;
      return;
    }
    if (kIsWeb || !Platform.isAndroid) {
      isTelevision = false;
      televisionPanelSize = null;
      return;
    }
    try {
      isTelevision = switch (arguments.firstOrNull) {
        'android-tv' => true,
        'android-handheld' => false,
        _ =>
          await _channel
                  .invokeMethod<bool>('isTelevision')
                  .timeout(const Duration(milliseconds: 800)) ??
              false,
      };
    } catch (_) {
      // Feature detection is an optimization, never a startup requirement.
      isTelevision = false;
    }
    televisionPanelSize = null;
    if (isTelevision) {
      try {
        final dimensions = await _channel
            .invokeMapMethod<String, dynamic>('displaySize')
            .timeout(const Duration(milliseconds: 500));
        final width = (dimensions?['width'] as num?)?.toDouble() ?? 0;
        final height = (dimensions?['height'] as num?)?.toDouble() ?? 0;
        televisionPanelSize = width > 0 && height > 0
            ? Size(width, height)
            : null;
      } catch (_) {
        // Retain television behaviour if an unusual vendor cannot expose its
        // native panel mode; Flutter surface metrics remain the fallback.
      }
    }
  }
}
