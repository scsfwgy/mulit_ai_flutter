import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

String recordingVersionLabel(RecordingTextVersion version) =>
    T(switch (version) {
      RecordingTextVersion.local => 'i18n.quick_version_local',
      RecordingTextVersion.corrected => 'i18n.quick_version_corrected',
      RecordingTextVersion.cloud => 'i18n.quick_version_cloud',
    });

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

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(T('i18n.copied'))));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.library,
    builder: (context, _) {
      final parts = widget.library.byId(widget.id)?.parts ?? const [];
      final transcript = parts
          .map((part) => part.text(_version, useLocalFallback: false)?.trim())
          .whereType<String>()
          .where((text) => text.isNotEmpty)
          .join('\n\n');
      return Scaffold(
        backgroundColor: IosColors.background,
        appBar: iosAppBar(
          title: T('i18n.quick_full_transcript'),
          leading: IosNavButton(
            icon: CupertinoIcons.back,
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            IconButton(
              tooltip: T('i18n.quick_copy_full_text'),
              icon: const Icon(CupertinoIcons.doc_on_doc),
              onPressed: transcript.isEmpty ? null : () => _copy(transcript),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: CupertinoSlidingSegmentedControl<RecordingTextVersion>(
                  groupValue: _version,
                  children: {
                    for (final version in RecordingTextVersion.values)
                      version: Text(recordingVersionLabel(version)),
                  },
                  onValueChanged: (version) {
                    if (version != null) setState(() => _version = version);
                  },
                ),
              ),
              Expanded(
                child: transcript.isEmpty
                    ? Center(child: Text(T('i18n.quick_full_text_empty')))
                    : ListView(
                        key: ValueKey(_version),
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                        children: [SelectableText(transcript)],
                      ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
