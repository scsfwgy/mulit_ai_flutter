import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_asr.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_selection.dart';

import 'package:mulit_ai_flutter/recording/recording_notes.dart';
export 'package:mulit_ai_flutter/recording/recording_notes.dart';
export 'package:mulit_ai_flutter/recording/quick_recording_asr.dart';

enum RecordingSpeakerModel {
  senseVoice(senseVoiceId, 'i18n.sensevoice_local'),
  qwen(qwenVoiceId, 'i18n.qwen_local');

  const RecordingSpeakerModel(this.id, this.label);
  final String id;
  final String label;
}

class RecordingSpeakerTurn {
  const RecordingSpeakerTurn(this.startMs, this.speakers, this.text);

  final int startMs;
  final List<int> speakers;
  final String text;

  Map<String, Object?> toJson() => {
    'start': startMs,
    'speakers': speakers,
    'text': text,
  };

  static List<RecordingSpeakerTurn>? read(Object? value) {
    if (value is! List) return null;
    final turns = <RecordingSpeakerTurn>[];
    for (final item in value) {
      if (item
          case {
            'start': final int start,
            'speakers': final List<Object?> speakers,
            'text': final String text,
          }
          when start >= 0 &&
              speakers.isNotEmpty &&
              speakers.every((id) => id is int && id > 0) &&
              text.trim().isNotEmpty) {
        turns.add(RecordingSpeakerTurn(start, speakers.cast<int>(), text));
      } else {
        return null;
      }
    }
    return turns;
  }
}

class RecordingSpeakerSegment {
  const RecordingSpeakerSegment({
    required this.part,
    required this.startMs,
    required this.endMs,
    required this.globalStartMs,
    required this.speakers,
  });

  final int part;
  final int startMs;
  final int endMs;
  final int globalStartMs;
  final List<int> speakers;

  Map<String, Object?> toJson() => {
    'part': part,
    'start': startMs,
    'end': endMs,
    'globalStart': globalStartMs,
    'speakers': speakers,
  };

  static List<RecordingSpeakerSegment>? readList(Object? value) {
    if (value is! List) return null;
    final segments = <RecordingSpeakerSegment>[];
    for (final item in value) {
      if (item
          case {
            'part': final int part,
            'start': final int start,
            'end': final int end,
            'globalStart': final int globalStart,
            'speakers': final List<Object?> speakers,
          }
          when part >= 0 &&
              start >= 0 &&
              end > start &&
              globalStart >= 0 &&
              speakers.isNotEmpty &&
              speakers.every((id) => id is int && id > 0)) {
        segments.add(
          RecordingSpeakerSegment(
            part: part,
            startMs: start,
            endMs: end,
            globalStartMs: globalStart,
            speakers: speakers.cast<int>(),
          ),
        );
      } else {
        return null;
      }
    }
    return segments;
  }
}

String formatSpeakerLabel(List<int> speakers) =>
    speakers.map((id) => F('i18n.quick_speaker_number', [id])).join(' / ');

List<RecordingSpeakerTurn> mergeConsecutiveSpeakerTurns(
  List<RecordingSpeakerTurn> turns,
) {
  final merged = <RecordingSpeakerTurn>[];
  for (final turn in turns) {
    final text = turn.text.trim();
    if (text.isEmpty) continue;
    if (merged.isNotEmpty && listEquals(merged.last.speakers, turn.speakers)) {
      final previous = merged.last;
      merged[merged.length - 1] = RecordingSpeakerTurn(
        previous.startMs,
        previous.speakers,
        '${previous.text}\n$text',
      );
    } else {
      merged.add(RecordingSpeakerTurn(turn.startMs, turn.speakers, text));
    }
  }
  return merged;
}

String formatSpeakerTurnsText(List<RecordingSpeakerTurn> turns) => [
  for (final turn in mergeConsecutiveSpeakerTurns(turns))
    F('i18n.quick_speaker_line', [
      formatSpeakerLabel(turn.speakers),
      turn.text,
    ]),
].join('\n');

enum QuickRecordingPhase { recording, paused, interrupted, finished }

const minimumQuickRecordingDurationMs = 5000;

class RecordingActivity {
  const RecordingActivity(this.startMs, this.endMs, this.kind);

  final int startMs;
  final int endMs;
  final String kind;
}

class QuickRecordingPart {
  const QuickRecordingPart({
    required this.index,
    required this.offsetMs,
    required this.durationMs,
    required this.path,
    required this.transcript,
    this.audioBytes = 0,
    this.qwen,
    this.corrected,
    this.cloud,
    this.cloudFailed = false,
    this.cloudEditions = const {},
    this.activity,
    this.localSpeakers,
    this.qwenSpeakers,
    this.notes = const RecordingNotes(),
  });

  final int index;
  final int offsetMs;
  final int durationMs;
  final String path;
  // An empty string is a completed clip without speech.
  final String? transcript;
  final String? qwen;
  final String? corrected;
  final String? cloud;
  final bool cloudFailed;
  final Map<RecordingTextVersion, ({String? text, bool failed})> cloudEditions;
  final int audioBytes;
  final List<RecordingActivity>? activity;
  final List<RecordingSpeakerTurn>? localSpeakers;
  final List<RecordingSpeakerTurn>? qwenSpeakers;
  final RecordingNotes notes;

  List<RecordingSpeakerTurn> turns(RecordingTextVersion version) =>
      switch (version) {
        RecordingTextVersion.local => localSpeakers ?? const [],
        RecordingTextVersion.qwen => qwenSpeakers ?? const [],
        _ => const [],
      };

  String editKey(RecordingTextVersion version, int start, String raw) =>
      RecordingNotes.editKey(version.name, index, start, raw);

  String turnText(RecordingTextVersion version, RecordingSpeakerTurn turn) =>
      notes.edited(editKey(version, turn.startMs, turn.text), turn.text);

  String? text(RecordingTextVersion version, {bool useLocalFallback = true}) {
    final speech = turns(version);
    if (speech.isNotEmpty) {
      return [
        for (final turn in mergeConsecutiveSpeakerTurns([
          for (final t in speech)
            RecordingSpeakerTurn(t.startMs, t.speakers, turnText(version, t)),
        ]))
          F('i18n.quick_speaker_line', [
            notes.speakers(turn.speakers),
            turn.text,
          ]),
      ].join('\n');
    }
    final raw = original(version, useLocalFallback: useLocalFallback);
    return raw == null
        ? null
        : notes.edited(editKey(version, offsetMs, raw), raw);
  }

  bool get hasAudio => audioBytes > 0;
  int get endMs => offsetMs + durationMs;
  bool get isPureSilence =>
      activity != null &&
      activity!.isNotEmpty &&
      activity!.every((span) => span.kind == 'silence');
  bool get isAmbientOnly =>
      activity != null &&
      activity!.isNotEmpty &&
      !isPureSilence &&
      !activity!.any((span) => span.kind == 'speech');

