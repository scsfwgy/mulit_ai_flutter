import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/recording/recording_capture.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

class AppTaskHeader extends StatefulWidget {
  const AppTaskHeader({super.key, required this.child, this.tasks});

  final Widget child;
  final AppTasks? tasks;

  @override
  State<AppTaskHeader> createState() => _AppTaskHeaderState();
}

class _AppTaskHeaderState extends State<AppTaskHeader> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final tasks = widget.tasks ?? AppTasks.instance;
    return ListenableBuilder(
      listenable: tasks,
      child: widget.child,
      builder: (context, child) {
        final recordings = tasks.active.where(
          (task) => task.kind == AppTaskKind.phoneRecording && !task.focused,
        );
        final active = tasks.active
            .where((task) => task.kind != AppTaskKind.phoneRecording)
            .toList();
        final hasTasks = recordings.isNotEmpty || active.isNotEmpty;
        final canExpand = active.length > 1;
        if (!canExpand) _expanded = false;
        final subjects = canExpand && !_expanded
            ? active.map((task) => task.subjectLabel).nonNulls.toSet()
            : const <String>{};
        final summary = F('i18n.app_task_running_count', [active.length]);
        return Column(
          children: [
            if (hasTasks)
              Material(
                color: IosColors.surface,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      children: [
                        for (final recording in recordings)
                          _TaskRow(key: ObjectKey(recording), task: recording),
                        if (canExpand)
                          Semantics(
                            expanded: _expanded,
                            child: CupertinoButton(
                              minimumSize: const Size(44, 44),
                              padding: EdgeInsets.zero,
                              onPressed: () =>
                                  setState(() => _expanded = !_expanded),
                              child: Row(
                                children: [
                                  Icon(
                                    CupertinoIcons.list_bullet,
                                    size: 16,
                                    color: IosColors.blue,
                                  ),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      subjects.isEmpty
                                          ? summary
                                          : '$summary · ${subjects.join(' / ')}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: IosColors.label,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  Icon(
                                    _expanded
                                        ? CupertinoIcons.chevron_up
                                        : CupertinoIcons.chevron_down,
                                    color: IosColors.blue,
                                    size: 14,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (active.isNotEmpty && (!canExpand || _expanded))
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight:
                                  MediaQuery.sizeOf(context).height * .32,
                            ),
                            child: SingleChildScrollView(
                              child: Column(
                                children: [
                                  for (final task in active)
                                    _TaskRow(key: ObjectKey(task), task: task),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: hasTasks,
                child: child!,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({super.key, required this.task});

  final AppTask task;

  @override
  Widget build(BuildContext context) {
    final subject = task.subjectLabel;
    final title = subject == null ? task.label : '$subject · ${task.label}';
    final fraction = task.fraction;
    final status =
        task.status ??
        (fraction == null
            ? T('i18n.app_task_working')
            : '${(fraction * 100).floor()}%');
    if (task.kind == AppTaskKind.phoneRecording) {
      final caption = Text(
        '$title · $status',
        style: TextStyle(
          color: IosColors.label,
          fontSize: 13,
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
      return Row(
        children: [
          SizedBox(
            width: 30,
            child: RecordingMeter(
              samples: task.meter ?? () => const Stream.empty(),
              height: 22,
              live:
                  task.actions.firstOrNull?.labelKey ==
                  'i18n.quick_phone_record_pause',
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: task.onOpen == null
                ? caption
                : CupertinoButton(
                    minimumSize: const Size(44, 44),
                    padding: EdgeInsets.zero,
                    alignment: AlignmentDirectional.centerStart,
                    onPressed: task.onOpen,
                    child: caption,
                  ),
          ),
          for (final action in task.actions)
            CupertinoButton(
              minimumSize: const Size(44, 44),
              padding: const EdgeInsetsDirectional.only(start: 8),
              onPressed: action.onPressed,
              child: Text(
                T(action.labelKey),
                style: TextStyle(
                  color: action.onPressed == null
                      ? IosColors.secondary
                      : action.destructive
                      ? IosColors.destructive
                      : IosColors.blue,
                  fontSize: 13,
                ),
              ),
            ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Column(
        children: [
          Row(
            children: [
              Icon(
                switch (task.kind) {
                  AppTaskKind.modelDownload => CupertinoIcons.arrow_down_circle,
                  AppTaskKind.cloudTranscription => CupertinoIcons.cloud_upload,
                  AppTaskKind.speakerRecognition => CupertinoIcons.person_2,
                  AppTaskKind.transcriptCorrection => CupertinoIcons.wand_stars,
                  AppTaskKind.recordingSummary => CupertinoIcons.doc_text,
                  AppTaskKind.speechSynthesis => CupertinoIcons.speaker_2,
                  _ => CupertinoIcons.waveform,
                },
                size: 16,
                color: IosColors.blue,
              ),
              const SizedBox(width: 7),
              Expanded(
                flex: 4,
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: IosColors.label,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: Text(
                  status,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: IosColors.label, fontSize: 12),
                ),
              ),
              if (task.canCancel)
                CupertinoButton(
                  minimumSize: const Size(44, 34),
                  padding: const EdgeInsets.only(left: 8),
                  onPressed: task.cancel,
                  child: Text(
                    T('i18n.cancel'),
                    style: TextStyle(color: IosColors.blue, fontSize: 12),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          LinearProgressIndicator(
            value: fraction,
            minHeight: 3,
            color: IosColors.blue,
            backgroundColor: IosColors.separator,
            borderRadius: BorderRadius.circular(2),
            semanticsLabel: title,
            semanticsValue: status,
          ),
        ],
      ),
    );
  }
}
