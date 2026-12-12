import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_phone_recorder.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

class RecordingCapture extends StatefulWidget {
  const RecordingCapture({
    super.key,
    required this.recorder,
    required this.item,
    required this.mark,
  });
  final QuickRecordingPhoneRecorder recorder;
  final QuickRecording item;
  final VoidCallback mark;
  @override
  State<RecordingCapture> createState() => _RecordingCaptureState();
}

class _RecordingCaptureState extends State<RecordingCapture> {
  final _scroll = ScrollController();
  bool _following = true;
  bool _current = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.isCurrentOf(context) ?? true;
    if (current != _current) {
      _current = current;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.recorder.focus(widget.item.id, _current);
      });
    }
  }

  @override
  void dispose() {
    final recorder = widget.recorder;
    final id = widget.item.id;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => recorder.focus(id, false),
    );
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final recorder = widget.recorder;
    final item = widget.item;
    final marks = item.notes.marks;
    final text = item.parts
        .map((p) => p.text(item.preferredAsr)?.trim())
        .nonNulls
        .where((t) => t.isNotEmpty)
        .join('\n\n');
    final live = recorder.isRecording;
    final actions = recorder.controls;
    if (_following && text.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_following && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
    return SafeArea(
      child: LayoutBuilder(
        builder: (context, box) {
          final compact =
              box.maxHeight < 480 ||
              MediaQuery.textScalerOf(context).scale(16) > 21;
          final clock = formatRecordingDuration(recorder.elapsedMs)
              .padLeft(5, '0');
          return Column(
            children: [
              if (!compact) const SizedBox(height: 28),
              Text(
                live
                    ? T(
                        isDesktopApp
                            ? 'i18n.quick_desktop_recording_active'
                            : 'i18n.quick_phone_recording_active',
                      )
                    : T(
                        isDesktopApp
                            ? 'i18n.quick_desktop_recording_paused'
                            : 'i18n.quick_phone_recording_paused',
                      ),
                style: TextStyle(
                  color: live
                      ? IosColors.destructive
                      : CupertinoColors.systemOrange,
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
              Text(
                clock,
                style: TextStyle(
                  fontSize: compact ? 32 : 58,
                  height: 1.3,
                  fontWeight: FontWeight.w500,
                  color: IosColors.label,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (!compact)
                Visibility(
                  visible: recorder.elapsedMs < minimumQuickRecordingDurationMs,
                  maintainState: true,
                  maintainSize: true,
                  maintainAnimation: true,
                  child: Text(
                    T('i18n.rec_minimum'),
                    style: TextStyle(fontSize: 12, color: IosColors.secondary),
                  ),
                ),
              if (!compact)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 24,
                    horizontal: 22,
                  ),
                  child: RecordingMeter(
                    samples: () => recorder.levels,
                    height: 86,
                    live: live && _current,
                  ),
                ),
              if (recorder.error case final error?)
                Text(error, style: TextStyle(color: IosColors.destructive)),
              Expanded(
                child: Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: IosColors.surface,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: NotificationListener<ScrollUpdateNotification>(
                    onNotification: (n) {
                      if (n.dragDetails != null) {
                        _following = n.metrics.extentAfter < 24;
                      }
                      return false;
                    },
                    child: ListView(
                      controller: _scroll,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                T('i18n.rec_live'),
                                style: TextStyle(
                                  color: IosColors.label,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (marks.isNotEmpty)
                              Text(
                                F('i18n.rec_mark_added', [
                                  formatRecordingDuration(marks.keys.last),
                                ]),
                                style: TextStyle(
                                  fontSize: 13,
                                  color: IosColors.blue,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          text.isEmpty
                              ? (live
                                    ? T('i18n.rec_waiting')
                                    : T('i18n.quick_recording_paused'))
                              : text,
                          style: TextStyle(
                            fontSize: 16,
                            height: 1.55,
                            color: text.isEmpty
                                ? IosColors.secondary
                                : IosColors.label,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(vertical: compact ? 4 : 22),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _control(
                      CupertinoIcons.bookmark_fill,
                      T('i18n.rec_marks'),
                      IosColors.blue,
                      widget.mark,
                      compact,
                    ),
                    for (final a in actions)
                      _control(
                        a.destructive
                            ? CupertinoIcons.stop_fill
                            : live
                            ? CupertinoIcons.pause_fill
                            : CupertinoIcons.play_fill,
                        T(a.labelKey),
                        a.destructive
                            ? IosColors.destructive
                            : live
                            ? IosColors.label
                            : CupertinoColors.systemGreen,
                        a.onPressed,
                        compact,
                      ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _control(
    IconData icon,
    String name,
    Color color,
    VoidCallback? action,
    bool small,
  ) => Flexible(
    child: CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: action,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: small ? 44 : 62,
            height: small ? 44 : 62,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(alpha: .13),
            ),
            child: Icon(icon, color: color, size: 24),
          ),
          const SizedBox(height: 5),
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: color, fontSize: 13),
          ),
        ],
      ),
    ),
  );
}

class RecordingMeter extends StatefulWidget {
  const RecordingMeter({
    super.key,
    required this.samples,
    required this.height,
    required this.live,
  });
  final Stream<double> Function() samples;
  final double height;
  final bool live;
  @override
  State<RecordingMeter> createState() => _RecordingMeterState();
}

class _RecordingMeterState extends State<RecordingMeter> {
  StreamSubscription<double>? _subscription;
  final levels = List<double>.filled(74, 0);
  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(RecordingMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.live != widget.live) {
      _listen();
    }
  }

  void _listen() {
    _subscription?.cancel();
    if (!widget.live) {
      levels.fillRange(0, levels.length, 0);
      return;
    }
    _subscription = widget.samples().listen((value) {
      if (mounted) {
        setState(() {
          levels.setRange(0, levels.length - 1, levels, 1);
          levels.last = value;
        });
      }
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: SizedBox(
      width: double.infinity,
      height: widget.height,
      child: CustomPaint(
        painter: _MeterPainter(
          levels,
          widget.live ? IosColors.destructive : IosColors.secondary,
        ),
      ),
    ),
  );
}

class _MeterPainter extends CustomPainter {
  _MeterPainter(this.levels, this.color);
  final List<double> levels;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final n = (size.width / 5).floor().clamp(4, levels.length);
    final pen = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.6;
    for (var i = 0; i < n; i++) {
      final x = (i + .5) * size.width / n;
      final y = size.height / 2;
      final h = levels[levels.length - n + i] * (y - 2);
      pen.color = color.withValues(alpha: .24 + .76 * i / n);
      canvas.drawLine(Offset(x, y - h), Offset(x, y + h + .1), pen);
    }
  }

  @override
  bool shouldRepaint(_MeterPainter oldDelegate) => true;
}