  static final _nonText = RegExp(r'[^\p{L}\p{N}]', unicode: true);
  static final _isolatedLetter = RegExp(r'^[A-Za-z]$');

  String? get correctionSource {
    if (!isPureSilence && localSpeakers != null && localSpeakers!.isNotEmpty) {
      final speakerText = formatSpeakerTurnsText(localSpeakers!).trim();
      if (speakerText.isNotEmpty) return speakerText;
    }
    final source = transcript?.trim();
    if (source == null || source.isEmpty || isPureSilence) return null;
    final text = source.replaceAll(_nonText, '');
    if (text.isEmpty || (isAmbientOnly && _isolatedLetter.hasMatch(text))) {
      return null;
    }
    return source;
  }

  int get nonSilenceMs {
    final spans = activity;
    if (spans == null) return durationMs;
    return spans.fold(
      0,
      (total, span) =>
          span.kind == 'silence' ? total : total + (span.endMs - span.startMs),
    );
  }

  String? original(
    RecordingTextVersion version, {
    bool useLocalFallback = true,
  }) => switch (version) {
    RecordingTextVersion.local =>
      (localSpeakers != null && localSpeakers!.isNotEmpty)
          ? formatSpeakerTurnsText(localSpeakers!)
          : transcript,
    RecordingTextVersion.qwen =>
      (qwenSpeakers != null && qwenSpeakers!.isNotEmpty)
          ? formatSpeakerTurnsText(qwenSpeakers!)
          : qwen,
    RecordingTextVersion.corrected =>
      corrected ??
          (useLocalFallback
              ? text(RecordingTextVersion.local, useLocalFallback: false)
              : null),
    RecordingTextVersion.cloud => cloud,
    _ => cloudEditions[version]?.text,
  };

  bool failedFor(RecordingTextVersion version) =>
      version == RecordingTextVersion.cloud
      ? cloudFailed
      : cloudEditions[version]?.failed ?? false;

  bool hasText(RecordingTextVersion version) =>
      text(version, useLocalFallback: false)?.trim().isNotEmpty ?? false;

  String? textForSummary(RecordingTextVersion version) {
    final corrected = text(
      RecordingTextVersion.corrected,
      useLocalFallback: false,
    );
    final localText = text(RecordingTextVersion.local, useLocalFallback: false);
    final qwenText = text(RecordingTextVersion.qwen, useLocalFallback: false);
    return switch (version) {
      RecordingTextVersion.local => localText,
      RecordingTextVersion.qwen =>
        (qwenText?.isNotEmpty == true)
            ? qwenText
            : ((corrected?.isNotEmpty == true) ? corrected : localText),
      RecordingTextVersion.corrected =>
        (corrected?.isNotEmpty == true) ? corrected : localText,
      _ =>
        (text(version)?.isNotEmpty == true)
            ? text(version)
            : (corrected?.isNotEmpty == true)
            ? corrected
            : (qwenText?.isNotEmpty == true)
            ? qwenText
            : localText,
    };
  }

  QuickRecordingPart withAnalysis(
    String? text,
    List<RecordingActivity> spans,
  ) => QuickRecordingPart(
    notes: notes,
    index: index,
    offsetMs: offsetMs,
    durationMs: durationMs,
    path: path,
    transcript: text ?? transcript,
    qwen: qwen,
    corrected: corrected,
    cloud: cloud,
    cloudFailed: cloudFailed,
    cloudEditions: cloudEditions,
    audioBytes: audioBytes,
    activity: spans,
    localSpeakers: localSpeakers,
    qwenSpeakers: qwenSpeakers,
  );

  QuickRecordingPart withSpeakerTurns({
    List<RecordingSpeakerTurn>? localSpeakers,
    List<RecordingSpeakerTurn>? qwenSpeakers,
    String? qwen,
  }) => QuickRecordingPart(
    notes: notes,
    index: index,
    offsetMs: offsetMs,
    durationMs: durationMs,
    path: path,
    transcript: transcript,
    qwen: qwen ?? this.qwen,
    corrected: corrected,
    cloud: cloud,
    cloudFailed: cloudFailed,
    cloudEditions: cloudEditions,
    audioBytes: audioBytes,
    activity: activity,
    localSpeakers: localSpeakers ?? this.localSpeakers,
    qwenSpeakers: qwenSpeakers ?? this.qwenSpeakers,
  );
}

class QuickRecording {
  const QuickRecording({
    required this.id,
    required this.createdAt,
    required this.phase,
    required this.expectedCount,
    required this.parts,
    this.number,
    this.fromPhone = false,
    this.notes = const RecordingNotes(),
    this.resumeMs = 0,
    this.automaticAsr = RecordingTextVersion.local,
    this.asrOverride,
    this.summary,
    this.speakerSegments,
  });

  final String id;
  final DateTime createdAt;
  final QuickRecordingPhase phase;
  final int expectedCount;
  final List<QuickRecordingPart> parts;
  final int? number;
  final bool fromPhone;
  final RecordingNotes notes;
  final int resumeMs;

  String get preview {
    final versions = {preferredAsr, ...transcriptVersions};
    for (final part in parts) {
      for (final v in versions) {
        final line = part.text(v, useLocalFallback: false)?.trim();
        if (line != null && line.isNotEmpty) {
          return line.replaceAll(RegExp(r'\s+'), ' ');
        }
      }
    }
    return '';
  }

  String get displayTitle {
    if (notes.title != null) return notes.title!;
    final headline = summary?.text
        .replaceAll(RegExp(r'[#*_>]'), '')
        .trim()
        .split('\n')
        .first;
    final line = headline?.isNotEmpty == true
        ? headline!
        : preview.split(RegExp(r'[。！？.!?]')).first;
    return String.fromCharCodes(line.runes.take(48));
  }

