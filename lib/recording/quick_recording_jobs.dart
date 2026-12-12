import 'package:flutter/foundation.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:mulit_ai_flutter/voice/voice_selection.dart';

class RecordingJobResult {
  const RecordingJobResult({
    this.version,
    this.error,
    this.showSettings = false,
  });

  final RecordingTextVersion? version;
  final String? error;
  final bool showSettings;
}

/// Owns confirmed operations for the lifetime of the recording library.
class QuickRecordingJobs extends ChangeNotifier {
  QuickRecordingJobs._(this._library) {
    _library.addListener(_recordingsChanged);
  }

  static final _instances = Expando<QuickRecordingJobs>();
  static QuickRecordingJobs of(QuickRecordingLibrary library) =>
      _instances[library] ??= QuickRecordingJobs._(library);

  final QuickRecordingLibrary _library;
  final _running = <String, _RecordingOperation>{};
  final _results = <String, RecordingJobResult>{};

  AppTask? activeFor(String id) => _running[id]?.activity;
  RecordingJobResult? resultFor(String id) => _results[id];

  void dismissError(String id) {
    if (_results[id]?.error != null) _results.remove(id);
  }

  void _recordingsChanged() {
    for (final MapEntry(:key, :value) in _running.entries) {
      final recording = _library.byId(key);
      if (recording == null || (value.needsAudio && !recording.hasAudio)) {
        value.activity.cancel();
      }
    }
    _results.removeWhere((id, _) => _library.byId(id) == null);
  }

  Future<void> summarize({
    String instructions = "",
    required QuickRecording recording,
    required RecordingTextVersion version,
    required List<QuickRecordingPart> parts,
    required ProviderConfig provider,
    required String model,
    required String apiKey,
  }) => _run(
    recording.id,
    AppTaskKind.recordingSummary,
    failureKey: 'i18n.quick_recording_summary_failed',
    modelErrorSettings: true,
    work: (job) async {
      final start = parts.first.offsetMs;
      final end = parts.last.endMs;
      final marks = recording.notes.marks.keys;
      final transcript = parts
          .map(
            (part) =>
                '${marks.any((t) => t >= part.offsetMs && t < part.endMs) ? '★ ' : ''}[${formatRecordingDuration(part.offsetMs)}] ${part.textForSummary(version)!.trim()}',
          )
          .join('\n');
      final text = await summarizeQuickRecording(
        transcript: transcript,
        instructions: [
          instructions,
          if (marks.isNotEmpty) T("i18n.rec_priority"),
        ].join("\n").trim(),
        provider: provider,
        model: model,
        apiKey: apiKey,
        canceled: () => job.canceled,
        clientChanged: (client) => job.modelClient = client,
      );
      if (job.canceled) return;
      await _library.saveSummary(
        recording.id,
        QuickRecordingSummary(
          text,
          model,
          start,
          end,
          version: version,
          fingerprint: quickRecordingSummaryFingerprint(
            recording,
            start,
            end,
            version,
          ),
        ),
      );
    },
  );

  Future<void> correct({
    required String id,
    required List<QuickRecordingPart> parts,
    required ProviderConfig provider,
    required String model,
    required String apiKey,
  }) => _run(
    id,
    AppTaskKind.transcriptCorrection,
    version: RecordingTextVersion.corrected,
    failureKey: 'i18n.quick_correction_failed',
    modelErrorSettings: true,
    work: (job) => correctQuickRecording(
      parts: parts,
      provider: provider,
      model: model,
      apiKey: apiKey,
      canceled: () => job.canceled,
      clientChanged: (client) => job.modelClient = client,
      save: (batch) =>
          _library.saveEdition(id, RecordingTextVersion.corrected, batch),
      onProgress: job.activity.updateClips,
    ),
  );

  Future<void> cloudTranscribe({
    required String id,
    required List<QuickRecordingPart> parts,
    required VoiceProviderConfig voice,
    required String apiKey,
    VoiceClient Function(VoiceProviderConfig, String)? clientFactory,
  }) {
    final version = recordingCloudVersion(voice);
    return _run(
      id,
      AppTaskKind.cloudTranscription,
      version: version,
      label: () => F('i18n.quick_asr_task', [version.modelLabel]),
      failureKey: 'i18n.quick_cloud_failed',
      needsAudio: true,
      work: (job) => cloudTranscribeQuickRecording(
        parts: parts,
        voice: voice,
        apiKey: apiKey,
        loadPcm: (index) => _library.audioSamples(id, index),
        canceled: () => job.canceled,
        clientChanged: (client) => job.voiceClient = client,
        onProgress: job.activity.updateClips,
        save: (batch) => _library.saveEdition(id, version, batch),
        saveFailure: (index) =>
            _library.saveCloudFailure(id, index, version: version),
        clientFactory: clientFactory,
      ),
    );
  }

