import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';

enum AppTaskKind {
  phoneRecording('i18n.quick_phone_recording_active'),
  modelDownload('i18n.app_task_download'),
  localTranscription('i18n.app_task_local_asr'),
  systemTranscription('i18n.app_task_system_asr'),
  cloudTranscription('i18n.app_task_cloud_asr'),
  audioAnalysis('i18n.app_task_audio_analysis'),
  speakerRecognition('i18n.app_task_speakers'),
  transcriptCorrection('i18n.quick_correct_text'),
  recordingSummary('i18n.quick_recording_generate_summary'),
  speechSynthesis('i18n.app_task_speech_synthesis');

  const AppTaskKind(this.labelKey);

  final String labelKey;
}

typedef AppTaskAction = ({
  String labelKey,
  VoidCallback? onPressed,
  bool destructive,
});

/// In-memory activity for the app header. An instance represents one execution,
/// so multiple operations of the same kind can run and finish independently.
class AppTask {
  AppTask._(
    this._owner,
    this.kind,
    this._label,
    this._onCancel,
    this.subjectLabel,
    this._actions,
    this.onOpen,
  );

  final AppTasks _owner;
  final AppTaskKind kind;
  final String? subjectLabel;
  final VoidCallback? onOpen;
  final String Function()? _label;
  final List<AppTaskAction> Function()? _actions;
  VoidCallback? _onCancel;
  double? _fraction;
  String Function()? _status;
  bool _cancelling = false;
  Stream<double> Function()? meter;
  bool _focused = false;
  bool get focused => _focused;
  set focused(bool value) {
    if (_focused == value) return;
    _focused = value;
    _owner._changed();
  }

  String get label => _label?.call() ?? T(kind.labelKey);
  double? get fraction => _fraction;
  String? get status => _status?.call();
  bool get canCancel => _onCancel != null;
  List<AppTaskAction> get actions => _actions?.call() ?? const [];

  void update({double? fraction, String Function()? status}) {
    if (_cancelling || !_owner._active.contains(this)) return;
    _fraction = fraction?.clamp(0.0, 1.0);
    _status = status;
    _owner._changed();
  }

  void updateClips(int completed, int total) {
    if (total <= 0) return;
    final done = completed.clamp(0, total);
    update(
      fraction: done / total,
      status: () => F('i18n.app_task_clip_count', [done, total]),
    );
  }

  void cancel() {
    final action = _onCancel;
    if (action == null || !_owner._active.contains(this)) return;
    _onCancel = null;
    update(status: () => T('i18n.app_task_cancelling'));
    _cancelling = true;
    action();
  }

  void finish() {
    if (_owner._active.remove(this)) {
      _onCancel = null;
      _owner._changed();
    }
  }
}

class AppTasks extends ChangeNotifier {
  AppTasks() : _controlsScreen = false;
  AppTasks._app() : _controlsScreen = true;

  static final instance = AppTasks._app();
  static const _screenChannel = MethodChannel('between_models/app_tasks');

  final _active = <AppTask>{};
  final bool _controlsScreen;
  bool _screenAwake = false;
  bool _notificationPending = false;
  bool _disposed = false;

  List<AppTask> get active => List.unmodifiable(_active);

  void syncScreenAwake() {
    if (!_controlsScreen || kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.iOS &&
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _screenAwake = _active.isNotEmpty;
    unawaited(_setScreenAwake(_screenAwake));
  }

  Future<void> _setScreenAwake(bool enabled) async {
    try {
      await _screenChannel.invokeMethod<void>('setScreenAwake', enabled);
    } on MissingPluginException {
      // The platform bridge may be absent in tests or during engine teardown.
    } on PlatformException catch (error) {
      debugPrint('Could not update app task screen state: ${error.code}');
    }
  }

  AppTask start(
    AppTaskKind kind, {
    String Function()? label,
    String? subjectLabel,
    VoidCallback? onCancel,
    List<AppTaskAction> Function()? actions,
    VoidCallback? onOpen,
  }) {
    final task = AppTask._(
      this,
      kind,
      label,
      onCancel,
      subjectLabel,
      actions,
      onOpen,
    );
    _active.add(task);
    _changed();
    return task;
  }

  // Coalesce transitions between clips and keep route disposal from rebuilding
  // an ancestor during the current build.
  void _changed() {
    if (_notificationPending) return;
    _notificationPending = true;
    scheduleMicrotask(() {
      _notificationPending = false;
      if (_disposed) return;
      if (_screenAwake != _active.isNotEmpty) syncScreenAwake();
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _active.clear();
    if (_screenAwake) syncScreenAwake();
    super.dispose();
  }
}