  bool matches(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty ||
        displayTitle.toLowerCase().contains(q) ||
        (summary?.text.toLowerCase().contains(q) ?? false) ||
        notes.marks.values.any((m) => m.toLowerCase().contains(q))) {
      return true;
    }
    final versions = transcriptVersions;
    return parts.any(
      (p) => versions.any(
        (v) =>
            p.text(v, useLocalFallback: false)?.toLowerCase().contains(q) ??
            false,
      ),
    );
  }

  final RecordingTextVersion automaticAsr;
  final RecordingTextVersion? asrOverride;
  final QuickRecordingSummary? summary;
  final List<RecordingSpeakerSegment>? speakerSegments;

  String? get numberLabel => number == null ? null : '#$number';
  RecordingTextVersion get preferredAsr => asrOverride ?? automaticAsr;
  int get durationMs => parts.fold(0, (total, part) => total + part.durationMs);
  int get timelineMs => parts.isEmpty ? 0 : parts.last.endMs;
  int get audioBytes => parts.fold(0, (total, part) => total + part.audioBytes);
  bool get hasAudio => audioBytes > 0;
  bool get hasSpeakerSegments => speakerSegments != null;
  bool get hasLocalSpeakers =>
      parts.any((part) => part.localSpeakers?.isNotEmpty == true);
  bool get hasQwenSpeakers =>
      parts.any((part) => part.qwenSpeakers?.isNotEmpty == true);
  bool get hasQwen =>
      hasQwenSpeakers || parts.any((part) => part.qwen?.isNotEmpty == true);
  bool get hasCorrected =>
      parts.any((part) => part.corrected?.isNotEmpty == true);
  bool get hasCloud => parts.any((part) => part.cloud?.isNotEmpty == true);
  List<RecordingTextVersion> get transcriptVersions => [
    if (automaticAsr == RecordingTextVersion.local ||
        parts.any(
          (part) => part.transcript != null || part.localSpeakers != null,
        ))
      RecordingTextVersion.local,
    if (automaticAsr == RecordingTextVersion.qwen || hasQwen)
      RecordingTextVersion.qwen,
    if (hasCorrected) RecordingTextVersion.corrected,
    if (hasCloud || parts.any((part) => part.cloudFailed))
      RecordingTextVersion.cloud,
    ...{for (final part in parts) ...part.cloudEditions.keys},
  ];
  int get transcribedCount =>
      parts.where((part) => part.transcript != null).length;
  int get untranscribedCount =>
      parts.where((part) => part.transcript == null).length;
  bool get waitingForWatch => parts.length < expectedCount;
  bool get canDeleteAudio =>
      hasAudio && phase == QuickRecordingPhase.finished && !waitingForWatch;
  bool get canTranscribeSpeakers =>
      canDeleteAudio &&
      parts.isNotEmpty &&
      missingIndices.isEmpty &&
      parts.every((part) => part.hasAudio);

  List<RecordingSpeakerSegment> speakerSegmentsForPart(int index) {
    final segments = speakerSegments;
    if (segments == null) return const [];
    return [
      for (final segment in segments)
        if (segment.part == index) segment,
    ];
  }

  int get speakerPartTotal => parts
      .where((part) => speakerSegmentsForPart(part.index).isNotEmpty)
      .length;

  bool get speakerUsesQwen =>
      automaticAsr == RecordingTextVersion.qwen ||
      (automaticAsr.isCloudModel && untranscribedCount != 0);

  bool hasSpeakerTurnsFor(QuickRecordingPart part) =>
      (speakerUsesQwen ? part.qwenSpeakers : part.localSpeakers) != null;

  int get speakerLocalDoneCount => parts
      .where(
        (part) =>
            speakerSegmentsForPart(part.index).isNotEmpty &&
            hasSpeakerTurnsFor(part),
      )
      .length;

  int get speakerCount {
    final ids = <int>{};
    if (speakerSegments != null) {
      for (final segment in speakerSegments!) {
        ids.addAll(segment.speakers);
      }
    }
    if (ids.isEmpty) {
      for (final part in parts) {
        for (final turn
            in part.localSpeakers ?? const <RecordingSpeakerTurn>[]) {
          ids.addAll(turn.speakers);
        }
        for (final turn
            in part.qwenSpeakers ?? const <RecordingSpeakerTurn>[]) {
          ids.addAll(turn.speakers);
        }
      }
    }
    return ids.length;
  }

  bool get needsSpeakerLocalWork =>
      canTranscribeSpeakers &&
      (speakerUsesQwen
          ? parts.every(
              (part) => part.qwen != null || part.qwenSpeakers != null,
            )
          : untranscribedCount == 0) &&
      (!hasSpeakerSegments ||
          parts.any(
            (part) =>
                part.hasAudio &&
                speakerSegmentsForPart(part.index).isNotEmpty &&
                !hasSpeakerTurnsFor(part),
          ));

  List<int> get missingIndices {
    final present = parts.map((part) => part.index).toSet();
    return [
      for (var i = 0; i < expectedCount; i++)
        if (!present.contains(i)) i,
    ];
  }

  QuickRecording _withNumber(int number) => QuickRecording(
    id: id,
    createdAt: createdAt,
    phase: phase,
    expectedCount: expectedCount,
    parts: parts,
    number: number,
    fromPhone: fromPhone,
    notes: notes,
    resumeMs: resumeMs,
    automaticAsr: automaticAsr,
    asrOverride: asrOverride,
    summary: summary,
    speakerSegments: speakerSegments,
  );

  QuickRecording _withAsrOverride(RecordingTextVersion? choice) =>
      QuickRecording(
        id: id,
        createdAt: createdAt,
        phase: phase,
        expectedCount: expectedCount,
        parts: parts,
        number: number,
        fromPhone: fromPhone,
        notes: notes,
        resumeMs: resumeMs,
        automaticAsr: automaticAsr,
        asrOverride: choice,
        summary: summary,
        speakerSegments: speakerSegments,
      );

  QuickRecording withAnalysis(
    int index,
    String? text,
    List<RecordingActivity> spans,
  ) => QuickRecording(
    id: id,
    createdAt: createdAt,
    phase: phase,
    expectedCount: expectedCount,
    number: number,
    fromPhone: fromPhone,
    notes: notes,
    resumeMs: resumeMs,
    automaticAsr: automaticAsr,
    asrOverride: asrOverride,
    summary: summary,
    speakerSegments: speakerSegments,
    parts: [
      for (final part in parts)
        part.index == index ? part.withAnalysis(text, spans) : part,
    ],
  );

  QuickRecording withSpeakerSegments(List<RecordingSpeakerSegment> segments) =>
      QuickRecording(
        id: id,
        createdAt: createdAt,
        phase: phase,
        expectedCount: expectedCount,
        number: number,
        fromPhone: fromPhone,
        notes: notes,
        resumeMs: resumeMs,
        automaticAsr: automaticAsr,
        asrOverride: asrOverride,
        summary: summary,
        speakerSegments: segments,
        parts: parts,
      );

  QuickRecording withPartSpeakerTurns(
    int index, {
    List<RecordingSpeakerTurn>? localSpeakers,
    List<RecordingSpeakerTurn>? qwenSpeakers,
    String? qwen,
  }) => QuickRecording(
    id: id,
    createdAt: createdAt,
    phase: phase,
    expectedCount: expectedCount,
    number: number,
    fromPhone: fromPhone,
    notes: notes,
    resumeMs: resumeMs,
    automaticAsr: automaticAsr,
    asrOverride: asrOverride,
    summary: summary,
    speakerSegments: speakerSegments,
    parts: [
      for (final part in parts)
        part.index == index
            ? part.withSpeakerTurns(
                localSpeakers: localSpeakers,
                qwenSpeakers: qwenSpeakers,
                qwen: qwen,
              )
            : part,
    ],
  );
}

class QuickRecordingSummary {
  const QuickRecordingSummary(
    this.text,
    this.model,
    this.startMs,
    this.endMs, {
    this.version = RecordingTextVersion.corrected,
    this.fingerprint,
  });

  final String text;
  final String model;
  final int startMs;
  final int endMs;
  final RecordingTextVersion version;
  final String? fingerprint;

