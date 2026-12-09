import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';

String recordingTitleWithNumber(QuickRecording? recording, String title) =>
    switch (recording?.numberLabel) {
      final number? => '$number · $title',
      null => title,
    };

String recordingVersionLabel(RecordingTextVersion version) => version.label;

Color quickSpeakerColor(int speakerId) {
  const palette = [
    CupertinoColors.systemBlue,
    CupertinoColors.systemGreen,
    CupertinoColors.systemOrange,
    CupertinoColors.systemPurple,
    CupertinoColors.systemTeal,
    CupertinoColors.systemPink,
  ];
  return palette[(speakerId - 1).abs() % palette.length];
}

String _formatSpeakerTurnForCopy(RecordingSpeakerTurn turn) {
  final elapsed = Duration(milliseconds: turn.startMs);
  final minutes = elapsed.inMinutes.toString().padLeft(2, '0');
  final seconds = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
  return '$minutes:$seconds  ${formatSpeakerLabel(turn.speakers)}\n${turn.text}';
}

List<RecordingSpeakerTurn> quickRecordingSpeakerTurns(
  QuickRecording recording,
  RecordingTextVersion version,
) => mergeConsecutiveSpeakerTurns([
  for (final part in recording.parts) ..._speakerTurnsFor(part, version),
]);

List<RecordingSpeakerTurn> _speakerTurnsFor(
  QuickRecordingPart part,
  RecordingTextVersion version,
) => switch (version) {
  RecordingTextVersion.local => part.localSpeakers ?? const [],
  RecordingTextVersion.qwen => part.qwenSpeakers ?? const [],
  _ => const <RecordingSpeakerTurn>[],
};

bool _hasTextWithoutSpeakers(
  QuickRecording recording,
  RecordingTextVersion version,
) => recording.parts.any(
  (part) => part.hasText(version) && _speakerTurnsFor(part, version).isEmpty,
);

String formatQuickRecordingCopyText(
  QuickRecording recording,
  RecordingTextVersion version,
) {
  final structuredTurns = quickRecordingSpeakerTurns(recording, version);
  if (structuredTurns.isNotEmpty &&
      !_hasTextWithoutSpeakers(recording, version)) {
    return structuredTurns.map(_formatSpeakerTurnForCopy).join('\n\n');
  }
  return [
    for (final part in recording.parts)
      if (_speakerTurnsFor(part, version) case final turns
          when turns.isNotEmpty)
        ...turns.map(_formatSpeakerTurnForCopy)
      else if (part.text(version, useLocalFallback: false)?.trim()
          case final String text when text.isNotEmpty)
        text,
  ].join('\n\n');
}

class QuickRecordingTranscriptScreen extends StatefulWidget {
  const QuickRecordingTranscriptScreen({
    super.key,
    required this.id,
    required this.library,
    required this.initialVersion,
  });

  final String id;
  final QuickRecordingLibrary library;
  final RecordingTextVersion initialVersion;

  @override
  State<QuickRecordingTranscriptScreen> createState() =>
      _QuickRecordingTranscriptScreenState();
}

