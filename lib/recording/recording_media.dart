import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';

/// Lock screen integration is optional, including on devices where the user
/// disabled Live Activities. Never expose recording text or speaker names.
class RecordingMedia {
  static const _channel = MethodChannel('between_models/recording_media');
  static Object? _owner;

  static Future<void> _send(String method, [Map<String, Object?>? data]) async {
    if (!supportsWatchCompanion) return;
    try {
      await _channel.invokeMethod<void>(method, data);
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  static Future<void> capture({
    String? label,
    int position = 0,
    String? paused,
  }) => _send(
    'capture',
    label == null
        ? null
        : {'label': label, 'position': position, 'paused': paused},
  );

  static Future<void> update(
    Object owner, {
    required int position,
    required int duration,
    required double speed,
    required Future<void> Function(MethodCall) command,
  }) {
    if (!identical(_owner, owner)) {
      _owner = owner;
      _channel.setMethodCallHandler(command);
    }
    return _send('playback', {
      'label': T('i18n.quick_recordings'),
      'position': position,
      'duration': duration,
      'speed': speed,
    });
  }

  static Future<void> close(Object owner) async {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _channel.setMethodCallHandler(null);
    await _send('close');
  }
}
