import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:path/path.dart' as p;
import 'package:record/record.dart';
import 'package:mulit_ai_flutter/recording/recording_media.dart';
import 'package:uuid/uuid.dart';

abstract class QuickRecordingClipBackend {
  Future<bool> hasPermission();
  Future<void> start(String path);
  Future<String?> stop();
  Future<void> dispose();
}

class RecordClipBackend implements QuickRecordingClipBackend {
  final AudioRecorder _recorder = AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start(String path) => _recorder.start(
    const RecordConfig(
      encoder: AudioEncoder.aacLc,
      sampleRate: 16000,
      bitRate: 48000,
      numChannels: 1,
    ),
    path: path,
  );

  @override
  Future<String?> stop() => _recorder.stop();

  @override
  Future<void> dispose() => _recorder.dispose();
}

enum PhoneQuickRecordingPhase { idle, recording, paused }

class QuickRecordingPhoneRecorder extends ChangeNotifier {
  QuickRecordingPhoneRecorder({
    QuickRecordingClipBackend? backend,
    Duration clipDuration = const Duration(seconds: 25),
    DateTime Function()? now,
  }) : _backend = backend ?? RecordClipBackend(),
       // ignore: prefer_initializing_formals
       _clipDuration = clipDuration,
       _now = now ?? DateTime.now,
       _elapsedTimeMs = now == null
           ? _monotonicMilliseconds()
           : (() => now().millisecondsSinceEpoch);

  static final QuickRecordingPhoneRecorder instance =
      QuickRecordingPhoneRecorder();
  static const _uuid = Uuid();
  static final _idPattern = RegExp(
    r'^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$',
  );

  static int Function() _monotonicMilliseconds() {
    final clock = Stopwatch()..start();
    return () => clock.elapsedMilliseconds;
  }

  final QuickRecordingClipBackend _backend;
  final Duration _clipDuration;
  final DateTime Function() _now;
  final int Function() _elapsedTimeMs;

  PhoneQuickRecordingPhase _phase = PhoneQuickRecordingPhase.idle;
  String? _activeId;
  Directory? _activeDir;
  int _createdAt = 0;
  int _revision = 0;
  int _partCount = 0;
  int _recordedMs = 0;
  int? _clipStartedAtMs;
  String? _error;
  Timer? _rotateTimer;
  Timer? _ticker;
  Future<void> _serial = Future<void>.value();
  QuickRecordingLibrary? _library;
  AppTask? _task;
  bool _taskActionBusy = false;
  String? _lastDiscardedId;
  ValueChanged<bool>? _onFinish;

  Stream<double> get levels async* {
    final backend = _backend;
    if (backend is! RecordClipBackend) return;
    while (isRecording) {
      try {
        final db = (await backend._recorder.getAmplitude()).current;
        yield db.isFinite ? ((db + 60) / 60).clamp(0.0, 1.0) : 0.0;
      } on Exception {
        yield 0.0;
      }
      await Future<void>.delayed(const Duration(milliseconds: 75));
    }
  }

  void focus(String id, bool visible) {
    if (id == activeId) _task?.focused = visible;
  }

  List<AppTaskAction> get controls => _task?.actions ?? const [];
  PhoneQuickRecordingPhase get phase => _phase;
  bool get isActive => _phase != PhoneQuickRecordingPhase.idle;
  bool get isRecording => _phase == PhoneQuickRecordingPhase.recording;
  bool get isPaused => _phase == PhoneQuickRecordingPhase.paused;
  String? get activeId => _activeId;
  String? get lastDiscardedId => _lastDiscardedId;
  String? get error => _error;

  int get elapsedMs {
    final startedAtMs = _clipStartedAtMs;
    final clipMs = (isRecording && startedAtMs != null)
        ? (_elapsedTimeMs() - startedAtMs).clamp(0, 60000)
        : 0;
    return _recordedMs + clipMs;
  }

  void attachLibrary(QuickRecordingLibrary library) {
    _library = library;
  }