  static QuickRecordingSummary? fromJson(Map<String, Object?>? value) {
    if (value case {
      'text': final String text,
      'model': final String model,
      'startMs': final int start,
      'endMs': final int end,
    }) {
      return QuickRecordingSummary(
        text,
        model,
        start,
        end,
        version:
            RecordingTextVersion.fromJson(value['version']) ??
            RecordingTextVersion.corrected,
        fingerprint: value['fingerprint'] as String?,
      );
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'text': text,
    'model': model,
    'startMs': startMs,
    'endMs': endMs,
    'version': version.toJson(),
    'fingerprint': fingerprint,
  };
}

class QuickRecordingLibrary extends ChangeNotifier {
  QuickRecordingLibrary([this._root]);

  static final shared = QuickRecordingLibrary().._observeAppLifecycle();

  static const channel = MethodChannel('between_models/quick_recordings');
  static const _numberFileName = 'recording-number';
  static final _cloudEditionFile = RegExp(
    r'^asr-(\d+)-(cloud-[a-f0-9]{64})\.json$',
  );
  static final _idPattern = RegExp(
    r'^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$',
  );
  Directory? _root;
  AppLifecycleListener? _lifecycle;
  List<QuickRecording> recordings = const [];
  bool loading = true;
  bool loadFailed = false;
  bool _disposed = false;
  bool _foreground = true;
  bool _opened = false;
  bool _refreshing = false;
  bool _needsRefresh = false;
  bool _autoSpeakers = true;
  final _manualLocalAsr = <(String, RecordingTextVersion)>{};
  List<RecordingAsrDefault> _asrDefaults = const [];
  bool? _speakerModelsReady;
  bool _checkingSpeakerModels = false;
  (String, int)? transcribing;
  String? diarizingId;
  (String, int)? speakerTranscribing;
  final _failed = <(String, int)>{};
  final _waveforms = <(String, int, int), Uint8List>{};
  final _speakerFailed = <String>{};
  final _manualSpeakerIds = <String>{};
  AppTask? _queueTask;
  String? _queueRecordingId;

  QuickRecording? byId(String id) =>
      recordings.where((recording) => recording.id == id).firstOrNull;

  void setAsrDefaults(List<RecordingAsrDefault> defaults) {
    _asrDefaults = List.of(defaults)
      ..sort((a, b) => a.sinceMs.compareTo(b.sinceMs));
  }

  bool isAutomaticTranscribing(String id, RecordingTextVersion version) =>
      (transcribing?.$1 == id && byId(id)?.automaticAsr == version) ||
      (speakerTranscribing?.$1 == id &&
          (byId(id)?.speakerUsesQwen == true
                  ? RecordingTextVersion.qwen
                  : RecordingTextVersion.local) ==
              version);

  bool beginManualLocalAsr(String id, RecordingTextVersion version) =>
      !isAutomaticTranscribing(id, version) &&
      _manualLocalAsr.add((id, version));

  void endManualLocalAsr(String id, RecordingTextVersion version) {
    _manualLocalAsr.remove((id, version));
    if (_opened) _transcribeNext();
  }

  Future<void> setRecordingAsr(String id, RecordingTextVersion? choice) async {
    if (choice != null && !choice.isAsrModel) return;
    if (await _save(
      id,
      'asr-choice.json',
      jsonEncode({'model': choice?.toJson()}),
    )) {
      recordings = [
        for (final recording in recordings)
          recording.id == id ? recording._withAsrOverride(choice) : recording,
      ];
      if (_refreshing) _needsRefresh = true;
      if (!_disposed) notifyListeners();
    }
  }

  bool needsRetry(String id) => _failed.any((part) => part.$1 == id);
  bool needsSpeakerRetry(String id) => _speakerFailed.contains(id);

  void setAutoSpeakers(bool enabled) {
    if (_autoSpeakers == enabled) return;
    _autoSpeakers = enabled;
    if (enabled) _transcribeNext();
  }

  void refreshSpeakerAvailability() {
    _speakerModelsReady = null;
    _transcribeNext();
  }

  void retrySpeakers(String id) {
    _speakerFailed.remove(id);
    _speakerModelsReady = null;
    _manualSpeakerIds.add(id);
    _transcribeNext();
  }

  void identifySpeakersNow(String id) {
    _speakerFailed.remove(id);
    _speakerModelsReady = true;
    _manualSpeakerIds.add(id);
    _transcribeNext();
  }