  Future<void> localTranscribe({
    required QuickRecording recording,
    required List<QuickRecordingPart> parts,
    required RecordingTextVersion version,
  }) => _run(
    recording.id,
    AppTaskKind.localTranscription,
    version: version,
    failureKey: version == RecordingTextVersion.qwen
        ? 'i18n.quick_qwen_failed'
        : 'i18n.transcription_failed_try_again',
    needsAudio: true,
    manualLocalAsr: version,
    label: () => F('i18n.quick_asr_task', [version.modelLabel]),
    work: (job) async {
      final id = recording.id;
      final model = version == RecordingTextVersion.qwen
          ? qwenVoiceId
          : senseVoiceId;
      final current = _library.byId(id) ?? recording;
      final indices = parts.map((part) => part.index).toSet();
      final eligible = current.parts
          .where(
            (part) =>
                indices.contains(part.index) &&
                part.hasAudio &&
                !part.isPureSilence,
          )
          .toList();
      if (eligible.isEmpty) {
        throw VoiceException(T('i18n.quick_cloud_no_audio'));
      }
      if (!current.hasSpeakerSegments) {
        await transcribeLocalQuickRecording(
          parts: eligible,
          transcribe: (index) =>
              _library.transcribeClip(id, index, model: model),
          canceled: () => job.canceled,
          onProgress: job.activity.updateClips,
          save: (batch) => _library.saveEdition(id, version, batch),
        );
        return;
      }
      var done = 0;
      job.activity.updateClips(done, eligible.length);
      for (final part in eligible) {
        if (job.canceled) return;
        final segments = current.speakerSegmentsForPart(part.index);
        if (segments.isEmpty) {
          final text = await _library.transcribeClip(
            id,
            part.index,
            model: model,
          );
          if (job.canceled) return;
          if (text == null) {
            throw const FormatException('Missing offline transcript');
          }
          await _library.saveEdition(id, version, {part.index: text});
        } else {
          final turns = await _library.transcribeClipSegments(
            id,
            part.index,
            segments: segments,
            model: model,
          );
          if (job.canceled) return;
          if (turns == null) {
            throw const FormatException('Missing speaker transcript');
          }
          await _library.saveSpeakerTurns(id, version, part.index, turns);
        }
        job.activity.updateClips(++done, eligible.length);
      }
    },
  );

  Future<void> _run(
    String id,
    AppTaskKind kind, {
    required Future<void> Function(_RecordingOperation) work,
    required String failureKey,
    RecordingTextVersion? version,
    String Function()? label,
    bool needsAudio = false,
    bool modelErrorSettings = false,
    RecordingTextVersion? manualLocalAsr,
  }) async {
    final recording = _library.byId(id);
    if (_running.containsKey(id) ||
        recording == null ||
        (needsAudio && !recording.hasAudio)) {
      return;
    }
    if (manualLocalAsr != null &&
        !_library.beginManualLocalAsr(id, manualLocalAsr)) {
      return;
    }
    final job = _RecordingOperation(needsAudio: needsAudio);
    job.activity = AppTasks.instance.start(
      kind,
      label: label,
      subjectLabel: recording.numberLabel,
      onCancel: () {
        job.cancel();
        notifyListeners();
      },
    );
    _running[id] = job;
    _results.remove(id);
    notifyListeners();
    RecordingJobResult? result;
    try {
      await work(job);
      if (version != null) result = RecordingJobResult(version: version);
    } on VoiceException catch (error) {
      result = RecordingJobResult(error: error.message);
    } on ApiException catch (error) {
      result = RecordingJobResult(
        error: error.message,
        showSettings: modelErrorSettings,
      );
    } on Exception {
      result = RecordingJobResult(error: T(failureKey));
    } finally {
      job.activity.finish();
      _running.remove(id);
      if (manualLocalAsr != null) {
        _library.endManualLocalAsr(id, manualLocalAsr);
      }
      if (!job.canceled && result != null && _library.byId(id) != null) {
        _results[id] = result;
      }
      notifyListeners();
    }
  }
}

class _RecordingOperation {
  _RecordingOperation({required this.needsAudio});

  final bool needsAudio;
  late final AppTask activity;
  bool canceled = false;
  ModelApiClient? modelClient;
  VoiceClient? voiceClient;

  void cancel() {
    canceled = true;
    modelClient?.cancel();
    voiceClient?.close();
  }
}
