import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';

enum OfflineModelPack {
  senseVoice('sensevoice'),
  qwen('qwen'),
  speakers('speakers');

  const OfflineModelPack(this.id);
  final String id;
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
    this.verifying = false,
  });

  final String pack;
  final int fileIndex;
  final int totalFiles;
  final int bytesWritten;
  final int bytesExpected;
  final bool verifying;

  double? get fraction {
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
    final pack = value['pack'];
    final fileIndex = value['fileIndex'];
    final totalFiles = value['totalFiles'];
    final bytesWritten = value['bytesWritten'];
    final bytesExpected = value['bytesExpected'];
    if (pack is! String ||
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
      verifying: value['verifying'] == true,
    );
  }
}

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

String formatOfflineModelProgress(OfflineModelProgress progress) {
  final name = T(switch (progress.pack) {
    'sensevoice' => 'i18n.offline_model_pack_sensevoice',
    'qwen' => 'i18n.offline_model_pack_qwen',
    _ => 'i18n.offline_model_pack_speakers',
  });
  if (progress.verifying) {
    return F('i18n.offline_model_verifying', [
      name,
      progress.fileIndex,
      progress.totalFiles,
    ]);
  }
  final percent = progress.percent;
  if (percent != null) {
    return F('i18n.offline_model_downloading_known', [
      name,
      progress.fileIndex,
      progress.totalFiles,
      formatOfflineModelBytes(progress.bytesWritten),
      formatOfflineModelBytes(progress.bytesExpected),
      percent,
    ]);
  }
  return F('i18n.offline_model_downloading_unknown', [
    name,
    progress.fileIndex,
    progress.totalFiles,
    formatOfflineModelBytes(progress.bytesWritten),
  ]);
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

  static Future<String> transcribeWithSenseVoice(Uint8List pcm16) async =>
      validateTranscript(
        await _call<String>('transcribeWithSenseVoice', {'audio': pcm16}) ?? '',
      );

  static final _progressListeners =
      <String, Set<void Function(OfflineModelProgress progress)>>{};

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method != 'offlineModelProgress') return null;
    final progress = OfflineModelProgress.fromMap(call.arguments);
    if (progress == null) return null;
    final listeners = _progressListeners[progress.pack]?.toList();
    if (listeners == null) return null;
    for (final listener in listeners) {
      listener(progress);
    }
    return null;
  }

  static Future<void> _preparePack(
    String method,
    OfflineModelPack pack, {
    void Function(OfflineModelProgress progress)? onProgress,
  }) async {
    if (onProgress != null) {
      if (_progressListeners.values.every((items) => items.isEmpty)) {
        channel.setMethodCallHandler(_handleNativeCall);
      }
      _progressListeners.putIfAbsent(pack.id, () => {}).add(onProgress);
    }
    try {
      await _call<void>(method);
    } finally {
      if (onProgress != null) {
        final listeners = _progressListeners[pack.id];
        listeners?.remove(onProgress);
        if (listeners?.isEmpty == true) {
          _progressListeners.remove(pack.id);
        }
      }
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

  static Future<void> prepareSenseVoice({
    void Function(OfflineModelProgress progress)? onProgress,
  }) => _preparePack(
    'prepareSenseVoice',
    OfflineModelPack.senseVoice,
    onProgress: onProgress,
  );

  static Future<void> prepareQwen({
    void Function(OfflineModelProgress progress)? onProgress,
  }) => _preparePack('prepareQwen', OfflineModelPack.qwen, onProgress: onProgress);

  static Future<void> prepareSpeakerModels({
    void Function(OfflineModelProgress progress)? onProgress,
  }) => _preparePack(
    'prepareSpeakerModels',
    OfflineModelPack.speakers,
    onProgress: onProgress,
  );

  static Future<String> transcribeWithQwen(Uint8List pcm16) async =>
      validateTranscript(
        await _call<String>('transcribeWithQwen', {'audio': pcm16}) ?? '',
      );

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