  void open() {
    if (_opened || _disposed) return;
    _opened = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') await refresh();
    });
    unawaited(refresh());
  }

  void _observeAppLifecycle() {
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) => setForeground(
        state == AppLifecycleState.resumed ||
            (isDesktopApp && state == AppLifecycleState.inactive),
      ),
    );
  }

  void setForeground(bool value) {
    _foreground = value;
    if (value) {
      _speakerModelsReady = null;
      unawaited(refresh());
    }
  }

  Future<Directory> resolveRoot() async => _root ??= Directory(
    p.join((await getApplicationSupportDirectory()).path, 'quick_recordings'),
  );

  Future<Directory> _resolveRoot() => resolveRoot();

  Future<void> refresh() async {
    _needsRefresh = true;
    if (_refreshing || _disposed) return;
    _refreshing = true;
    try {
      while (_needsRefresh && !_disposed) {
        _needsRefresh = false;
        try {
          final root = await _resolveRoot();
          final loaded = <QuickRecording>[];
          if (await root.exists()) {
            await for (final entry in root.list(followLinks: false)) {
              if (entry is! Directory ||
                  !_idPattern.hasMatch(p.basename(entry.path))) {
                continue;
              }
              final item = await _load(entry);
              if (item != null) loaded.add(item);
            }
          }
          loaded.sort((a, b) {
            final time = a.createdAt.compareTo(b.createdAt);
            return time == 0 ? a.id.compareTo(b.id) : time;
          });
          await _assignRecordingNumbers(root, loaded);
          recordings = loaded.reversed.toList();
          final activeIds = {for (final item in recordings) item.id};
          _waveforms.removeWhere((key, _) => !activeIds.contains(key.$1));
          _positions.removeWhere((id, _) => !activeIds.contains(id));
          loadFailed = false;
        } on FileSystemException {
          loadFailed = true;
        }
        loading = false;
        if (!_disposed) notifyListeners();
      }
    } finally {
      _refreshing = false;
    }
    if (_opened) _transcribeNext();
  }

  Future<void> _assignRecordingNumbers(
    Directory root,
    List<QuickRecording> loaded,
  ) async {
    final unnumbered = [
      for (final (index, recording) in loaded.indexed)
        if (recording.number == null &&
            recording.durationMs >= minimumQuickRecordingDurationMs)
          index,
    ];
    if (unnumbered.isEmpty) return;

    try {
      final sequence = File(p.join(root.path, 'recording-number-sequence'));
      final last = await sequence.exists() ? await _readNumber(sequence) : 0;
      if (last == null) return;
      var number = last;
      for (final recording in loaded) {
        final assigned = recording.number;
        if (assigned != null && assigned > number) number = assigned;
      }
      // Reserve the range before assigning individual numbers so a restart cannot reuse them.
      await _writeTextAtomically(
        sequence.path,
        '${number + unnumbered.length}',
      );
      for (final index in unnumbered) {
        final recording = loaded[index];
        number++;
        if (await _save(recording.id, _numberFileName, '$number')) {
          loaded[index] = recording._withNumber(number);
        }
      }
    } on FileSystemException catch (error) {
      debugPrint('Could not number recordings: $error');
    }
  }

  static Future<int?> _readNumber(File file) async {
    final text = await _readText(file);
    final number = text == null ? null : int.tryParse(text);
    return number != null && number > 0 ? number : null;
  }

  Future<QuickRecording?> _load(Directory folder) async {
    final id = p.basename(folder.path);
    final state = await _readJson(File(p.join(folder.path, 'state.json')));
    int? createdAt = state?['createdAt'] is int
        ? state!['createdAt'] as int
        : null;
    final phase = switch (state?['phase']) {
      'paused' => QuickRecordingPhase.paused,
      'finished' => QuickRecordingPhase.finished,
      'interrupted' => QuickRecordingPhase.interrupted,
      _ => QuickRecordingPhase.recording,
    };
    final parts = <QuickRecordingPart>[];
    final audioRemoved = await File(p.join(folder.path, 'audio-removed'))
        .exists();
    final files = await folder
        .list(followLinks: false)
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
    final notes = RecordingNotes.read(
      files.any((f) => p.basename(f.path) == 'notes.json')
          ? await _readJson(File(p.join(folder.path, 'notes.json')))
          : null,
    );
    final cloudEditions = await _readCloudEditions(files);
    for (final entry in files) {
      if (!p.basename(entry.path).startsWith('part-') ||
          p.extension(entry.path) != '.json') {
        continue;
      }
      final value = await _readJson(entry);
      if (value
          case {
            'id': final String partId,
            'index': final int index,
            'createdAt': final int creation,
            'startedAt': final int start,
            'durationMs': final int duration,
          }
          when partId == id && index >= 0 && duration > 0) {
        final audio = File(p.join(folder.path, 'part-$index.m4a'));
        final bytes = audioRemoved || !await audio.exists()
            ? 0
            : await audio.length();
        final activity = await _readJson(
          File(p.join(folder.path, 'activity-$index.json')),
        );
        final localSpeakersJson = await _readJson(
          File(p.join(folder.path, 'local-speakers-$index.json')),
        );
        final qwenSpeakersJson = await _readJson(
          File(p.join(folder.path, 'qwen-speakers-$index.json')),
        );
        createdAt ??= creation;
        parts.add(
          QuickRecordingPart(
            notes: notes,
            index: index,
            offsetMs: (start - creation).clamp(0, 1 << 52),
            durationMs: duration,
            path: audio.path,
            transcript: await _readText(
              File(p.join(folder.path, 'text-$index.txt')),
            ),
            qwen: await _readText(File(p.join(folder.path, 'qwen-$index.txt'))),
            corrected: await _readText(
              File(p.join(folder.path, 'corrected-$index.txt')),
            ),
            cloud: await _readText(
              File(p.join(folder.path, 'cloud-$index.txt')),
            ),
            cloudFailed: await File(p.join(folder.path, 'cloud-failure-$index'))
                .exists(),
            cloudEditions: cloudEditions[index] ?? const {},
            audioBytes: bytes,
            activity: _spans(activity?['spans']),
            localSpeakers: RecordingSpeakerTurn.read(
              localSpeakersJson?['turns'],
            ),
            qwenSpeakers: RecordingSpeakerTurn.read(qwenSpeakersJson?['turns']),
          ),
        );
      }
    }
    if (createdAt == null || createdAt <= 0 || createdAt > 8640000000000000) {
      return null;
    }
    parts.sort((a, b) => a.index.compareTo(b.index));
    final expected = state?['partCount'];
    final minimum = parts.isEmpty ? 0 : parts.last.index + 1;
    final recordedMs = state?['recordedMs'];
    // Watch status can arrive before its audio.
    if (phase == QuickRecordingPhase.finished &&
        (state?['id'] == null || state?['id'] == id) &&
        expected is int &&
        expected == parts.length &&
        (recordedMs == null ||
            (recordedMs is int &&
                recordedMs >= 0 &&
                recordedMs < minimumQuickRecordingDurationMs)) &&
        parts.asMap().entries.every(
          (entry) => entry.key == entry.value.index,
        ) &&
        parts.fold(0, (total, part) => total + part.durationMs) <
            minimumQuickRecordingDurationMs) {
      try {
        await _deleteRecording(id);
        return null;
      } on PlatformException {
        // Retain the entry and retry on the next refresh if storage is unavailable.
      } on MissingPluginException {
        // This platform does not provide native recording storage.
      }
    }
    final segmentsJson = await _readJson(
      File(p.join(folder.path, 'speaker-segments.json')),
    );
    final choice = await _readJson(
      File(p.join(folder.path, 'asr-choice.json')),
    );
    final asrOverride = RecordingTextVersion.fromJson(choice?['model']);
    final automaticAsr =
        _asrDefaults.reversed
            .where((entry) => entry.sinceMs <= createdAt!)
            .firstOrNull
            ?.model ??
        RecordingTextVersion.local;
    return QuickRecording(
      id: id,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      phase: phase,
      expectedCount: expected is int && expected > minimum ? expected : minimum,
      parts: parts,
      fromPhone: state?['source'] == 'phone',
      notes: notes,
      resumeMs: !files.any((f) => p.basename(f.path) == 'position.txt')
          ? 0
          : int.tryParse(
                  await _readText(File(p.join(folder.path, 'position.txt'))) ??
                      '',
                ) ??
                0,
      number: await _readNumber(File(p.join(folder.path, _numberFileName))),
      automaticAsr: automaticAsr,
      asrOverride: asrOverride?.isAsrModel == true ? asrOverride : null,
      summary: QuickRecordingSummary.fromJson(
        await _readJson(File(p.join(folder.path, 'summary.json'))),
      ),
      speakerSegments: RecordingSpeakerSegment.readList(
        segmentsJson?['segments'],
      ),
    );
  }

  Future<Map<int, Map<RecordingTextVersion, ({String? text, bool failed})>>>
  _readCloudEditions(List<File> files) async {
    final editions =
        <int, Map<RecordingTextVersion, ({String? text, bool failed})>>{};
    for (final file in files) {
      final match = _cloudEditionFile.firstMatch(p.basename(file.path));
      if (match == null) continue;
      final index = int.tryParse(match[1]!);
      if (index == null) continue;
      final value = await _readJson(file);
      final version = RecordingTextVersion.fromJson(value?['model']);
      if (version == null || version.name != match[2]) continue;
      final text = value?['text'];
      final failed = value?['failed'] == true;
      if (text is! String && !failed) continue;
      (editions[index] ??= {})[version] = (
        text: text is String ? text : null,
        failed: failed,
      );
    }
    return editions;
  }

  static List<RecordingActivity>? _spans(Object? raw) {
    if (raw is! List) return null;
    return [
      for (final item in raw)
        if (item case {
          'start': final int start,
          'end': final int end,
          'kind': final String kind,
        })
          if (start >= 0 && end > start && end <= 40000)
            RecordingActivity(start, end, kind),
    ];
  }

  static Future<String?> _readText(File file) async {
    try {
      return await file.readAsString();
    } on FileSystemException {
      return null;
    }
  }

  static Future<Map<String, Object?>?> _readJson(File file) async {
    try {
      final text = await _readText(file);
      if (text == null) return null;
      final json = jsonDecode(text);
      return json is Map<String, Object?> ? json : null;
    } on FormatException {
      return null;
    }
  }

  void _transcribeNext() {
    if (_disposed ||
        !_foreground ||
        _refreshing ||
        transcribing != null ||
        diarizingId != null ||
        speakerTranscribing != null ||
        loadFailed) {
      return;
    }
    for (final recording in recordings) {
      if (recording.durationMs < minimumQuickRecordingDurationMs) continue;
      final version = recording.automaticAsr;
      final automaticText =
          !version.isCloudModel &&
          !_manualLocalAsr.contains((recording.id, version));
      final audio = recording.parts.where((part) => part.hasAudio);
      for (final part in audio) {
        final key = (recording.id, part.index);
        final missing = automaticText && part.text(version) == null;
        final qwen =
            missing &&
            version == RecordingTextVersion.qwen &&
            part.activity != null;
        final senseVoice = missing && version == RecordingTextVersion.local;
        if ((qwen || senseVoice || part.activity == null) &&
            !_failed.contains(key)) {
          transcribing = key;
          final needsText = qwen || senseVoice;
          final task = _reportQueueTask(
            recording,
            needsText
                ? AppTaskKind.localTranscription
                : AppTaskKind.audioAnalysis,
            label: needsText
                ? () =>
                      '${T(AppTaskKind.localTranscription.labelKey)} · ${version.modelLabel}'
                : null,
          );
          task.updateClips(
            audio
                .where(
                  (part) =>
                      part.activity != null &&
                      (!needsText || part.text(version) != null),
                )
                .length,
            audio.length,
          );
          notifyListeners();
          unawaited(
            qwen
                ? _runQwen(key, part.isPureSilence)
                : _transcribe(key, needsText: senseVoice),
          );
          return;
        }
      }
    }
    if (!supportsSenseVoice) return;
    _manualSpeakerIds.removeWhere(
      (id) => byId(id)?.needsSpeakerLocalWork != true,
    );
    for (final recording in recordings) {
      final version = recording.speakerUsesQwen
          ? RecordingTextVersion.qwen
          : RecordingTextVersion.local;
      if (!recording.needsSpeakerLocalWork ||
          _speakerFailed.contains(recording.id) ||
          _manualLocalAsr.contains((recording.id, version))) {
        continue;
      }
      final manual = _manualSpeakerIds.contains(recording.id);
      if (!_autoSpeakers && !manual) continue;
      if (_speakerModelsReady == false && !manual) return;
      if (_speakerModelsReady != true) {
        if (!_checkingSpeakerModels) {
          unawaited(_checkSpeakerModels());
        }
        return;
      }
      if (!recording.hasSpeakerSegments) {
        diarizingId = recording.id;
        _reportQueueTask(recording, AppTaskKind.speakerRecognition);
        notifyListeners();
        unawaited(_runDiarize(recording.id));
        return;
      }
      for (final part in recording.parts) {
        final segments = recording.speakerSegmentsForPart(part.index);
        if (part.hasAudio &&
            segments.isNotEmpty &&
            !recording.hasSpeakerTurnsFor(part)) {
          speakerTranscribing = (recording.id, part.index);
          _reportQueueTask(
            recording,
            AppTaskKind.speakerRecognition,
          ).updateClips(
            recording.speakerLocalDoneCount,
            recording.speakerPartTotal,
          );
          notifyListeners();
          unawaited(
            _runSpeakerLocalPart(recording.id, part.index, segments, version),
          );
          return;
        }
      }
    }
  }

  AppTask _reportQueueTask(
    QuickRecording recording,
    AppTaskKind kind, {
    String Function()? label,
  }) {
    final current = _queueTask;
    if (_queueRecordingId == recording.id && current?.kind == kind) {
      return current!;
    }
    current?.finish();
    _queueRecordingId = recording.id;
    return _queueTask = AppTasks.instance.start(
      kind,
      label: label,
      subjectLabel: recording.numberLabel,
    );
  }

  void _continueQueue() {
    if (_disposed) return;
    notifyListeners();
    _transcribeNext();
    if (transcribing == null &&
        diarizingId == null &&
        speakerTranscribing == null) {
      _queueTask?.finish();
      _queueTask = null;
      _queueRecordingId = null;
    }
  }

  Future<void> _checkSpeakerModels() async {
    _checkingSpeakerModels = true;
    try {
      final statuses = await SystemVoice.offlineModelStatuses();
      _speakerModelsReady =
          statuses[OfflineModelPack.speakers]?.installed == true;
    } catch (_) {
      _speakerModelsReady = false;
    } finally {
      _checkingSpeakerModels = false;
    }
    if (_speakerModelsReady != true) {
      _manualSpeakerIds.clear();
    }
    if (!_disposed) {
      notifyListeners();
      _transcribeNext();
    }
  }

  Future<void> _runDiarize(String id) async {
    try {
      final segments = await ensureSpeakerSegments(id);
      if (segments == null) {
        _manualSpeakerIds.remove(id);
      }
    } on Exception {
      _speakerFailed.add(id);
      _manualSpeakerIds.remove(id);
    } finally {
      diarizingId = null;
      _continueQueue();
    }
  }

  Future<void> _runSpeakerLocalPart(
    String id,
    int index,
    List<RecordingSpeakerSegment> segments,
    RecordingTextVersion version,
  ) async {
    try {
      final turns = await transcribeClipSegments(
        id,
        index,
        segments: segments,
        model: version == RecordingTextVersion.qwen
            ? qwenVoiceId
            : senseVoiceId,
      );
      if (turns == null) {
        _speakerFailed.add(id);
        _manualSpeakerIds.remove(id);
        return;
      }
      if (version == RecordingTextVersion.qwen) {
        await saveSpeakerTurns(id, version, index, turns);
        return;
      }
      final saved = await _save(
        id,
        'local-speakers-$index.json',
        jsonEncode({
          'turns': [for (final turn in turns) turn.toJson()],
        }),
      );
      if (!saved) return;
      recordings = [
        for (final recording in recordings)
          recording.id == id
              ? recording.withPartSpeakerTurns(index, localSpeakers: turns)
              : recording,
      ];
      if (_refreshing) _needsRefresh = true;
    } on Exception {
      _speakerFailed.add(id);
      _manualSpeakerIds.remove(id);
    } finally {
      speakerTranscribing = null;
      _continueQueue();
    }
  }

  Future<void> _runQwen((String, int) key, bool silent) async {
    try {
      final text = silent
          ? ''
          : await transcribeClip(key.$1, key.$2, model: qwenVoiceId);
      if (text == null) {
        throw const FormatException('Missing offline transcript');
      }
      await saveEdition(key.$1, RecordingTextVersion.qwen, {
        key.$2: text.trim(),
      });
    } on Exception {
      _failed.add(key);
    } finally {
      transcribing = null;
      _continueQueue();
    }
  }

  Future<void> _transcribe((String, int) key, {required bool needsText}) async {
    try {
      final answer = await channel.invokeMapMethod<String, Object?>('analyze', {
        'id': key.$1,
        'index': key.$2,
        'transcribe': needsText,
      });
      final spans = _spans(answer?['spans']);
      if (spans == null) throw const FormatException('missing activity');
      final transcript = needsText
          ? ((answer?['text'] as String?) ?? '').trim()
          : null;
      if (transcript != null &&
          !await _save(key.$1, 'text-${key.$2}.txt', transcript)) {
        return;
      }
      final saved = await _save(
        key.$1,
        'activity-${key.$2}.json',
        jsonEncode({'spans': answer!['spans']}),
      );
      if (!saved) return;
      recordings = [
        for (final recording in recordings)
          recording.id == key.$1
              ? recording.withAnalysis(key.$2, transcript, spans)
              : recording,
      ];
      if (_refreshing) _needsRefresh = true;
    } on Exception {
      _failed.add(key);
    } finally {
      transcribing = null;
      _continueQueue();
    }
  }

  void retry(String id) {
    _failed.removeWhere((part) => part.$1 == id);
    _transcribeNext();
  }

  Future<void> delete(String id) async {
    await _deleteRecording(id);
    await refresh();
  }

  Future<void> _deleteRecording(String id) async {
    await channel.invokeMethod<void>('delete', {'id': id});
    _failed.removeWhere((part) => part.$1 == id);
    _speakerFailed.remove(id);
    _manualSpeakerIds.remove(id);
    _waveforms.removeWhere((key, _) => key.$1 == id);
  }

  Future<void> deleteAudio(String id) async {
    await channel.invokeMethod<void>('deleteAudio', {'id': id});
    _waveforms.removeWhere((key, _) => key.$1 == id);
    final root = _root;
    if (root != null && _idPattern.hasMatch(id)) {
      try {
        final folder = Directory(p.join(root.path, id));
        if (folder.existsSync()) {
          for (final entry in folder.listSync(followLinks: false)) {
            if (entry is File &&
                p.basename(entry.path).startsWith('waveform-') &&
                p.extension(entry.path) == '.json') {
              entry.deleteSync();
            }
          }
        }
      } on Exception {
        // Best-effort cleanup of cached waveform peaks.
      }
    }
    await refresh();
  }

  Future<String?> exportAudio(String id) =>
      channel.invokeMethod<String>('export', {'id': id});

  Future<Uint8List?> audioSamples(String id, int index) =>
      channel.invokeMethod<Uint8List>('pcm', {'id': id, 'index': index});

  Uint8List? cachedWaveform(String id, int index, {required int audioBytes}) =>
      audioBytes > 0 ? _waveforms[(id, index, audioBytes)] : null;

  Future<Uint8List?> audioWaveform(
    String id,
    int index, {
    int? audioBytes,
  }) async {
    final bytes =
        audioBytes ??
        byId(id)?.parts.where((p) => p.index == index).firstOrNull?.audioBytes;
    final root = _root;
    if (bytes != null && bytes > 0) {
      final cached = _waveforms[(id, index, bytes)];
      if (cached != null) return cached;
      if (root != null && _idPattern.hasMatch(id)) {
        try {
          final cacheFile = File(p.join(root.path, id, 'waveform-$index.json'));
          if (cacheFile.existsSync()) {
            final saved = jsonDecode(cacheFile.readAsStringSync());
            if (saved is Map<String, Object?> &&
                saved['bytes'] == bytes &&
                saved['peaks'] is String) {
              final peaks = base64Decode(saved['peaks'] as String);
              if (peaks.isNotEmpty) {
                _waveforms[(id, index, bytes)] = peaks;
                return peaks;
              }
            }
          }
        } on Exception {
          // Corrupt or unreadable cache falls back to native decoding.
        }
      }
    }
    final peaks = await channel.invokeMethod<Uint8List>('waveform', {
      'id': id,
      'index': index,
    });
    if (peaks == null || peaks.isEmpty) return peaks;
    if (bytes != null && bytes > 0) {
      _waveforms[(id, index, bytes)] = peaks;
      if (root != null && _idPattern.hasMatch(id)) {
        try {
          final folder = Directory(p.join(root.path, id));
          final tombstone = File(p.join(root.path, 'deleted', id));
          if (!tombstone.existsSync() && folder.existsSync()) {
            _writeTextAtomicallySync(
              p.join(folder.path, 'waveform-$index.json'),
              jsonEncode({'bytes': bytes, 'peaks': base64Encode(peaks)}),
            );
          }
        } on Exception {
          // Disk cache write is best-effort; memory cache already holds peaks.
        }
      }
    }
    return peaks;
  }

  Future<String?> transcribeClip(
    String id,
    int index, {
    required String model,
  }) => channel.invokeMethod<String>('transcribe', {
    'id': id,
    'index': index,
    'model': model,
  });

  static String _editionFileName(RecordingTextVersion version, int index) =>
      switch (version) {
        RecordingTextVersion.local => 'text-$index.txt',
        RecordingTextVersion.qwen => 'qwen-$index.txt',
        RecordingTextVersion.corrected => 'corrected-$index.txt',
        RecordingTextVersion.cloud => 'cloud-$index.txt',
        _ => 'asr-$index-${version.name}.json',
      };

  Future<void> saveEdition(
    String id,
    RecordingTextVersion version,
    Map<int, String> parts,
  ) async {
    for (final part in parts.entries) {
      final content = version.isCloudModel
          ? jsonEncode({'model': version.toJson(), 'text': part.value})
          : part.value;
      if (!await _save(id, _editionFileName(version, part.key), content)) {
        break;
      }
      if (version == RecordingTextVersion.cloud) {
        final root = await _resolveRoot();
        final marker = File(p.join(root.path, id, 'cloud-failure-${part.key}'));
        try {
          await marker.delete();
        } on PathNotFoundException {
          // There was no prior failure for this part.
        }
      }
    }
    await refresh();
  }

  Future<void> _edits = Future.value();

  Future<void> updateNote(String id, String key, String? value) {
    return _edits = _edits.catchError((Object _) {}).then((_) async {
      if (!_idPattern.hasMatch(id)) return;
      final root = await _resolveRoot();
      final data =
          await _readJson(File(p.join(root.path, id, 'notes.json'))) ??
          <String, dynamic>{};
      if (value == null) {
        data.remove(key);
      } else {
        data[key] = value;
      }
      if (!await _save(id, 'notes.json', jsonEncode(data))) {
        throw const FileSystemException('Recording no longer available');
      }
      await refresh();
    });
  }

  final _positions = <String, int>{};
  int position(QuickRecording item) => _positions[item.id] ?? item.resumeMs;
  Future<void> savePosition(String id, int ms) {
    _positions[id] = ms;
    return _edits = _edits.catchError((Object _) {}).then((_) async {
      try {
        await _save(id, 'position.txt', ms.toString());
      } on FileSystemException {
        /* Best effort. */
      }
    });
  }

  Future<void> saveSummary(String id, QuickRecordingSummary summary) async {
    await _save(id, 'summary.json', jsonEncode(summary.toJson()));
    await refresh();
  }

  Future<void> saveCloudFailure(
    String id,
    int index, {
    RecordingTextVersion version = RecordingTextVersion.cloud,
  }) async {
    if (version.isCloudModel) {
      final name = _editionFileName(version, index);
      final root = await _resolveRoot();
      final prior = await _readJson(File(p.join(root.path, id, name)));
      if (prior?['text'] is String) return;
      if (await _save(
        id,
        name,
        jsonEncode({'model': version.toJson(), 'failed': true}),
      )) {
        await refresh();
      }
      return;
    }
    if (await _save(id, 'cloud-failure-$index', '')) await refresh();
  }

  final _diarizeJobs = <String, Future<List<RecordingSpeakerSegment>?>>{};
  final _speakerJobs =
      <(String, RecordingSpeakerModel), Future<List<RecordingSpeakerTurn>?>>{};

  Future<List<RecordingSpeakerSegment>?> ensureSpeakerSegments(String id) =>
      _diarizeJobs.putIfAbsent(id, () async {
        try {
          if (!_idPattern.hasMatch(id)) return null;
          final existing = byId(id);
          if (existing?.speakerSegments case final saved?) return saved;
          if (existing?.canTranscribeSpeakers != true) return null;
          final result = await channel.invokeListMethod<Object?>(
            'diarizeSpeakers',
            {'id': id},
          );
          final segments = RecordingSpeakerSegment.readList(result);
          if (segments == null) {
            throw const FormatException('Invalid speaker segments');
          }
          final saved = await _save(
            id,
            'speaker-segments.json',
            jsonEncode({'version': 1, 'segments': result}),
          );
          if (!saved) return null;
          recordings = [
            for (final recording in recordings)
              recording.id == id
                  ? recording.withSpeakerSegments(segments)
                  : recording,
          ];
          if (_refreshing) _needsRefresh = true;
          if (!_disposed) notifyListeners();
          return segments;
        } finally {
          _diarizeJobs.remove(id);
        }
      });

  Future<List<RecordingSpeakerTurn>?> transcribeClipSegments(
    String id,
    int index, {
    required List<RecordingSpeakerSegment> segments,
    required String model,
  }) async {
    if (!_idPattern.hasMatch(id) || segments.isEmpty) return const [];
    final result = await channel.invokeListMethod<Object?>(
      'transcribeSegments',
      {
        'id': id,
        'index': index,
        'model': model,
        'segments': [for (final segment in segments) segment.toJson()],
      },
    );
    final turns = RecordingSpeakerTurn.read(result);
    if (turns == null) throw const FormatException('Invalid speaker turns');
    return turns;
  }

  Future<void> saveSpeakerTurns(
    String id,
    RecordingTextVersion version,
    int index,
    List<RecordingSpeakerTurn> turns,
  ) async {
    final name = version == RecordingTextVersion.qwen
        ? 'qwen-speakers-$index.json'
        : 'local-speakers-$index.json';
    final saved = await _save(
      id,
      name,
      jsonEncode({
        'turns': [for (final turn in turns) turn.toJson()],
      }),
    );
    if (!saved) return;
    final text = turns.isEmpty ? '' : formatSpeakerTurnsText(turns);
    await _save(id, _editionFileName(version, index), text);
    await refresh();
  }

  Future<bool> hasCachedSpeakerTranscript(
    String id,
    RecordingSpeakerModel model,
  ) async {
    if (!_idPattern.hasMatch(id)) return false;
    final root = await _resolveRoot();
    final saved = await _readJson(
      File(p.join(root.path, id, 'speakers-${model.id}.json')),
    );
    return RecordingSpeakerTurn.read(saved?['turns']) != null;
  }

  Future<List<RecordingSpeakerTurn>?> speakerTranscript(
    String id,
    RecordingSpeakerModel model,
  ) => _speakerJobs.putIfAbsent((id, model), () async {
    try {
      if (!_idPattern.hasMatch(id)) return null;
      final name = 'speakers-${model.id}.json';
      final root = await _resolveRoot();
      final saved = await _readJson(File(p.join(root.path, id, name)));
      final cached = RecordingSpeakerTurn.read(saved?['turns']);
      if (cached != null) return cached;
      if (byId(id)?.canTranscribeSpeakers != true) return null;
      final result = await channel.invokeListMethod<Object?>(
        'transcribeSpeakers',
        {'id': id, 'model': model.id},
      );
      final turns = RecordingSpeakerTurn.read(result);
      if (turns == null) throw const FormatException('Invalid speaker turns');
      return await _save(id, name, jsonEncode({'turns': result}))
          ? turns
          : null;
    } finally {
      _speakerJobs.remove((id, model));
    }
  });

  Future<bool> _save(String id, String name, String content) async {
    if (!_idPattern.hasMatch(id)) return false;
    final root = await _resolveRoot();
    final folder = Directory(p.join(root.path, id));
    final tombstone = File(p.join(root.path, 'deleted', id));
    if (await tombstone.exists() || !await folder.exists()) return false;
    try {
      // Only the Watch inbox can create a recording directory.
      await _writeTextAtomically(p.join(folder.path, name), content);
      return true;
    } on FileSystemException {
      if (await tombstone.exists() || !await folder.exists()) return false;
      rethrow;
    }
  }

  static Future<void> _writeTextAtomically(
    String destination,
    String content,
  ) async {
    final temp = File('$destination.partial');
    await temp.writeAsString(content, flush: true);
    await temp.rename(destination);
  }

  static void _writeTextAtomicallySync(String destination, String content) {
    final temp = File('$destination.partial');
    temp.writeAsStringSync(content, flush: true);
    temp.renameSync(destination);
  }

  @override
  void dispose() {
    _disposed = true;
    _lifecycle?.dispose();
    _queueTask?.finish();
    if (_opened) channel.setMethodCallHandler(null);
    super.dispose();
  }
}
