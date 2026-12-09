import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';

String formatRecordingBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    final kb = bytes / 1024;
    return '${kb >= 100 ? kb.round() : kb.toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    final mb = bytes / (1024 * 1024);
    return '${mb >= 100 ? mb.round() : mb.toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatRecordingDuration(int milliseconds) {
  final totalSeconds = milliseconds < 0 ? 0 : milliseconds ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

String formatSilenceDuration(int milliseconds) {
  final totalSeconds = milliseconds < 1000 ? 1 : (milliseconds / 1000).round();
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  if (minutes > 0) {
    return F('i18n.quick_duration_min_sec', [minutes, seconds]);
  }
  return F('i18n.quick_duration_sec', [seconds]);
}

sealed class QuickTimelineItem {
  const QuickTimelineItem(this.startMs, this.endMs);

  final int startMs;
  final int endMs;
}

class TimelinePartItem extends QuickTimelineItem {
  TimelinePartItem(this.part)
    : super(part.offsetMs, part.offsetMs + part.durationMs);

  final QuickRecordingPart part;
}

class TimelineSilenceGroup extends QuickTimelineItem {
  const TimelineSilenceGroup({
    required this.parts,
    required int startMs,
    required int endMs,
    required this.durationMs,
  }) : super(startMs, endMs);

  final List<QuickRecordingPart> parts;
  final int durationMs;
}

class TimelineGapItem extends QuickTimelineItem {
  const TimelineGapItem({
    required int startMs,
    required int endMs,
    required this.missingSync,
    this.missingIndices = const [],
    required this.interrupted,
  }) : super(startMs, endMs);

  final bool missingSync;
  final List<int> missingIndices;
  final bool interrupted;
}

bool _canMergeAsSilence(QuickRecordingPart part) =>
    part.isPureSilence &&
    (part.transcript?.trim().isEmpty ?? true) &&
    (part.qwen?.trim().isEmpty ?? true) &&
    (part.corrected?.trim().isEmpty ?? true) &&
    (part.cloud?.trim().isEmpty ?? true) &&
    part.cloudEditions.values.every(
      (edition) => edition.text?.trim().isNotEmpty != true,
    );

List<QuickTimelineItem> buildQuickRecordingTimeline(QuickRecording recording) {
  final items = <QuickTimelineItem>[];
  final silenceBuffer = <QuickRecordingPart>[];

  void flushSilence() {
    if (silenceBuffer.isEmpty) return;
    items.add(
      TimelineSilenceGroup(
        parts: List.unmodifiable(silenceBuffer),
        startMs: silenceBuffer.first.offsetMs,
        endMs: silenceBuffer.last.endMs,
        durationMs: silenceBuffer.fold(
          0,
          (total, part) => total + part.durationMs,
        ),
      ),
    );
    silenceBuffer.clear();
  }

  QuickRecordingPart? previous;
  for (final part in recording.parts) {
    if (previous != null) {
      final missing = [for (var i = previous.index + 1; i < part.index; i++) i];
      if (missing.isNotEmpty) {
        flushSilence();
        items.add(
          TimelineGapItem(
            startMs: previous.endMs,
            endMs: part.offsetMs,
            missingSync: true,
            missingIndices: missing,
            interrupted: recording.phase == QuickRecordingPhase.interrupted,
          ),
        );
      } else if (part.offsetMs - previous.endMs >= 2000) {
        flushSilence();
        items.add(
          TimelineGapItem(
            startMs: previous.endMs,
            endMs: part.offsetMs,
            missingSync: false,
            interrupted: recording.phase == QuickRecordingPhase.interrupted,
          ),
        );
      }
    } else if (part.index > 0) {
      items.add(
        TimelineGapItem(
          startMs: 0,
          endMs: part.offsetMs,
          missingSync: true,
          missingIndices: [for (var i = 0; i < part.index; i++) i],
          interrupted: recording.phase == QuickRecordingPhase.interrupted,
        ),
      );
    }

    if (_canMergeAsSilence(part)) {
      if (silenceBuffer.isEmpty ||
          (part.index == silenceBuffer.last.index + 1 &&
              part.offsetMs - silenceBuffer.last.endMs < 2000)) {
        silenceBuffer.add(part);
      } else {
        flushSilence();
        silenceBuffer.add(part);
      }
    } else {
      flushSilence();
      items.add(TimelinePartItem(part));
    }
    previous = part;
  }

  flushSilence();
  final lastIndex = recording.parts.isEmpty ? -1 : recording.parts.last.index;
  if (recording.expectedCount > lastIndex + 1) {
    final start = recording.parts.isEmpty ? 0 : recording.parts.last.endMs;
    items.add(
      TimelineGapItem(
        startMs: start,
        endMs: start,
        missingSync: true,
        missingIndices: [
          for (var i = lastIndex + 1; i < recording.expectedCount; i++) i,
        ],
        interrupted: recording.phase == QuickRecordingPhase.interrupted,
      ),
    );
  }
  return items;
}

class RecordingSeekTarget {
  const RecordingSeekTarget({
    required this.part,
    required this.localMs,
    required this.globalMs,
  });

  final QuickRecordingPart part;
  final int localMs;
  final int globalMs;
}

bool isPositionInSilence(QuickRecordingPart part, int localMs) {
  final spans = part.activity;
  if (spans == null || spans.isEmpty) return false;
  for (final span in spans) {
    if (localMs >= span.startMs && localMs < span.endMs) {
      return span.kind == 'silence';
    }
  }
  return false;
}

RecordingSeekTarget? resolveRecordingPosition(
  QuickRecording recording,
  int globalMs, {
  required bool skipSilence,
}) {
  final clamped = globalMs < 0 ? 0 : globalMs;
  for (final part in recording.parts) {
    if (!part.hasAudio) continue;
    if (part.endMs <= clamped) continue;
    final initialLocal = clamped <= part.offsetMs ? 0 : clamped - part.offsetMs;
    if (!skipSilence) {
      return RecordingSeekTarget(
        part: part,
        localMs: initialLocal,
        globalMs: part.offsetMs + initialLocal,
      );
    }
    if (part.isPureSilence) continue;
    final spans = part.activity;
    if (spans == null || spans.isEmpty) {
      return RecordingSeekTarget(
        part: part,
        localMs: initialLocal,
        globalMs: part.offsetMs + initialLocal,
      );
    }
    for (final span in spans) {
      if (span.kind == 'silence') continue;
      if (span.endMs <= initialLocal) continue;
      final local = initialLocal > span.startMs ? initialLocal : span.startMs;
      if (local < part.durationMs) {
        return RecordingSeekTarget(
          part: part,
          localMs: local,
          globalMs: part.offsetMs + local,
        );
      }
    }
  }
  return null;
}
