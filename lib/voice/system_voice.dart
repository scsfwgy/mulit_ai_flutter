import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:uuid/uuid.dart';

enum OfflineModelPack {
  senseVoice('sensevoice'),
  qwen('qwen'),
  speakers('speakers');

  const OfflineModelPack(this.id);
  final String id;

  String get label => T(switch (this) {
    senseVoice => 'i18n.offline_model_pack_sensevoice',
    qwen => 'i18n.offline_model_pack_qwen',
    speakers => 'i18n.offline_model_pack_speakers',
  });
}

class VoiceDownloadCancelledException extends VoiceException {
  VoiceDownloadCancelledException() : super('');
}

class OfflineModelStatus {
  const OfflineModelStatus({
    required this.installed,
    required this.bytes,
    this.partialBytes = 0,
  });

  final bool installed;
  final int bytes;
  final int partialBytes;
}

class OfflineModelProgress {
  const OfflineModelProgress({
    required this.pack,
    required this.fileIndex,
    required this.totalFiles,
    required this.bytesWritten,
    required this.bytesExpected,
    this.packBytesWritten = 0,
    this.packBytesExpected = 0,
    this.receivedBytes = 0,
    this.verifying = false,
  });

  final OfflineModelPack pack;
  final int fileIndex;
  final int totalFiles;
  final int bytesWritten;
  final int bytesExpected;
  final int packBytesWritten;
  final int packBytesExpected;
  final int receivedBytes;
  final bool verifying;

  double? get fraction {
    if (packBytesExpected > 0) {
      return (packBytesWritten / packBytesExpected).clamp(0.0, 1.0);
    }
    if (verifying || totalFiles <= 0) return null;
    final fileFraction = bytesExpected > 0
        ? (bytesWritten / bytesExpected).clamp(0.0, 1.0)
        : 0.0;
    return (((fileIndex - 1).clamp(0, totalFiles) + fileFraction) / totalFiles)
        .clamp(0.0, 1.0);
  }

  int? get percent {
    if (bytesExpected <= 0) return null;
    return ((bytesWritten * 100) / bytesExpected).round().clamp(0, 100);
  }

  static OfflineModelProgress? fromMap(Object? value) {
    if (value is! Map) return null;
    final pack = OfflineModelPack.values
        .where((pack) => pack.id == value['pack'])
        .firstOrNull;
    final fileIndex = value['fileIndex'];
    final totalFiles = value['totalFiles'];
    final bytesWritten = value['bytesWritten'];
    final bytesExpected = value['bytesExpected'];
    if (pack == null ||
        fileIndex is! int ||
        totalFiles is! int ||
        bytesWritten is! int ||
        bytesExpected is! int) {
      return null;
    }
    return OfflineModelProgress(
      pack: pack,
      fileIndex: fileIndex,
      totalFiles: totalFiles,
      bytesWritten: bytesWritten,
      bytesExpected: bytesExpected,
      packBytesWritten: switch (value['packBytesWritten']) {
        final int bytes => bytes,
        _ => 0,
      },
      packBytesExpected: switch (value['packBytesExpected']) {
        final int bytes => bytes,
        _ => 0,
      },
      receivedBytes: switch (value['receivedBytes']) {
        final int bytes => bytes,
        _ => 0,
      },
      verifying: value['verifying'] == true,
    );
  }
}

typedef OfflineModelDownload = ({
  OfflineModelProgress? progress,
  int? bytesPerSecond,
});

String formatOfflineModelBytes(int bytes) {
  final value = bytes < 0 ? 0 : bytes;
  if (value < 1024 * 1024) return '${(value / 1024).round()} KB';
  if (value < 100 * 1024 * 1024) {
    return '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (value < 1024 * 1024 * 1024) {
    return '${(value / (1024 * 1024)).round()} MB';
  }
  return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatOfflineModelSpeed(int bytesPerSecond) => F(
  'i18n.offline_model_download_speed',
  [formatOfflineModelBytes(bytesPerSecond)],
);

String formatOfflineModelProgress(
  OfflineModelProgress progress, {
  int? bytesPerSecond,
}) {
  final name = progress.pack.label;
  if (progress.verifying) {
    return F('i18n.offline_model_verifying', [
      name,
      progress.fileIndex,
      progress.totalFiles,
    ]);
  }
  final percent = progress.percent;
  final status = percent != null
      ? F('i18n.offline_model_downloading_known', [
          name,
          progress.fileIndex,
          progress.totalFiles,
          formatOfflineModelBytes(progress.bytesWritten),
          formatOfflineModelBytes(progress.bytesExpected),
          percent,
        ])
      : F('i18n.offline_model_downloading_unknown', [
          name,
          progress.fileIndex,
          progress.totalFiles,
          formatOfflineModelBytes(progress.bytesWritten),
        ]);
  return bytesPerSecond == null
      ? status
      : '${formatOfflineModelSpeed(bytesPerSecond)} · $status';
}

class SystemSpeechVoice {
  const SystemSpeechVoice(
    this.identifier,
    this.name,
    this.language,
    this.quality,
  );
  final String identifier;
  final String name;
  final String language;
  final int quality;

  String get label =>
      '$name · $language · ${T(switch (quality) {
        2 => 'i18n.system_voice_enhanced',
        3 => 'i18n.system_voice_premium',
        _ => 'i18n.system_voice_standard',
      })}';
}