class _QuickRecordingTranscriptScreenState
    extends State<QuickRecordingTranscriptScreen> {
  late RecordingTextVersion _version = widget.initialVersion;

  Future<void> _identifySpeakers(String id) async {
    final statuses = await SystemVoice.offlineModelStatuses();
    if (!mounted) return;
    final missing = <String>[
      if (statuses[OfflineModelPack.speakers]?.installed != true)
        T('i18n.offline_model_speakers_title'),
      if (statuses[OfflineModelPack.senseVoice]?.installed != true)
        T('i18n.offline_model_sensevoice_title'),
    ];
    if (missing.isNotEmpty) {
      await promptOfflineModelVoiceSettings(context, missing);
      if (mounted) widget.library.refreshSpeakerAvailability();
      return;
    }
    widget.library.identifySpeakersNow(id);
  }

  TextSpan _buildRichTranscript(
    BuildContext context,
    List<RecordingSpeakerTurn> turns,
  ) {
    final children = <InlineSpan>[];
    for (var i = 0; i < turns.length; i++) {
      final turn = turns[i];
      if (i > 0) children.add(const TextSpan(text: '\n\n'));
      final elapsed = Duration(milliseconds: turn.startMs);
      final minutes = elapsed.inMinutes.toString().padLeft(2, '0');
      final seconds = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
      final color = CupertinoDynamicColor.resolve(
        quickSpeakerColor(turn.speakers.first),
        context,
      );
      children.add(
        TextSpan(
          text: '$minutes:$seconds  ${formatSpeakerLabel(turn.speakers)}\n',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: color,
            height: 1.5,
          ),
        ),
      );
      children.add(
        TextSpan(
          text: turn.text,
          style: TextStyle(fontSize: 15, color: IosColors.label, height: 1.5),
        ),
      );
    }
    return TextSpan(children: children);
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showIosNotice(context, 'i18n.copied');
  }

  Widget? _speakerStatusRow(QuickRecording? recording) {
    if (!supportsSenseVoice ||
        recording == null ||
        !recording.canTranscribeSpeakers) {
      return null;
    }
    final diarizing = widget.library.diarizingId == recording.id;
    final transcribingSpeakers =
        widget.library.speakerTranscribing?.$1 == recording.id;
    final speakerRetry = widget.library.needsSpeakerRetry(recording.id);
    if (diarizing || transcribingSpeakers) return null;
    if (speakerRetry) {
      return IosRow(
        title: T('i18n.quick_speakers_retry'),
        leading: const Icon(CupertinoIcons.person_2),
        onTap: () => widget.library.retrySpeakers(recording.id),
      );
    }
    if (!recording.hasSpeakerSegments) {
      return IosRow(
        title: T('i18n.quick_speakers_identify'),
        leading: const Icon(CupertinoIcons.person_2),
        onTap: () => _identifySpeakers(recording.id),
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.library,
    builder: (context, _) {
      final recording = widget.library.byId(widget.id);
      final segmentedVersions =
          (recording?.transcriptVersions ?? const <RecordingTextVersion>[])
              .where(
                (version) =>
                    recording?.parts.any((part) => part.hasText(version)) ??
                    false,
              )
              .toList();
      final currentVersion = segmentedVersions.contains(_version)
          ? _version
          : segmentedVersions.firstOrNull ?? _version;
      final structuredTurns = recording == null
          ? const <RecordingSpeakerTurn>[]
          : quickRecordingSpeakerTurns(recording, currentVersion);
      final useSpeakerLayout =
          recording != null &&
          structuredTurns.isNotEmpty &&
          !_hasTextWithoutSpeakers(recording, currentVersion);
      final transcript = recording == null
          ? ''
          : formatQuickRecordingCopyText(recording, currentVersion);
      final statusRow = _speakerStatusRow(recording);
      return Scaffold(
        backgroundColor: IosColors.background,
        appBar: iosAppBar(
          title: recordingTitleWithNumber(
            recording,
            T('i18n.quick_full_transcript'),
          ),
          leading: IosNavButton(
            icon: CupertinoIcons.back,
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            IosNavButton(
              tooltip: 'i18n.quick_copy_full_text',
              icon: CupertinoIcons.doc_on_doc,
              onPressed: transcript.isEmpty ? null : () => _copy(transcript),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (segmentedVersions.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: segmentedVersions.length == 1
                      ? Text(
                          recordingVersionLabel(currentVersion),
                          style: TextStyle(
                            fontSize: 13,
                            color: IosColors.secondary,
                          ),
                        )
                      : CupertinoSlidingSegmentedControl<RecordingTextVersion>(
                          groupValue: currentVersion,
                          children: {
                            for (final version in segmentedVersions)
                              version: Text(recordingVersionLabel(version)),
                          },
                          onValueChanged: (version) {
                            if (version != null) {
                              setState(() => _version = version);
                            }
                          },
                        ),
                ),
              if (statusRow != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: IosColors.surface,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: statusRow,
                  ),
                ),
              Expanded(
                child: transcript.isEmpty
                    ? Center(child: Text(T('i18n.quick_full_text_empty')))
                    : ListView(
                        key: ValueKey((currentVersion, structuredTurns.length)),
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                        children: [
                          if (useSpeakerLayout)
                            SelectableText.rich(
                              _buildRichTranscript(context, structuredTurns),
                            )
                          else
                            SelectableText(transcript),
                        ],
                      ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