  void detachLibrary(QuickRecordingLibrary library) {
    if (!isActive && identical(_library, library)) {
      _library = null;
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serial = _serial.catchError((Object _) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  VoidCallback? get openActive => _task?.onOpen;

  Future<bool> start(
    QuickRecordingLibrary library, {
    ValueChanged<String>? onOpen,
    ValueChanged<bool>? onFinish,
  }) => _enqueue(() async {
    _library = library;
    _error = null;
    if (_phase != PhoneQuickRecordingPhase.idle) return false;
    final permitted = await _backend.hasPermission();
    if (!permitted) {
      _error = T('i18n.quick_phone_record_mic_denied');
      _publish();
      return false;
    }
    final root = await library.resolveRoot();
    final id = _uuid.v4().toUpperCase();
    final dir = Directory(p.join(root.path, id));
    await dir.create(recursive: true);

    _activeId = id;
    _activeDir = dir;
    _createdAt = _now().millisecondsSinceEpoch;
    _revision = 1;
    _partCount = 0;
    _recordedMs = 0;
    _phase = PhoneQuickRecordingPhase.recording;
    try {
      await _writeState('recording');
      await _startNextClip();
    } catch (_) {
      _clearActiveState();
      await dir.delete(recursive: true);
      _error = T('i18n.audio_capture_failed_try_again');
      _publish();
      return false;
    }
    _onFinish = onFinish;
    _task = AppTasks.instance.start(
      AppTaskKind.phoneRecording,
      onOpen: onOpen == null ? null : () => onOpen(id),
      label: () => T(
        isPaused
            ? (isDesktopApp
                  ? 'i18n.quick_desktop_recording_paused'
                  : 'i18n.quick_phone_recording_paused')
            : (isDesktopApp
                  ? 'i18n.quick_desktop_recording_active'
                  : AppTaskKind.phoneRecording.labelKey),
      ),
      actions: () => [
        (
          labelKey: isPaused
              ? 'i18n.quick_phone_record_resume'
              : 'i18n.quick_phone_record_pause',
          onPressed: _taskActionBusy
              ? null
              : () => _runTaskAction(
                  () => isPaused ? resume(library) : pause(library),
                ),
          destructive: false,
        ),
        (
          labelKey: 'i18n.quick_phone_record_finish',
          onPressed: _taskActionBusy
              ? null
              : () => _runTaskAction(() => finish(library)),
          destructive: true,
        ),
      ],
    );
    _task?.meter = () => levels;
    _startTicker();
    _publish();
    await _library?.refresh();
    return true;
  });

  Future<void> pause(QuickRecordingLibrary library) => _enqueue(() async {
    _library = library;
    if (_phase != PhoneQuickRecordingPhase.recording) return;
    _error = null;
    _stopTimers();
    try {
      await _sealCurrentClip(nextPhase: 'paused');
    } catch (_) {
      _clipStartedAtMs = null;
      _phase = PhoneQuickRecordingPhase.paused;
      _revision++;
      try {
        await _writeState('paused');
      } catch (_) {}
      _error = T('i18n.audio_capture_failed_try_again');
      _publish();
      await _library?.refresh();
      return;
    }
    _phase = PhoneQuickRecordingPhase.paused;
    _publish();
    await _library?.refresh();
  });

  Future<void> resume(QuickRecordingLibrary library) => _enqueue(() async {
    _library = library;
    _error = null;
    if (_phase != PhoneQuickRecordingPhase.paused || _activeDir == null) {
      return;
    }
    final permitted = await _backend.hasPermission();
    if (!permitted) {
      _error = T('i18n.quick_phone_record_mic_denied');
      _publish();
      return;
    }
    _revision++;
    try {
      await _writeState('recording');
      await _startNextClip();
    } catch (_) {
      _phase = PhoneQuickRecordingPhase.paused;
      _revision++;
      try {
        await _writeState('paused');
      } catch (_) {}
      _error = T('i18n.audio_capture_failed_try_again');
      _publish();
      return;
    }
    _phase = PhoneQuickRecordingPhase.recording;
    _startTicker();
    _publish();
    await _library?.refresh();
  });

  Future<String?> finish(QuickRecordingLibrary library) => _enqueue(() async {
    _library = library;
    if (_phase == PhoneQuickRecordingPhase.idle || _activeDir == null) {
      return null;
    }
    _error = null;
    _stopTimers();
    final id = _activeId;
    final dir = _activeDir!;
    var sealFailed = false;
    if (_phase == PhoneQuickRecordingPhase.recording) {
      try {
        await _sealCurrentClip();
      } catch (_) {
        _clipStartedAtMs = null;
        sealFailed = true;
      }
    }
    final discard = _recordedMs < minimumQuickRecordingDurationMs;
    try {
      if (discard) {
        if (await dir.exists()) await dir.delete(recursive: true);
        _lastDiscardedId = id;
      } else {
        if (sealFailed) {
          final capturing = File(p.join(dir.path, 'capturing.m4a'));
          if (await capturing.exists()) await capturing.delete();
        }
        _revision++;
        await _writeState('finished');
      }
    } catch (_) {
      sealFailed = true;
    } finally {
      _clearActiveState();
      if (sealFailed) {
        _error = T('i18n.audio_capture_failed_try_again');
      }
      _publish();
    }
    final done = _onFinish;
    _onFinish = null;
    await _library?.refresh();
    if (!sealFailed) done?.call(discard);
    return discard ? null : id;
  });

  Future<void> recoverInterrupted(QuickRecordingLibrary library) =>
      _enqueue(() async {
        final root = await library.resolveRoot();
        if (!await root.exists()) return;
        var changed = false;
        await for (final entry in root.list(followLinks: false)) {
          if (entry is! Directory) continue;
          final id = p.basename(entry.path);
          if (!_idPattern.hasMatch(id) || id == _activeId) continue;
          final stateFile = File(p.join(entry.path, 'state.json'));
          if (!await stateFile.exists()) continue;
          Map<String, Object?>? state;
          try {
            final decoded = jsonDecode(await stateFile.readAsString());
            if (decoded is Map<String, Object?>) state = decoded;
          } catch (_) {
            continue;
          }
          if (state == null ||
              state['source'] != 'phone' ||
              state['phase'] != 'recording') {
            continue;
          }
          final capturing = File(p.join(entry.path, 'capturing.m4a'));
          if (await capturing.exists()) {
            await capturing.delete();
          }
          var partCount = 0;
          var recordedMs = 0;
          await for (final item in entry.list(followLinks: false)) {
            if (item is! File) continue;
            final name = p.basename(item.path);
            if (!name.startsWith('part-') || p.extension(name) != '.json') {
              continue;
            }
            try {
              final manifest = jsonDecode(await item.readAsString());
              if (manifest is Map<String, Object?>) {
                final idx = (manifest['index'] as num?)?.toInt();
                final startedAt = (manifest['startedAt'] as num?)?.toInt();
                final durationMs = (manifest['durationMs'] as num?)?.toInt();
                if (idx != null &&
                    startedAt != null &&
                    durationMs != null &&
                    durationMs > 0) {
                  partCount = partCount > idx + 1 ? partCount : idx + 1;
                  recordedMs += durationMs;
                }
              }
            } catch (_) {}
          }
          if (partCount == 0) {
            await entry.delete(recursive: true);
          } else {
            final next = Map<String, Object?>.from(state)
              ..['phase'] = 'finished'
              ..['partCount'] = partCount
              ..['recordedMs'] = recordedMs
              ..['revision'] = ((state['revision'] as num?)?.toInt() ?? 0) + 1;
            await _writeJsonAtomically(stateFile, next);
          }
          changed = true;
        }
        if (changed) {
          await library.refresh();
        }
      });

  Future<void> _startNextClip() async {
    final dir = _activeDir!;
    final capturing = File(p.join(dir.path, 'capturing.m4a'));
    if (await capturing.exists()) {
      await capturing.delete();
    }
    await _backend.start(capturing.path);
    _clipStartedAtMs = _elapsedTimeMs();
    _rotateTimer?.cancel();
    _rotateTimer = Timer(_clipDuration, () {
      unawaited(
        _enqueue(() async {
          if (_phase != PhoneQuickRecordingPhase.recording) return;
          try {
            await _sealCurrentClip(nextPhase: 'recording');
            await _startNextClip();
          } on Exception {
            _clipStartedAtMs = null;
            _stopTimers();
            _phase = PhoneQuickRecordingPhase.paused;
            _error = T('i18n.audio_capture_failed_try_again');
            _revision++;
            try {
              await _writeState('paused');
            } on FileSystemException {
              /* Keep the last sealed clips. */
            }
          }
          _publish();
          await _library?.refresh();
        }),
      );
    });
  }

  Future<void> _sealCurrentClip({String? nextPhase}) async {
    final dir = _activeDir;
    final id = _activeId;
    if (dir == null || id == null) return;
    final startedAtMs = _clipStartedAtMs;
    final elapsedClip = startedAtMs == null
        ? 0
        : (_elapsedTimeMs() - startedAtMs).clamp(1, 40000);
    final stoppedPath = await _backend.stop();
    final capturing = File(
      stoppedPath != null && stoppedPath.isNotEmpty
          ? stoppedPath
          : p.join(dir.path, 'capturing.m4a'),
    );
    _clipStartedAtMs = null;

    if (await capturing.exists()) {
      final bytes = await capturing.readAsBytes();
      if (elapsedClip > 0 &&
          bytes.isNotEmpty &&
          bytes.length <= 4 * 1024 * 1024) {
        final index = _partCount;
        final checksum = sha256.convert(bytes).toString();
        final audioFile = File(p.join(dir.path, 'part-$index.m4a'));
        if (await audioFile.exists()) await audioFile.delete();
        await capturing.rename(audioFile.path);
        final manifest = <String, Object?>{
          'id': id,
          'index': index,
          'createdAt': _createdAt,
          'startedAt': _createdAt + _recordedMs,
          'durationMs': elapsedClip,
          'checksum': checksum,
        };
        await _writeJsonAtomically(
          File(p.join(dir.path, 'part-$index.json')),
          manifest,
        );
        _partCount++;
        _recordedMs += elapsedClip;
      } else {
        await capturing.delete();
      }
    }
    if (nextPhase != null) {
      _revision++;
      await _writeState(nextPhase);
    }
  }

  Future<void> _writeState(String phase) async {
    final dir = _activeDir;
    final id = _activeId;
    if (dir == null || id == null) return;
    await _writeJsonAtomically(File(p.join(dir.path, 'state.json')), {
      'id': id,
      'createdAt': _createdAt,
      'revision': _revision,
      'phase': phase,
      'partCount': _partCount,
      'recordedMs': _recordedMs,
      'source': 'phone',
    });
  }

  Future<void> _writeJsonAtomically(
    File file,
    Map<String, Object?> data,
  ) async {
    final temp = File('${file.path}.partial');
    await temp.writeAsString(jsonEncode(data), flush: true);
    await temp.rename(file.path);
  }

  PhoneQuickRecordingPhase _publishedPhase = PhoneQuickRecordingPhase.idle;
  void _publish() {
    if (_publishedPhase != _phase) {
      _publishedPhase = _phase;
      unawaited(
        RecordingMedia.capture(
          label: _task?.label,
          position: elapsedMs,
          paused: isPaused ? formatRecordingDuration(elapsedMs) : null,
        ),
      );
    }
    _task?.update(status: () => _error ?? formatRecordingDuration(elapsedMs));
    notifyListeners();
  }

  Future<void> _runTaskAction(Future<void> Function() action) async {
    if (_taskActionBusy) return;
    _taskActionBusy = true;
    _error = null;
    _publish();
    try {
      await action();
    } on Exception {
      _error = T('i18n.audio_capture_failed_try_again');
    } finally {
      _taskActionBusy = false;
      _publish();
    }
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (isRecording) _publish();
    });
  }

  void _stopTimers() {
    _rotateTimer?.cancel();
    _rotateTimer = null;
    _ticker?.cancel();
    _ticker = null;
  }

  void _clearActiveState() {
    _task?.finish();
    _task = null;
    _stopTimers();
    _phase = PhoneQuickRecordingPhase.idle;
    _activeId = null;
    _activeDir = null;
    _createdAt = 0;
    _revision = 0;
    _partCount = 0;
    _recordedMs = 0;
    _clipStartedAtMs = null;
  }

  @override
  void dispose() {
    if (isActive) unawaited(RecordingMedia.capture());
    _task?.finish();
    _task = null;
    _stopTimers();
    unawaited(_backend.dispose());
    super.dispose();
  }
}