class SystemVoice {
  static const channel = MethodChannel('between_models/system_voice');

  static Future<Result?> _call<Result>(
    String method, [
    Object? arguments,
  ]) async {
    try {
      return await channel.invokeMethod<Result>(method, arguments);
    } on PlatformException catch (error) {
      if (error.code == 'offline_model_cancelled') {
        throw VoiceDownloadCancelledException();
      }
      throw VoiceException(
        T(switch (error.code) {
          'speech_permission' => 'i18n.system_speech_permission',
          'speech_unavailable' => 'i18n.system_speech_unavailable',
          'invalid_audio' when method.startsWith('transcribeWith') =>
            'i18n.transcription_failed_try_again',
          'sensevoice_unavailable' => 'i18n.sensevoice_unavailable',
          'qwen_unavailable' => 'i18n.qwen_local_unavailable',
          'offline_model_download' => 'i18n.offline_model_download_failed',
          'offline_model_delete' => 'i18n.offline_model_delete_failed',
          _ => 'i18n.system_voice_failed',
        }),
      );
    } on MissingPluginException {
      throw VoiceException(T('i18n.system_speech_unavailable'));
    }
  }

  static Future<void> prepareRecognition(String locale) =>
      _call<void>('prepareRecognition', {'locale': locale});

  static Future<String> transcribe(Uint8List audio, String locale) async =>
      validateTranscript(
        await _call<String>('transcribe', {'audio': audio, 'locale': locale}) ??
            '',
      );

  static Future<String> transcribeWithSenseVoice(Uint8List pcm16) =>
      _transcribeOffline(pcm16, qwen: false);

  static Future<String> _transcribeOffline(
    Uint8List pcm16, {
    required bool qwen,
    String? requestId,
  }) async => validateTranscript(
    await _call<String>(
          qwen ? 'transcribeWithQwen' : 'transcribeWithSenseVoice',
          {'audio': pcm16, 'requestId': ?requestId},
        ) ??
        '',
  );

