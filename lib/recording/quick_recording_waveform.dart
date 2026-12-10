import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

class QuickRecordingWaveform extends StatefulWidget {
  const QuickRecordingWaveform({
    super.key,
    required this.library,
    required this.recording,
    required this.totalMs,
    required this.positionMs,
  });

  final QuickRecordingLibrary library;
  final QuickRecording recording;
  final int totalMs;
  final int positionMs;

  @override
  State<QuickRecordingWaveform> createState() => _QuickRecordingWaveformState();
}

class _QuickRecordingWaveformState extends State<QuickRecordingWaveform> {
  static const _barCount = 96;
  final _skipped = <(String, int)>{};
  Uint8List _levels = Uint8List(_barCount);
  bool _loading = false;

  (String, int) _source(QuickRecordingPart part) =>
      (part.path, part.audioBytes);

  @override
  void initState() {
    super.initState();
    _levels = _buildLevels();
    _load();
  }

  @override
  void didUpdateWidget(QuickRecordingWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recording != widget.recording ||
        oldWidget.totalMs != widget.totalMs) {
      if (oldWidget.recording != widget.recording) {
        _skipped.clear();
      }
      _levels = _buildLevels();
      _load();
    }
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      while (mounted) {
        final part = widget.recording.parts
            .where(
              (part) =>
                  part.hasAudio &&
                  widget.library.cachedWaveform(
                        widget.recording.id,
                        part.index,
                        audioBytes: part.audioBytes,
                      ) ==
                      null &&
                  !_skipped.contains(_source(part)),
            )
            .firstOrNull;
        if (part == null) break;
        Uint8List? peaks;
        try {
          peaks = await widget.library.audioWaveform(
            widget.recording.id,
            part.index,
            audioBytes: part.audioBytes,
          );
        } on Exception {
          // Audio can be unavailable while a recording is syncing or being removed.
        }
        if (!mounted) break;
        if (peaks == null || peaks.isEmpty) {
          _skipped.add(_source(part));
          continue;
        }
        final current = widget.recording.parts
            .where((candidate) => _source(candidate) == _source(part))
            .firstOrNull;
        if (current != null && current.hasAudio) {
          final levels = Uint8List.fromList(_levels);
          _addPart(levels, current, peaks);
          setState(() => _levels = levels);
        }
      }
    } finally {
      _loading = false;
    }
  }

  Uint8List _buildLevels() {
    final levels = Uint8List(_barCount);
    if (widget.totalMs <= 0) return levels;
    for (final part in widget.recording.parts) {
      if (!part.hasAudio) continue;
      final peaks = widget.library.cachedWaveform(
        widget.recording.id,
        part.index,
        audioBytes: part.audioBytes,
      );
      if (peaks != null) _addPart(levels, part, peaks);
    }
    return levels;
  }

  void _addPart(Uint8List levels, QuickRecordingPart part, Uint8List peaks) {
    if (widget.totalMs <= 0 || peaks.isEmpty) return;
    for (var index = 0; index < peaks.length; index++) {
      final startMs = part.offsetMs + index * part.durationMs / peaks.length;
      final endMs =
          part.offsetMs + (index + 1) * part.durationMs / peaks.length;
      final first = (startMs * _barCount / widget.totalMs).floor().clamp(
        0,
        _barCount - 1,
      );
      final end = (endMs * _barCount / widget.totalMs).ceil().clamp(
        first + 1,
        _barCount,
      );
      for (var bar = first; bar < end; bar++) {
        levels[bar] = math.max(levels[bar], peaks[index]);
      }
    }
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _WaveformPainter(
      levels: _levels,
      progress: widget.totalMs <= 0
          ? 0
          : (widget.positionMs / widget.totalMs).clamp(0.0, 1.0),
      played: IosColors.blue,
      unplayed: IosColors.secondary,
      rtl: Directionality.of(context) == TextDirection.rtl,
    ),
  );
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({
    required this.levels,
    required this.progress,
    required this.played,
    required this.unplayed,
    required this.rtl,
  });

  final Uint8List levels;
  final double progress;
  final Color played;
  final Color unplayed;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    final step = size.width / levels.length;
    final width = math.min(2.0, step * .64);
    final paint = Paint()..isAntiAlias = true;
    final upcoming = unplayed.withValues(alpha: .5);
    for (var index = 0; index < levels.length; index++) {
      if (levels[index] == 0) continue;
      final fraction = (index + .5) / levels.length;
      final x = (rtl ? 1 - fraction : fraction) * size.width;
      final height = math.max(
        2.0,
        math.sqrt(levels[index] / 255) * size.height,
      );
      paint.color = fraction <= progress ? played : upcoming;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(x, size.height / 2),
            width: width,
            height: height,
          ),
          Radius.circular(width / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_WaveformPainter oldDelegate) =>
      levels != oldDelegate.levels ||
      progress != oldDelegate.progress ||
      played != oldDelegate.played ||
      unplayed != oldDelegate.unplayed ||
      rtl != oldDelegate.rtl;
}
