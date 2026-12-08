import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';

String recordingVersionLabel(RecordingTextVersion version) =>
    T(switch (version) {
      RecordingTextVersion.local => 'i18n.quick_version_local',
      RecordingTextVersion.qwen => 'i18n.quick_version_qwen',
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

  RecordingSpeakerModel? _speakerModel;
  List<RecordingSpeakerTurn>? _speakerTurns;
  bool _loadingSpeakers = false;
  int _speakerGeneration = 0;

  Future<void> _chooseSpeakerModel() async {
    final selected = await showAppModalPopup<RecordingSpeakerModel>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(T('i18n.quick_speaker_transcript')),
        message: Text(T('i18n.quick_speaker_transcript_hint')),
        actions: [
          for (final model in RecordingSpeakerModel.values)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, model),
              child: Text(T(model.label)),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    if (!await widget.library.hasCachedSpeakerTranscript(widget.id, selected)) {
      final statuses = await SystemVoice.offlineModelStatuses();
      if (!mounted) return;
      final missing = <String>[
        if (statuses[OfflineModelPack.speakers]?.installed != true)
          T('i18n.offline_model_speakers_title'),
        if (selected == RecordingSpeakerModel.senseVoice &&
            statuses[OfflineModelPack.senseVoice]?.installed != true)
          T('i18n.offline_model_sensevoice_title'),
        if (selected == RecordingSpeakerModel.qwen &&
            statuses[OfflineModelPack.qwen]?.installed != true)
          T('i18n.offline_model_qwen_title'),
      ];
      if (missing.isNotEmpty) {
        await promptOfflineModelVoiceSettings(context, missing);
        return;
      }
    }
    final generation = ++_speakerGeneration;
    setState(() => _loadingSpeakers = true);
    try {
      final result = await widget.library.speakerTranscript(
        widget.id,
        selected,
      );
      if (!mounted || generation != _speakerGeneration) return;
      if (result == null) {
        showIosNotice(context, 'i18n.quick_speaker_audio_needed');
        return;
      }
      setState(() {
        _speakerModel = selected;
        _speakerTurns = result;
      });
    } on VoiceException catch (error) {
      if (mounted && generation == _speakerGeneration) {
        showIosNotice(context, error.message);
      }
    } catch (_) {
      if (mounted && generation == _speakerGeneration) {
        showIosNotice(context, 'i18n.quick_speaker_transcript_failed');
      }
    } finally {
      if (mounted && generation == _speakerGeneration) {
        setState(() => _loadingSpeakers = false);
      }
    }
  }

  String _speakerText(RecordingSpeakerTurn turn) {
    final elapsed = Duration(milliseconds: turn.startMs);
    final minutes = elapsed.inMinutes.toString().padLeft(2, '0');
    final seconds = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    final speakers = turn.speakers
        .map((id) => F('i18n.quick_speaker_number', [id]))
        .join(' / ');
    return '$minutes:$seconds  $speakers\n${turn.text}';
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showIosNotice(context, 'i18n.copied');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.library,
    builder: (context, _) {
      final recording = widget.library.byId(widget.id);
      final parts = recording?.parts ?? const [];
      final segmentedVersions = [
        RecordingTextVersion.local,
        if (supportsSenseVoice || (recording?.hasQwen ?? false))
          RecordingTextVersion.qwen,
        RecordingTextVersion.corrected,
        RecordingTextVersion.cloud,
      ];
      final currentVersion = segmentedVersions.contains(_version)
          ? _version
          : RecordingTextVersion.local;
      final transcript =
          _speakerTurns?.map(_speakerText).join('\n\n') ??
          parts
              .map(
                (part) => part
                    .text(currentVersion, useLocalFallback: false)
                    ?.trim(),
              )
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
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: CupertinoSlidingSegmentedControl<RecordingTextVersion>(
                  groupValue: _speakerTurns == null ? currentVersion : null,
                  children: {
                    for (final version in segmentedVersions)
                      version: Text(recordingVersionLabel(version)),
                  },
                  onValueChanged: (version) {
                    if (version != null) {
                      setState(() {
                        _speakerGeneration++;
                        _loadingSpeakers = false;
                        _speakerModel = null;
                        _speakerTurns = null;
                        _version = version;
                      });
                    }
                  },
                ),
              ),
              if (supportsSenseVoice &&
                  recording?.phase == QuickRecordingPhase.finished)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: IosColors.surface,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: IosRow(
                      title: 'i18n.quick_speaker_transcript',
                      subtitle: _loadingSpeakers
                          ? T('i18n.quick_speaker_transcript_running')
                          : _speakerModel == null
                          ? null
                          : T(_speakerModel!.label),
                      leading: const Icon(CupertinoIcons.person_2),
                      onTap: _loadingSpeakers ? null : _chooseSpeakerModel,
                      trailing: _loadingSpeakers
                          ? const CupertinoActivityIndicator()
                          : null,
                    ),
                  ),
                ),
              Expanded(
                child: transcript.isEmpty
                    ? Center(
                        child: Text(
                          T(
                            _speakerTurns == null
                                ? 'i18n.quick_full_text_empty'
                                : 'i18n.quick_speaker_no_speech',
                          ),
                        ),
                      )
                    : ListView(
                        key: ValueKey(_speakerModel ?? _version),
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
