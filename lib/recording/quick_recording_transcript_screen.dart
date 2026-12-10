import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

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

List<RecordingSpeakerTurn> _speakerTurnsFor(
  QuickRecordingPart part,
  RecordingTextVersion version,
) => switch (version) {
  RecordingTextVersion.local => part.localSpeakers ?? const [],
  RecordingTextVersion.qwen => part.qwenSpeakers ?? const [],
  _ => const [],
};

String quickRecordingFullText(
  QuickRecording recording,
  RecordingTextVersion version,
) => _buildTranscriptDocument(recording, version).toPlainText();

TextSpan _buildTranscriptDocument(
  QuickRecording recording,
  RecordingTextVersion version, {
  BuildContext? context,
}) {
  final paragraphs = <TextSpan>[];
  final pendingTurns = <RecordingSpeakerTurn>[];

  void addParagraph(TextSpan paragraph) {
    if (paragraphs.isNotEmpty) {
      paragraphs.add(const TextSpan(text: '\n\n'));
    }
    paragraphs.add(paragraph);
  }

  void appendSpeakerTurns() {
    for (final turn in mergeConsecutiveSpeakerTurns(pendingTurns)) {
      final color = context == null
          ? null
          : CupertinoDynamicColor.resolve(
              quickSpeakerColor(turn.speakers.first),
              context,
            );
      addParagraph(
        TextSpan(
          children: [
            TextSpan(
              text: '${formatSpeakerLabel(turn.speakers)}\n',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
            TextSpan(text: turn.text),
          ],
        ),
      );
    }
    pendingTurns.clear();
  }

  for (final part in recording.parts) {
    final turns = _speakerTurnsFor(part, version);
    if (turns.isNotEmpty) {
      pendingTurns.addAll(turns);
    } else if (part.text(version, useLocalFallback: false)?.trim()
        case final String text when text.isNotEmpty) {
      appendSpeakerTurns();
      addParagraph(TextSpan(text: text));
    }
  }
  appendSpeakerTurns();
  return TextSpan(children: paragraphs);
}

class QuickRecordingTranscript extends StatefulWidget {
  const QuickRecordingTranscript({
    super.key,
    required this.recording,
    required this.version,
  });

  final QuickRecording recording;
  final RecordingTextVersion version;

  @override
  State<QuickRecordingTranscript> createState() =>
      _QuickRecordingTranscriptState();
}

class _QuickRecordingTranscriptState extends State<QuickRecordingTranscript> {
  TextSpan? _document;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _document = null;
  }

  @override
  void didUpdateWidget(QuickRecordingTranscript oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recording != widget.recording ||
        oldWidget.version != widget.version) {
      _document = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: IosColors.surface,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
        children: [
          SelectableText.rich(
            _document ??= _buildTranscriptDocument(
              widget.recording,
              widget.version,
              context: context,
            ),
            style: TextStyle(
              fontSize: 16,
              height: 1.55,
              color: IosColors.label,
            ),
          ),
        ],
      ),
    );
  }
}