  static final _offlineDownloads =
      ValueNotifier<Map<OfflineModelPack, OfflineModelDownload>>(const {});
  static ValueListenable<Map<OfflineModelPack, OfflineModelDownload>>
  get offlineDownloads => _offlineDownloads;
  static final _downloadTasks = <OfflineModelPack, Future<void>>{};
  static final _downloadActivities = <OfflineModelPack, AppTask>{};
  static final _receivedBytes = <OfflineModelPack, int>{};
  static final _localTranscriptionStarted = <String, VoidCallback>{};

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'localTranscriptionStarted') {
      if (call.arguments case final String requestId) {
        _localTranscriptionStarted.remove(requestId)?.call();
      }
      return null;
    }
    if (call.method != 'offlineModelProgress') return null;
    final progress = OfflineModelProgress.fromMap(call.arguments);
    if (progress == null) return null;
    final pack = progress.pack;
    final current = _offlineDownloads.value[pack];
    if (current == null) return null;
    if (progress.receivedBytes > 0) {
      _receivedBytes.update(
        pack,
        (bytes) => bytes + progress.receivedBytes,
        ifAbsent: () => progress.receivedBytes,
      );
    }
    _updateDownload(pack, (
      progress: progress,
      bytesPerSecond: current.bytesPerSecond,
    ));
    return null;
  }

  static void _updateDownload(
    OfflineModelPack pack,
    OfflineModelDownload download,
  ) {
    final fraction = download.progress?.fraction;
    _downloadActivities[pack]?.update(
      fraction: fraction,
      status: () {
        if (download.progress?.verifying ?? false) {
          return T('i18n.offline_model_download_checking');
        }
        if (fraction == null) {
          return T('i18n.offline_model_download_preparing');
        }
        return [
          '${(fraction * 100).floor()}%',
          if (download.bytesPerSecond case final rate?)
            formatOfflineModelSpeed(rate),
        ].join(' · ');
      },
    );
    _offlineDownloads.value = {..._offlineDownloads.value, pack: download};
  }

  static Future<void> downloadOfflineModel(OfflineModelPack pack) =>
      _downloadTasks.putIfAbsent(pack, () => _downloadPack(pack));

  static Future<void> _downloadPack(OfflineModelPack pack) async {
    channel.setMethodCallHandler(_handleNativeCall);
    _downloadActivities[pack] = AppTasks.instance.start(
      AppTaskKind.modelDownload,
      label: () => pack.label,
    );
    _updateDownload(pack, (progress: null, bytesPerSecond: null));
    var lastTick = 0;
    final sample = Timer.periodic(const Duration(seconds: 1), (timer) {
      final received = _receivedBytes.remove(pack) ?? 0;
      final rate = (received / (timer.tick - lastTick)).round();
      lastTick = timer.tick;
      final download = _offlineDownloads.value[pack];
      if (download == null ||
          download.progress == null ||
          download.bytesPerSecond == rate) {
        return;
      }
      _updateDownload(pack, (
        progress: download.progress,
        bytesPerSecond: rate,
      ));
    });
    try {
      await _call<void>(switch (pack) {
        OfflineModelPack.senseVoice => 'prepareSenseVoice',
        OfflineModelPack.qwen => 'prepareQwen',
        OfflineModelPack.speakers => 'prepareSpeakerModels',
      });
    } finally {
      sample.cancel();
      _receivedBytes.remove(pack);
      _downloadTasks.remove(pack);
      _downloadActivities.remove(pack)?.finish();
      _offlineDownloads.value = {..._offlineDownloads.value}..remove(pack);
    }
  }

  static Future<bool> isQwenInstalled() async =>
      await _call<bool>('isQwenInstalled') ?? false;

  static Future<Map<OfflineModelPack, OfflineModelStatus>>
  offlineModelStatuses() async {
    const empty = OfflineModelStatus(installed: false, bytes: 0);
    final defaults = {
      for (final pack in OfflineModelPack.values) pack: empty,
    };
    Object? raw;
    try {
      raw = await _call<Object?>('offlineModelStatuses');
    } on VoiceException {
      return defaults;
    }
    if (raw is! Map) return defaults;
    return {
      for (final pack in OfflineModelPack.values)
        pack: switch (raw[pack.id]) {
          {'installed': final bool installed, 'bytes': final int bytes} =>
            OfflineModelStatus(
              installed: installed,
              bytes: bytes,
              partialBytes: switch ((raw[pack.id] as Map)['partialBytes']) {
                final int partial => partial,
                _ => 0,
              },
            ),
          _ => empty,
        },
    };
  }

  static Future<void> deleteOfflineModel(OfflineModelPack pack) =>
      _call<void>('deleteOfflineModel', {'pack': pack.id});

  static Future<void> cancelOfflineModelDownload(OfflineModelPack pack) async {
    try {
      await channel.invokeMethod<void>('cancelOfflineModelDownload', {
        'pack': pack.id,
      });
    } catch (_) {}
  }

  static Future<String> transcribeWithQwen(Uint8List pcm16) =>
      _transcribeOffline(pcm16, qwen: true);

  static Future<String?> transcribeLocally(
    Uint8List pcm16, {
    required bool qwen,
    required Future<void> cancelled,
    required VoidCallback onStarted,
  }) async {
    final requestId = const Uuid().v4();
    _localTranscriptionStarted[requestId] = onStarted;
    channel.setMethodCallHandler(_handleNativeCall);
    try {
      final text = await Future.any<String?>([
        _transcribeOffline(pcm16, qwen: qwen, requestId: requestId),
        cancelled.then<String?>((_) => null),
      ]).timeout(const Duration(seconds: 45));
      if (text == null) unawaited(_cancelLocalTranscription(requestId));
      return text;
    } on TimeoutException {
      unawaited(_cancelLocalTranscription(requestId));
      throw VoiceException(T('i18n.local_dictation_timeout'));
    } finally {
      _localTranscriptionStarted.remove(requestId);
    }
  }

  static Future<void> _cancelLocalTranscription(String requestId) async {
    try {
      await channel.invokeMethod<void>('cancelLocalTranscription', requestId);
    } on PlatformException {
      // The UI has already stopped waiting for this request.
    } on MissingPluginException {
      // The engine may have detached during cancellation.
    }
  }

  static Future<List<SystemSpeechVoice>> availableVoices() async {
    final values = await _call<List<Object?>>('voices') ?? [];
    return values.map((value) {
      final item = Map<String, Object?>.from(value as Map);
      return SystemSpeechVoice(
        item['identifier'] as String,
        item['name'] as String,
        item['language'] as String,
        item['quality'] as int,
      );
    }).toList();
  }

  // Completes when speaking ends; callers keep their existing generation checks.
  static Future<void> speak(
    String text,
    String locale, {
    String? voiceIdentifier,
  }) => _call<void>('speak', {
    'text': text,
    'locale': locale,
    if (voiceIdentifier?.isNotEmpty == true) 'voiceIdentifier': voiceIdentifier,
  });

  static Future<void> stop() async {
    try {
      await channel.invokeMethod<void>('stop');
    } catch (_) {
      // Best effort during disposal or an audio interruption.
    }
  }

  static Future<void> cancelRecognition() async {
    try {
      await channel.invokeMethod<void>('cancelRecognition');
    } catch (_) {}
  }
}
