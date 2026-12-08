import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:mulit_ai_flutter/voice/voice_selection.dart';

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

enum QuickRecordingPhase { recording, paused, interrupted, finished }

enum RecordingTextVersion { local, qwen, corrected, cloud }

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
    this.activity,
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
  final int audioBytes;
  final List<RecordingActivity>? activity;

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

  String? text(RecordingTextVersion version, {bool useLocalFallback = true}) =>
      switch (version) {
        RecordingTextVersion.local => transcript,
        RecordingTextVersion.qwen => qwen,
        RecordingTextVersion.corrected =>
          corrected ?? (useLocalFallback ? transcript : null),
        RecordingTextVersion.cloud => cloud,
      };

  String? textForSummary(RecordingTextVersion version) => switch (version) {
    RecordingTextVersion.local => transcript,
    RecordingTextVersion.qwen =>
      (qwen?.isNotEmpty == true)
          ? qwen
          : ((corrected?.isNotEmpty == true) ? corrected : transcript),
    RecordingTextVersion.corrected =>
      (corrected?.isNotEmpty == true) ? corrected : transcript,
    RecordingTextVersion.cloud =>
      (cloud?.isNotEmpty == true)
          ? cloud
          : ((corrected?.isNotEmpty == true) ? corrected : transcript),
  };

  QuickRecordingPart withAnalysis(
    String? text,
    List<RecordingActivity> spans,
  ) => QuickRecordingPart(
    index: index,
    offsetMs: offsetMs,
    durationMs: durationMs,
    path: path,
    transcript: text ?? transcript,
    qwen: qwen,
    corrected: corrected,
    cloud: cloud,
    cloudFailed: cloudFailed,
    audioBytes: audioBytes,
    activity: spans,
  );
}

class QuickRecording {
  const QuickRecording({
    required this.id,
    required this.createdAt,
    required this.phase,
    required this.expectedCount,
    required this.parts,
    this.summary,
  });

  final String id;
  final DateTime createdAt;
  final QuickRecordingPhase phase;
  final int expectedCount;
  final List<QuickRecordingPart> parts;
  final QuickRecordingSummary? summary;

  int get durationMs => parts.fold(0, (total, part) => total + part.durationMs);
  int get timelineMs => parts.isEmpty ? 0 : parts.last.endMs;
  int get audioBytes => parts.fold(0, (total, part) => total + part.audioBytes);
  bool get hasAudio => audioBytes > 0;
  bool get hasQwen => parts.any((part) => part.qwen?.isNotEmpty == true);
  bool get hasCorrected =>
      parts.any((part) => part.corrected?.isNotEmpty == true);
  bool get hasCloud => parts.any((part) => part.cloud?.isNotEmpty == true);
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
  List<int> get missingIndices {
    final present = parts.map((part) => part.index).toSet();
    return [
      for (var i = 0; i < expectedCount; i++)
        if (!present.contains(i)) i,
    ];
  }

  QuickRecording withAnalysis(
    int index,
    String? text,
    List<RecordingActivity> spans,
  ) => QuickRecording(
    id: id,
    createdAt: createdAt,
    phase: phase,
    expectedCount: expectedCount,
    summary: summary,
    parts: [
      for (final part in parts)
        part.index == index ? part.withAnalysis(text, spans) : part,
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
            RecordingTextVersion.values
                .where((version) => version.name == value['version'])
                .firstOrNull ??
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
    'version': version.name,
    'fingerprint': fingerprint,
  };
}

class QuickRecordingLibrary extends ChangeNotifier {
  QuickRecordingLibrary([this._root]);

  static const channel = MethodChannel('between_models/quick_recordings');
  static final _idPattern = RegExp(
    r'^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$',
  );
  Directory? _root;
  List<QuickRecording> recordings = const [];
  bool loading = true;
  bool loadFailed = false;
  bool _disposed = false;
  bool _foreground = true;
  bool _opened = false;
  bool _refreshing = false;
  bool _needsRefresh = false;
  (String, int)? transcribing;
  final _failed = <(String, int)>{};

  QuickRecording? byId(String id) =>
      recordings.where((recording) => recording.id == id).firstOrNull;

  bool needsRetry(String id) => _failed.any((part) => part.$1 == id);

  void open() {
    _opened = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') await refresh();
    });
    unawaited(refresh());
  }

  void setForeground(bool value) {
    _foreground = value;
    if (value) unawaited(refresh());
  }

  Future<Directory> _resolveRoot() async => _root ??= Directory(
    p.join((await getApplicationSupportDirectory()).path, 'quick_recordings'),
  );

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
          recordings = loaded
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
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
    await for (final entry in folder.list(followLinks: false)) {
      if (entry is! File ||
          !p.basename(entry.path).startsWith('part-') ||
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
        createdAt ??= creation;
        parts.add(
          QuickRecordingPart(
            index: index,
            offsetMs: (start - creation).clamp(0, 1 << 52),
            durationMs: duration,
            path: audio.path,
            transcript: await _readText(
              File(p.join(folder.path, 'text-$index.txt')),
            ),
            qwen: await _readText(
              File(p.join(folder.path, 'qwen-$index.txt')),
            ),
            corrected: await _readText(
              File(p.join(folder.path, 'corrected-$index.txt')),
            ),
            cloud: await _readText(
              File(p.join(folder.path, 'cloud-$index.txt')),
            ),
            cloudFailed: await File(p.join(folder.path, 'cloud-failure-$index'))
                .exists(),
            audioBytes: bytes,
            activity: _spans(activity?['spans']),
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
    return QuickRecording(
      id: id,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      phase: phase,
      expectedCount: expected is int && expected > minimum ? expected : minimum,
      parts: parts,
      summary: QuickRecordingSummary.fromJson(
        await _readJson(File(p.join(folder.path, 'summary.json'))),
      ),
    );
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
        loadFailed) {
      return;
    }
    for (final recording in recordings) {
      for (final part in recording.parts) {
        final key = (recording.id, part.index);
        if (part.hasAudio &&
            (part.transcript == null || part.activity == null) &&
            !_failed.contains(key)) {
          transcribing = key;
          notifyListeners();
          unawaited(_transcribe(key, needsText: part.transcript == null));
          return;
        }
      }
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
      if (!_disposed) {
        notifyListeners();
        _transcribeNext();
      }
    }
  }

  void retry(String id) {
    _failed.removeWhere((part) => part.$1 == id);
    _transcribeNext();
  }

  Future<void> delete(String id) async {
    await channel.invokeMethod<void>('delete', {'id': id});
    _failed.removeWhere((part) => part.$1 == id);
    await refresh();
  }

  Future<void> deleteAudio(String id) async {
    await channel.invokeMethod<void>('deleteAudio', {'id': id});
    await refresh();
  }

  Future<String?> exportAudio(String id) =>
      channel.invokeMethod<String>('export', {'id': id});

  Future<Uint8List?> audioSamples(String id, int index) =>
      channel.invokeMethod<Uint8List>('pcm', {'id': id, 'index': index});

  Future<String?> transcribeClip(String id, int index, {required String model}) =>
      channel.invokeMethod<String>('transcribe', {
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
      };

  Future<void> saveEdition(
    String id,
    RecordingTextVersion version,
    Map<int, String> parts,
  ) async {
    for (final part in parts.entries) {
      if (!await _save(id, _editionFileName(version, part.key), part.value)) {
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

  Future<void> saveSummary(String id, QuickRecordingSummary summary) async {
    await _save(id, 'summary.json', jsonEncode(summary.toJson()));
    await refresh();
  }

  Future<void> saveCloudFailure(String id, int index) async {
    if (await _save(id, 'cloud-failure-$index', '')) await refresh();
  }

  final _speakerJobs =
      <(String, RecordingSpeakerModel), Future<List<RecordingSpeakerTurn>?>>{};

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
    final destination = p.join(folder.path, name);
    final temp = File('$destination.partial');
    try {
      // Only the Watch inbox can create a recording directory.
      await temp.writeAsString(content, flush: true);
      await temp.rename(destination);
      return true;
    } on FileSystemException {
      if (await tombstone.exists() || !await folder.exists()) return false;
      rethrow;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_opened) channel.setMethodCallHandler(null);
    super.dispose();
  }
}
