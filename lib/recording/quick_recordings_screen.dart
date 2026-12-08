import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/chat/assistant_markdown.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_phone_recorder.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_transcript_screen.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:mulit_ai_flutter/voice/voice_selection.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';
import 'package:share_plus/share_plus.dart';

String _detailDate(BuildContext context, DateTime value) {
  final localizations = MaterialLocalizations.of(context);
  final time = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(value),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  return '${localizations.formatShortMonthDay(value)} · $time';
}

String _status(QuickRecording recording) => T(switch (recording.phase) {
  QuickRecordingPhase.recording => 'i18n.quick_recording_active',
  QuickRecordingPhase.paused => 'i18n.quick_recording_paused',
  QuickRecordingPhase.interrupted => 'i18n.quick_recording_interrupted',
  QuickRecordingPhase.finished => 'i18n.quick_recording_finished',
});

String _clipTime(int milliseconds) {
  final seconds = formatRecordingDuration(milliseconds);
  final fraction = milliseconds % 1000;
  return fraction == 0
      ? seconds
      : '$seconds.${fraction.toString().padLeft(3, '0')}';
}

enum _ActiveRecordingJob { summary, correction, cloud, qwen }

enum _DetailTab { transcript, summary }

class QuickRecordingsScreen extends StatefulWidget {
  const QuickRecordingsScreen({
    super.key,
    required this.summaryAccess,
    this.library,
    this.recordingSettings,
    this.phoneRecorder,
  });

  final Future<bool> Function() summaryAccess;
  final QuickRecordingLibrary? library;
  final RecordingSettings? recordingSettings;
  final QuickRecordingPhoneRecorder? phoneRecorder;

  @override
  State<QuickRecordingsScreen> createState() => _QuickRecordingsScreenState();
}

class _QuickRecordingsScreenState extends State<QuickRecordingsScreen>
    with WidgetsBindingObserver {
  late final QuickRecordingLibrary _library =
      widget.library ?? QuickRecordingLibrary();
  late final bool _ownsLibrary = widget.library == null;
  late final QuickRecordingPhoneRecorder _phoneRecorder =
      widget.phoneRecorder ?? QuickRecordingPhoneRecorder.instance;
  DateTime? _selectedDay;

  RecordingSettings get _settings =>
      widget.recordingSettings ?? RecordingSettings(ChatStore.instance);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _phoneRecorder.attachLibrary(_library);
    if (_ownsLibrary) _library.open();
    if (supportsSenseVoice) {
      unawaited(_syncAutoSpeakers());
      unawaited(_recoverPhoneRecordings());
    }
  }

  Future<void> _recoverPhoneRecordings() async {
    try {
      await _phoneRecorder.recoverInterrupted(_library);
    } catch (_) {
      // Widget tests without path_provider or directory access skip recovery.
    }
  }

  Future<void> _syncAutoSpeakers() async {
    try {
      final enabled = await _settings.autoIdentifySpeakers();
      if (mounted) _library.setAutoSpeakers(enabled);
    } catch (_) {
      // Widget tests without a stubbed database use the default setting.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _library.setForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _phoneRecorder.detachLibrary(_library);
    if (_ownsLibrary) _library.dispose();
    super.dispose();
  }

  Future<void> _startPhoneRecording() async {
    final started = await _phoneRecorder.start(_library);
    if (!started || !mounted) return;
    final id = _phoneRecorder.activeId;
    if (id == null) return;
    await Navigator.push<void>(
      context,
      appPageRoute(
        builder: (_) => QuickRecordingDetailScreen(
          id: id,
          library: _library,
          summaryAccess: widget.summaryAccess,
          recordingSettings: widget.recordingSettings,
          phoneRecorder: _phoneRecorder,
        ),
      ),
    );
  }

  Future<void> _openSettings() async {
    await Navigator.push<void>(
      context,
      appPageRoute(
        builder: (_) =>
            QuickRecordingSettingsScreen(settings: widget.recordingSettings),
      ),
    );
    if (supportsSenseVoice) await _syncAutoSpeakers();
  }

  Future<void> _pickDate(List<DateTime> days) async {
    final today = DateUtils.dateOnly(DateTime.now());
    final last = days.first.isAfter(today) ? days.first : today;
    final selected = _selectedDay ?? days.first;
    final first = days.last;
    final maximum = selected.isAfter(last) ? selected : last;
    var draft = selected.isBefore(first) ? first : selected;
    final result = await showAppModalPopup<({DateTime? day})>(
      context: context,
      builder: (sheet) => CupertinoPopupSurface(
        child: ColoredBox(
          color: IosColors.surface,
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    CupertinoButton(
                      onPressed: () => Navigator.pop(sheet),
                      child: Text(T('i18n.cancel')),
                    ),
                    Expanded(
                      child: Text(
                        T('i18n.quick_filter_date'),
                        textAlign: TextAlign.center,
                        style: CupertinoTheme.of(sheet)
                            .textTheme
                            .navTitleTextStyle
                            .copyWith(
                              inherit: false,
                              color: IosColors.label,
                              decoration: TextDecoration.none,
                            ),
                      ),
                    ),
                    CupertinoButton(
                      onPressed: () => Navigator.pop(sheet, (day: draft)),
                      child: Text(T('i18n.confirm')),
                    ),
                  ],
                ),
                Divider(height: .5, color: IosColors.separator),
                SizedBox(
                  height: (MediaQuery.sizeOf(sheet).height * .5)
                      .clamp(120.0, 216.0)
                      .toDouble(),
                  child: CupertinoDatePicker(
                    mode: CupertinoDatePickerMode.date,
                    initialDateTime: draft,
                    minimumDate: first,
                    maximumDate: maximum,
                    minimumYear: first.year,
                    maximumYear: maximum.year,
                    onDateTimeChanged: (date) =>
                        draft = DateUtils.dateOnly(date),
                  ),
                ),
                if (_selectedDay != null) ...[
                  Divider(height: .5, color: IosColors.separator),
                  CupertinoButton(
                    onPressed: () => Navigator.pop(sheet, (day: null)),
                    child: Text(T('i18n.quick_all_dates')),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    if (mounted && result != null) setState(() => _selectedDay = result.day);
  }

  Widget _recordingList() {
    final byDay = <DateTime, List<QuickRecording>>{};
    for (final recording in _library.recordings) {
      final day = DateUtils.dateOnly(recording.createdAt.toLocal());
      (byDay[day] ??= []).add(recording);
    }
    final days = byDay.keys.toList()..sort((a, b) => b.compareTo(a));
    final selected = _selectedDay;
    final visible = selected == null ? days : [selected];
    final locale = MaterialLocalizations.of(context);

    return Column(
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Semantics(
              hint: T('i18n.quick_filter_date'),
              child: CupertinoButton(
                color: IosColors.surface,
                borderRadius: BorderRadius.circular(12),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                minimumSize: const Size(44, 44),
                onPressed: () => _pickDate(days),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      CupertinoIcons.calendar,
                      size: 17,
                      color: IosColors.blue,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        selected == null
                            ? T('i18n.quick_all_dates')
                            : locale.formatMediumDate(selected),
                        style: TextStyle(
                          color: IosColors.label,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: 11,
                      color: IosColors.secondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: visible.length,
            itemBuilder: (context, index) {
              final day = visible[index];
              final recordings = byDay[day] ?? const <QuickRecording>[];
              final total = recordings.fold(
                0,
                (sum, item) => sum + item.durationMs,
              );
              return IosSection(
                title:
                    '${locale.formatFullDate(day)} · ${F('i18n.quick_daily_stats', [recordings.length, formatRecordingDuration(total)])}',
                children: [
                  if (recordings.isEmpty)
                    const IosRow(
                      title: 'i18n.quick_date_empty',
                      chevron: false,
                    ),
                  for (final item in recordings)
                    IosRow(
                      leading: Icon(
                        CupertinoIcons.waveform,
                        color: IosColors.blue,
                      ),
                      title: locale.formatTimeOfDay(
                        TimeOfDay.fromDateTime(item.createdAt.toLocal()),
                      ),
                      subtitle:
                          '${formatRecordingDuration(item.durationMs)} · ${_status(item)} · ${item.hasAudio ? formatRecordingBytes(item.audioBytes) : T('i18n.quick_audio_deleted_short')}',
                      onTap: () => Navigator.push<void>(
                        context,
                        appPageRoute(
                          builder: (_) => QuickRecordingDetailScreen(
                            id: item.id,
                            library: _library,
                            summaryAccess: widget.summaryAccess,
                            recordingSettings: widget.recordingSettings,
                            phoneRecorder: _phoneRecorder,
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_library, _phoneRecorder]),
    builder: (context, _) => Scaffold(
      backgroundColor: IosColors.background,
      appBar: iosAppBar(
        title: T('i18n.quick_recordings'),
        leading: IosNavButton(
          icon: CupertinoIcons.back,
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          if (supportsSenseVoice && !_phoneRecorder.isActive)
            IosNavButton(
              onPressed: _startPhoneRecording,
              icon: CupertinoIcons.mic_fill,
              tooltip: 'i18n.quick_phone_record_start',
            ),
          IosNavButton(
            onPressed: _openSettings,
            icon: CupertinoIcons.gear,
            tooltip: 'i18n.quick_recording_settings',
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_phoneRecorder.isActive || _phoneRecorder.error != null)
              _PhoneRecordingControlBar(
                recorder: _phoneRecorder,
                library: _library,
                onOpenActive: _phoneRecorder.activeId == null
                    ? null
                    : () => Navigator.push<void>(
                        context,
                        appPageRoute(
                          builder: (_) => QuickRecordingDetailScreen(
                            id: _phoneRecorder.activeId!,
                            library: _library,
                            summaryAccess: widget.summaryAccess,
                            recordingSettings: widget.recordingSettings,
                            phoneRecorder: _phoneRecorder,
                          ),
                        ),
                      ),
              ),
            Expanded(
              child: _library.loading
                  ? const Center(child: CupertinoActivityIndicator())
                  : _library.loadFailed
                  ? Center(
                      child: CupertinoButton(
                        onPressed: _library.refresh,
                        child: Text(T('i18n.quick_recording_retry_load')),
                      ),
                    )
                  : _library.recordings.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              T('i18n.quick_recording_empty'),
                              textAlign: TextAlign.center,
                            ),
                            if (supportsSenseVoice &&
                                !_phoneRecorder.isActive) ...[
                              const SizedBox(height: 16),
                              CupertinoButton.filled(
                                onPressed: _startPhoneRecording,
                                child: Text(T('i18n.quick_phone_record_start')),
                              ),
                            ],
                          ],
                        ),
                      ),
                    )
                  : _recordingList(),
            ),
          ],
        ),
      ),
    ),
  );
}

class QuickRecordingDetailScreen extends StatefulWidget {
  const QuickRecordingDetailScreen({
    super.key,
    required this.id,
    required this.library,
    required this.summaryAccess,
    this.recordingSettings,
    this.cloudClientFactory,
    this.phoneRecorder,
  });

  final String id;
  final QuickRecordingLibrary library;
  final Future<bool> Function() summaryAccess;
  final RecordingSettings? recordingSettings;
  final VoiceClient Function(VoiceProviderConfig voice, String apiKey)?
  cloudClientFactory;
  final QuickRecordingPhoneRecorder? phoneRecorder;

  @override
  State<QuickRecordingDetailScreen> createState() =>
      _QuickRecordingDetailScreenState();
}

class _QuickRecordingDetailScreenState
    extends State<QuickRecordingDetailScreen> {
  final _moreKey = GlobalKey();
  AudioPlayer? _player;
  StreamSubscription<Duration>? _onPosition;
  StreamSubscription<PlayerState>? _onState;
  StreamSubscription<void>? _onComplete;
  ModelApiClient? _client;
  VoiceClient? _voiceClient;
  int? _playingPartIndex;
  int _playheadMs = 0;
  int _playGeneration = 0;
  bool _isPlaying = false;
  bool _isPreparingPlayback = false;
  bool _isSeekingSlider = false;
  bool _skipSilence = true;
  DateTime _lastAutoSkip = DateTime.fromMillisecondsSinceEpoch(0);
  RecordingTextVersion _version = RecordingTextVersion.local;
  bool _userPickedVersion = false;
  _DetailTab _tab = _DetailTab.transcript;
  bool _compareMode = false;
  late Set<RecordingTextVersion> _visibleVersions = supportsSenseVoice
      ? RecordingTextVersion.values.toSet()
      : {
          RecordingTextVersion.local,
          RecordingTextVersion.corrected,
          RecordingTextVersion.cloud,
        };
  bool _editedVisibility = false;
  final _expandedSilence = <int>{};
  _ActiveRecordingJob? _activeJob;
  bool _preparingJob = false;
  String? _jobProgress;
  bool _exporting = false;
  bool _canceled = false;
  String? _error;
  bool _showSettingsShortcut = false;

  RecordingSettings get _settings =>
      widget.recordingSettings ?? RecordingSettings(ChatStore.instance);
  QuickRecordingPhoneRecorder get _phoneRecorder =>
      widget.phoneRecorder ?? QuickRecordingPhoneRecorder.instance;

  AudioPlayer _ensurePlayer() {
    final existing = _player;
    if (existing != null) return existing;
    final player = AudioPlayer();
    _player = player;
    _onPosition = player.onPositionChanged.listen(_handlePositionChanged);
    _onState = player.onPlayerStateChanged.listen((state) {
      if (!mounted) return;
      final playing = state == PlayerState.playing;
      if (_isPlaying != playing) {
        setState(() => _isPlaying = playing);
      }
    });
    _onComplete = player.onPlayerComplete.listen((_) => _handleClipComplete());
    return player;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadVisibleVersions());
    final initial = widget.library.byId(widget.id);
    if (initial != null) {
      if (initial.hasCorrected) {
        _version = RecordingTextVersion.corrected;
      } else if (initial.hasCloud) {
        _version = RecordingTextVersion.cloud;
      } else if (initial.hasQwen) {
        _version = RecordingTextVersion.qwen;
      }
    }
  }

  Future<void> _loadVisibleVersions() async {
    final versions = await _settings.visibleTranscriptVersions();
    if (mounted && !_editedVisibility) {
      setState(() => _visibleVersions = versions);
    }
  }

  void _toggleVersion(RecordingTextVersion version, bool show) {
    setState(() {
      _editedVisibility = true;
      _visibleVersions = {
        for (final item in _visibleVersions)
          if (item != version) item,
        if (show) version,
      };
    });
    unawaited(_settings.saveVisibleTranscriptVersions(_visibleVersions));
  }

  void _ensureVersionVisible(RecordingTextVersion version) {
    _version = version;
    _userPickedVersion = true;
    if (!_visibleVersions.contains(version)) {
      _visibleVersions = {..._visibleVersions, version};
    }
  }

  @override
  void dispose() {
    _canceled = true;
    _client?.cancel();
    _voiceClient?.close();
    unawaited(_onPosition?.cancel());
    unawaited(_onState?.cancel());
    unawaited(_onComplete?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  void _handlePositionChanged(Duration position) {
    if (!mounted || _isSeekingSlider || _isPreparingPlayback) return;
    final recording = widget.library.byId(widget.id);
    final partIndex = _playingPartIndex;
    if (recording == null || partIndex == null) return;
    final part = recording.parts
        .where((item) => item.index == partIndex)
        .firstOrNull;
    if (part == null) return;
    final localMs = position.inMilliseconds.clamp(0, part.durationMs);
    final globalMs = part.offsetMs + localMs;
    if (_skipSilence &&
        _isPlaying &&
        isPositionInSilence(part, localMs) &&
        DateTime.now().difference(_lastAutoSkip).inMilliseconds > 350) {
      _lastAutoSkip = DateTime.now();
      final next = resolveRecordingPosition(
        recording,
        globalMs,
        skipSilence: true,
      );
      if (next == null) {
        unawaited(_stopPlayback(resetPosition: false));
      } else if (next.globalMs > globalMs) {
        unawaited(_seekAndPlay(recording, next));
        return;
      }
    }
    if (_playheadMs != globalMs) {
      setState(() => _playheadMs = globalMs);
    }
  }

  void _handleClipComplete() {
    if (!mounted) return;
    final recording = widget.library.byId(widget.id);
    final current = _playingPartIndex;
    if (recording == null || current == null) {
      setState(() {
        _isPlaying = false;
        _playingPartIndex = null;
      });
      return;
    }
    final part = recording.parts
        .where((item) => item.index == current)
        .firstOrNull;
    final nextStart = part == null ? _playheadMs : part.endMs;
    final next = resolveRecordingPosition(
      recording,
      nextStart,
      skipSilence: _skipSilence,
    );
    if (next == null) {
      setState(() {
        _isPlaying = false;
        _playingPartIndex = null;
        _playheadMs = recording.timelineMs;
      });
      return;
    }
    unawaited(_seekAndPlay(recording, next));
  }

  Future<void> _stopPlayback({bool resetPosition = false}) async {
    _playGeneration++;
    _playingPartIndex = null;
    _isPreparingPlayback = false;
    await _player?.stop();
    if (!mounted) return;
    setState(() {
      _isPlaying = false;
      if (resetPosition) _playheadMs = 0;
    });
  }

  Future<void> _togglePlay(QuickRecording recording) async {
    if (!recording.hasAudio) return;
    if (_isPlaying) {
      await _player?.pause();
      if (mounted) setState(() => _isPlaying = false);
      return;
    }
    final startFrom = _playheadMs >= recording.timelineMs ? 0 : _playheadMs;
    final target = resolveRecordingPosition(
      recording,
      startFrom,
      skipSilence: _skipSilence,
    );
    if (target == null) {
      final wrapped = resolveRecordingPosition(
        recording,
        0,
        skipSilence: _skipSilence,
      );
      if (wrapped == null) {
        setState(() => _error = T('i18n.quick_recording_play_failed'));
        return;
      }
      await _seekAndPlay(recording, wrapped);
      return;
    }
    await _seekAndPlay(recording, target);
  }

  Future<void> _playPart(
    QuickRecording recording,
    QuickRecordingPart part, {
    bool respectSkipSilence = true,
  }) async {
    if (!part.hasAudio) return;
    if (_playingPartIndex == part.index && _isPlaying) {
      await _player?.pause();
      if (mounted) setState(() => _isPlaying = false);
      return;
    }
    final target =
        resolveRecordingPosition(
          recording,
          part.offsetMs,
          skipSilence: respectSkipSilence && _skipSilence,
        ) ??
        RecordingSeekTarget(part: part, localMs: 0, globalMs: part.offsetMs);
    await _seekAndPlay(recording, target);
  }

  Future<void> _seekToTimeline(QuickRecording recording, int globalMs) async {
    final target = resolveRecordingPosition(
      recording,
      globalMs,
      skipSilence: _skipSilence,
    );
    if (target == null) {
      await _stopPlayback(resetPosition: false);
      return;
    }
    if (_isPlaying) {
      await _seekAndPlay(recording, target);
    } else {
      setState(() => _playheadMs = target.globalMs);
    }
  }

  Future<void> _seekAndPlay(
    QuickRecording recording,
    RecordingSeekTarget target,
  ) async {
    final generation = ++_playGeneration;
    final player = _ensurePlayer();
    final source = player.source;
    final canSeekLoadedPart =
        source is DeviceFileSource &&
        source.path == target.part.path &&
        (player.state == PlayerState.playing ||
            player.state == PlayerState.paused);
    _isPreparingPlayback = true;
    setState(() {
      _error = null;
      _showSettingsShortcut = false;
      _playingPartIndex = target.part.index;
      _playheadMs = target.globalMs;
    });
    try {
      if (canSeekLoadedPart) {
        await player.seek(Duration(milliseconds: target.localMs));
        if (!mounted || generation != _playGeneration) return;
        await player.resume();
      } else {
        await player.stop();
        if (!mounted || generation != _playGeneration) return;
        await player.play(
          DeviceFileSource(target.part.path),
          position: target.localMs > 0
              ? Duration(milliseconds: target.localMs)
              : null,
        );
      }
      if (mounted && generation == _playGeneration) {
        setState(() => _isPlaying = true);
      }
    } on Exception {
      if (mounted && generation == _playGeneration) {
        setState(() {
          _isPlaying = false;
          _playingPartIndex = null;
          _error = T('i18n.quick_recording_play_failed');
        });
      }
    } finally {
      if (generation == _playGeneration) _isPreparingPlayback = false;
    }
  }

  Future<RangeValues?> _chooseRange(
    QuickRecording recording,
    String title,
    String description,
    String actionLabel, {
    List<QuickRecordingPart>? wholeClips,
  }) {
    final maxValue =
        wholeClips?.length.toDouble() ??
        (recording.timelineMs > 0 ? recording.timelineMs.toDouble() : 1.0);
    var selection = RangeValues(0, maxValue);
    RangeValues selectedTimes() {
      if (wholeClips == null) return selection;
      final start = selection.start.round();
      final end = selection.end.round();
      if (start == end) {
        final boundary = start == wholeClips.length
            ? wholeClips.last.endMs.toDouble()
            : wholeClips[start].offsetMs.toDouble();
        return RangeValues(boundary, boundary);
      }
      return RangeValues(
        wholeClips[start].offsetMs.toDouble(),
        wholeClips[end - 1].endMs.toDouble(),
      );
    }

    return showCupertinoDialog<RangeValues>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, setDialog) => CupertinoAlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(description),
              const SizedBox(height: 8),
              if (wholeClips?.length != 1)
                for (final start in [true, false]) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        T(
                          start
                              ? 'i18n.quick_range_start'
                              : 'i18n.quick_range_end',
                        ),
                      ),
                      Text(
                        _clipTime(
                          (start ? selectedTimes().start : selectedTimes().end)
                              .round(),
                        ),
                      ),
                    ],
                  ),
                  IosSlider(
                    label: start
                        ? 'i18n.quick_range_start'
                        : 'i18n.quick_range_end',
                    max: maxValue,
                    value: start ? selection.start : selection.end,
                    divisions: wholeClips?.length,
                    onChanged: (value) => setDialog(() {
                      selection = start
                          ? RangeValues(
                              value.clamp(0.0, selection.end),
                              selection.end,
                            )
                          : RangeValues(
                              selection.start,
                              value.clamp(selection.start, maxValue),
                            );
                    }),
                  ),
                ]
              else
                Text(
                  '${_clipTime(selectedTimes().start.round())} – ${_clipTime(selectedTimes().end.round())}',
                ),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog),
              child: Text(T('i18n.cancel')),
            ),
            CupertinoDialogAction(
              onPressed: selection.end > selection.start
                  ? () => Navigator.pop(dialog, selection)
                  : null,
              child: Text(actionLabel),
            ),
          ],
        ),
      ),
    );
  }

  Future<(ProviderConfig, String, String)?> _resolveTextModel(
    RecordingTask task,
  ) async {
    final resolved = await _settings.textModel(task);
    if (!mounted || _canceled) return null;
    if (resolved == null) {
      setState(() {
        _error = T('i18n.quick_recording_choose_model');
        _showSettingsShortcut = true;
      });
      return null;
    }
    final (provider, model) = resolved;
    final key = await _settings.store.apiKey(provider.id);
    if (!mounted || _canceled) return null;
    if (model.trim().isEmpty || key == null || key.trim().isEmpty) {
      setState(() {
        _error = T('i18n.quick_recording_choose_model');
        _showSettingsShortcut = true;
      });
      return null;
    }
    return (provider, model, key);
  }

  Future<void> _summarize(
    QuickRecording recording,
    RecordingTextVersion version,
  ) async {
    if (_activeJob != null || _preparingJob) return;
    setState(() {
      _preparingJob = true;
      _jobProgress = null;
      _canceled = false;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      final resolved = await _resolveTextModel(RecordingTask.summary);
      if (resolved == null) return;
      final (provider, model, key) = resolved;
      final includesFallback = recording.parts.any(
        (part) =>
            !part.hasText(version) &&
            (part.textForSummary(version)?.trim().isNotEmpty ?? false),
      );
      final scope = F('i18n.quick_recording_summary_scope', [
        recordingVersionLabel(version),
        '${provider.name} · $model',
      ]);
      final range = await _chooseRange(
        recording,
        T('i18n.quick_recording_ai_summary'),
        includesFallback
            ? '$scope\n${T('i18n.quick_summary_version_fallback')}'
            : scope,
        T('i18n.quick_recording_generate_summary'),
      );
      if (range == null || !mounted || _canceled) return;
      final chosen = recording.parts
          .where(
            (part) =>
                (part.textForSummary(version)?.trim().isNotEmpty ?? false) &&
                part.offsetMs < range.end &&
                part.endMs > range.start,
          )
          .toList();
      if (chosen.isEmpty) {
        setState(() => _error = T('i18n.quick_recording_no_text_in_range'));
        return;
      }
      final transcript = chosen
          .map(
            (part) =>
                '[${formatRecordingDuration(part.offsetMs)}] ${part.textForSummary(version)!.trim()}',
          )
          .join('\n');
      if (!await widget.summaryAccess() || !mounted || _canceled) return;
      setState(() {
        _preparingJob = false;
        _activeJob = _ActiveRecordingJob.summary;
      });
      final startMs = chosen.first.offsetMs;
      final endMs = chosen.last.endMs;
      final fingerprint = quickRecordingSummaryFingerprint(
        recording,
        startMs,
        endMs,
        version,
      );
      final text = await summarizeQuickRecording(
        transcript: transcript,
        provider: provider,
        model: model,
        apiKey: key,
        canceled: () => _canceled || !mounted,
        clientChanged: (client) => _client = client,
      );
      if (!mounted || _canceled) return;
      await widget.library.saveSummary(
        recording.id,
        QuickRecordingSummary(
          text,
          model,
          startMs,
          endMs,
          version: version,
          fingerprint: fingerprint,
        ),
      );
    } on ApiException catch (error) {
      if (mounted && !_canceled) setState(() => _error = error.message);
    } on Exception {
      if (mounted && !_canceled) {
        setState(() => _error = T('i18n.quick_recording_summary_failed'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _preparingJob = false;
          _activeJob = null;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _correct(QuickRecording recording) async {
    if (_activeJob != null || _preparingJob) return;
    setState(() {
      _preparingJob = true;
      _jobProgress = null;
      _canceled = false;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      final resolved = await _resolveTextModel(RecordingTask.correction);
      if (resolved == null) return;
      final (provider, model, key) = resolved;
      final range = await _chooseRange(
        recording,
        T('i18n.quick_correct_text'),
        F('i18n.quick_correction_scope', [model]),
        T('i18n.quick_correct_text'),
      );
      if (range == null || !mounted || _canceled) return;
      final chosen = recording.parts
          .where(
            (part) =>
                part.correctionSource != null &&
                part.offsetMs < range.end &&
                part.endMs > range.start,
          )
          .toList();
      if (chosen.isEmpty) {
        setState(() => _error = T('i18n.quick_correction_no_speech'));
        return;
      }
      if (!await widget.summaryAccess() || !mounted || _canceled) return;
      setState(() {
        _preparingJob = false;
        _activeJob = _ActiveRecordingJob.correction;
      });
      await correctQuickRecording(
        parts: chosen,
        provider: provider,
        model: model,
        apiKey: key,
        canceled: () => _canceled || !mounted,
        clientChanged: (client) => _client = client,
        save: (batch) => widget.library.saveEdition(
          recording.id,
          RecordingTextVersion.corrected,
          batch,
        ),
        onProgress: (done, total) {
          if (mounted && !_canceled) {
            setState(
              () => _jobProgress = F('i18n.quick_correction_progress', [
                done,
                total,
              ]),
            );
          }
        },
      );
      if (mounted && !_canceled) {
        setState(() {
          _ensureVersionVisible(RecordingTextVersion.corrected);
        });
      }
    } on ApiException catch (error) {
      if (mounted && !_canceled) {
        setState(() {
          _error = error.message;
          _showSettingsShortcut = true;
        });
      }
    } on Exception {
      if (mounted && !_canceled) {
        setState(() => _error = T('i18n.quick_correction_failed'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _preparingJob = false;
          _activeJob = null;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _cloudRetranscribe(QuickRecording recording) async {
    if (_activeJob != null || _preparingJob || !recording.hasAudio) return;
    setState(() {
      _preparingJob = true;
      _jobProgress = null;
      _canceled = false;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      var voice = await _settings.cloudVoice();
      if (!mounted || _canceled) return;
      if (voice == null) {
        final services = await _settings.cloudProviders();
        if (!mounted || _canceled) return;
        final choice = await chooseRecordingCloudVoice(context, services);
        if (choice == null || choice.voice == null || !mounted || _canceled) {
          return;
        }
        voice = choice.voice!;
        await _settings.saveCloudVoice(voice);
      }
      final key = await _settings.store.voiceApiKey(voice);
      if (!mounted || _canceled) return;
      if (key == null || key.trim().isEmpty) {
        setState(() {
          _error = T('i18n.quick_cloud_key_missing');
          _showSettingsShortcut = true;
        });
        return;
      }
      final label = recordingCloudVoiceLabel(voice);
      final clips = recording.parts
          .where((part) => part.hasAudio && !part.isPureSilence)
          .toList();
      if (clips.isEmpty) {
        setState(() => _error = T('i18n.quick_cloud_no_audio'));
        return;
      }
      final range = await _chooseRange(
        recording,
        T('i18n.quick_cloud_retranscribe'),
        F('i18n.quick_cloud_scope', [label]),
        T('i18n.quick_cloud_retranscribe'),
        wholeClips: clips,
      );
      if (range == null || !mounted || _canceled) return;
      final targets = clips.sublist(range.start.round(), range.end.round());
      final uploadMs = targets.fold(
        0,
        (total, part) => total + part.durationMs,
      );
      final intervals = <(int, int)>[];
      for (final part in targets) {
        if (intervals.isNotEmpty && intervals.last.$2 == part.offsetMs) {
          intervals.last = (intervals.last.$1, part.endMs);
        } else {
          intervals.add((part.offsetMs, part.endMs));
        }
      }
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(T('i18n.quick_cloud_confirm_title')),
          content: Text(
            F('i18n.quick_cloud_confirm_body', [
              label,
              _clipTime(uploadMs),
              targets.length,
              intervals
                  .map(
                    (interval) =>
                        '${_clipTime(interval.$1)} – ${_clipTime(interval.$2)}',
                  )
                  .join('\n'),
            ]),
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(T('i18n.cancel')),
            ),
            CupertinoDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(T('i18n.quick_cloud_confirm_action')),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || _canceled) return;
      if (!await widget.summaryAccess() || !mounted || _canceled) return;
      setState(() {
        _preparingJob = false;
        _activeJob = _ActiveRecordingJob.cloud;
      });
      await cloudTranscribeQuickRecording(
        parts: targets,
        voice: voice,
        apiKey: key,
        loadPcm: (index) => widget.library.audioSamples(recording.id, index),
        canceled: () => _canceled || !mounted,
        clientChanged: (client) => _voiceClient = client,
        onProgress: (done, total) {
          if (mounted && !_canceled) {
            setState(
              () =>
                  _jobProgress = F('i18n.quick_cloud_progress', [done, total]),
            );
          }
        },
        save: (batch) => widget.library.saveEdition(
          recording.id,
          RecordingTextVersion.cloud,
          batch,
        ),
        saveFailure: (index) =>
            widget.library.saveCloudFailure(recording.id, index),
        clientFactory: widget.cloudClientFactory,
      );
      if (mounted && !_canceled) {
        setState(() {
          _ensureVersionVisible(RecordingTextVersion.cloud);
        });
      }
    } on VoiceException catch (error) {
      if (mounted && !_canceled) setState(() => _error = error.message);
    } on ApiException catch (error) {
      if (mounted && !_canceled) setState(() => _error = error.message);
    } on Exception {
      if (mounted && !_canceled) {
        setState(() => _error = T('i18n.quick_cloud_failed'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _preparingJob = false;
          _activeJob = null;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _qwenRetranscribe(QuickRecording recording) async {
    if (_activeJob != null || _preparingJob || !recording.hasAudio) return;
    setState(() {
      _preparingJob = true;
      _jobProgress = null;
      _canceled = false;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      var installed = false;
      try {
        installed = await SystemVoice.isQwenInstalled();
      } on VoiceException {
        installed = false;
      }
      if (!mounted || _canceled) return;
      if (!installed) {
        await promptOfflineModelVoiceSettings(context, [
          T('i18n.offline_model_qwen_title'),
        ]);
        return;
      }
      final range = await _chooseRange(
        recording,
        T('i18n.quick_qwen_retranscribe'),
        T('i18n.quick_qwen_scope'),
        T('i18n.quick_qwen_retranscribe'),
      );
      if (range == null || !mounted || _canceled) return;
      final targets = recording.parts
          .where(
            (part) =>
                part.hasAudio &&
                !part.isPureSilence &&
                part.offsetMs < range.end &&
                part.endMs > range.start,
          )
          .toList();
      if (targets.isEmpty) {
        setState(() => _error = T('i18n.quick_cloud_no_audio'));
        return;
      }
      var currentRecording = recording;
      if (currentRecording.canTranscribeSpeakers &&
          !currentRecording.hasSpeakerSegments) {
        final statuses = await SystemVoice.offlineModelStatuses();
        if (!mounted || _canceled) return;
        var autoSpeakers = true;
        try {
          autoSpeakers = await _settings.autoIdentifySpeakers();
        } catch (_) {}
        if (!mounted || _canceled) return;
        if (statuses[OfflineModelPack.speakers]?.installed == true &&
            autoSpeakers) {
          setState(() {
            _preparingJob = false;
            _activeJob = _ActiveRecordingJob.qwen;
            _jobProgress = T('i18n.quick_speakers_analyzing');
          });
          await widget.library.ensureSpeakerSegments(currentRecording.id);
          if (!mounted || _canceled) return;
          currentRecording =
              widget.library.byId(currentRecording.id) ?? currentRecording;
        }
      }
      if (!_visibleVersions.contains(RecordingTextVersion.qwen)) {
        _editedVisibility = true;
        _visibleVersions = {..._visibleVersions, RecordingTextVersion.qwen};
        unawaited(_settings.saveVisibleTranscriptVersions(_visibleVersions));
      }
      setState(() {
        _preparingJob = false;
        _activeJob = _ActiveRecordingJob.qwen;
        _jobProgress = null;
      });
      if (currentRecording.hasSpeakerSegments) {
        final qwenTargets = currentRecording.parts
            .where(
              (part) =>
                  part.hasAudio &&
                  !part.isPureSilence &&
                  part.offsetMs < range.end &&
                  part.endMs > range.start,
            )
            .toList();
        if (qwenTargets.isEmpty) {
          setState(() => _error = T('i18n.quick_cloud_no_audio'));
          return;
        }
        var done = 0;
        if (mounted && !_canceled) {
          setState(
            () => _jobProgress = F('i18n.quick_qwen_progress', [
              done,
              qwenTargets.length,
            ]),
          );
        }
        for (final part in qwenTargets) {
          if (_canceled || !mounted) {
            throw ApiException(T('i18n.reply_stopped'));
          }
          final segments = currentRecording.speakerSegmentsForPart(part.index);
          final turns = segments.isEmpty
              ? const <RecordingSpeakerTurn>[]
              : await widget.library.transcribeClipSegments(
                  currentRecording.id,
                  part.index,
                  segments: segments,
                  model: qwenVoiceId,
                );
          if (_canceled || !mounted) {
            throw ApiException(T('i18n.reply_stopped'));
          }
          await widget.library.saveSpeakerTurns(
            currentRecording.id,
            RecordingTextVersion.qwen,
            part.index,
            turns ?? const [],
          );
          done++;
          if (mounted && !_canceled) {
            setState(
              () => _jobProgress = F('i18n.quick_qwen_progress', [
                done,
                qwenTargets.length,
              ]),
            );
          }
        }
      } else {
        await qwenTranscribeQuickRecording(
          parts: targets,
          transcribe: (index) => widget.library.transcribeClip(
            currentRecording.id,
            index,
            model: qwenVoiceId,
          ),
          canceled: () => _canceled || !mounted,
          onProgress: (done, total) {
            if (mounted && !_canceled) {
              setState(
                () =>
                    _jobProgress = F('i18n.quick_qwen_progress', [done, total]),
              );
            }
          },
          save: (batch) => widget.library.saveEdition(
            currentRecording.id,
            RecordingTextVersion.qwen,
            batch,
          ),
        );
      }
      if (mounted && !_canceled) {
        setState(() {
          _ensureVersionVisible(RecordingTextVersion.qwen);
        });
      }
    } on VoiceException catch (error) {
      if (mounted && !_canceled) setState(() => _error = error.message);
    } on ApiException catch (error) {
      if (mounted && !_canceled) setState(() => _error = error.message);
    } on PlatformException {
      if (mounted && !_canceled) {
        setState(() => _error = T('i18n.quick_qwen_failed'));
      }
    } on Exception {
      if (mounted && !_canceled) {
        setState(() => _error = T('i18n.quick_qwen_failed'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _preparingJob = false;
          _activeJob = null;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _shareAudio(QuickRecording recording) async {
    if (_exporting || !recording.hasAudio) return;
    setState(() {
      _exporting = true;
      _error = null;
    });
    String? exportedPath;
    try {
      exportedPath = await widget.library.exportAudio(recording.id);
      if (!mounted || exportedPath == null) {
        if (mounted) setState(() => _error = T('i18n.quick_share_failed'));
        return;
      }
      final box = _moreKey.currentContext?.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(exportedPath, mimeType: 'audio/mp4')],
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } on Exception {
      if (mounted) setState(() => _error = T('i18n.quick_share_failed'));
    } finally {
      if (exportedPath != null) {
        try {
          await File(exportedPath).delete();
        } on FileSystemException {
          // Temporary export cleanup is best-effort.
        }
      }
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _deleteOriginalAudio(QuickRecording recording) async {
    if (!recording.canDeleteAudio) {
      await showCupertinoDialog<void>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(T('i18n.quick_delete_audio')),
          content: Text(T('i18n.quick_delete_audio_wait')),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog),
              child: Text(T('i18n.ok')),
            ),
          ],
        ),
      );
      return;
    }
    final size = formatRecordingBytes(recording.audioBytes);
    final baseHint = F('i18n.quick_delete_audio_hint', [size]);
    final extra = recording.untranscribedCount > 0
        ? '\n\n${F('i18n.quick_delete_audio_untranscribed', [recording.untranscribedCount])}'
        : '';
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(T('i18n.quick_delete_audio')),
        content: Text('$baseHint$extra'),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(T('i18n.cancel')),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(T('i18n.delete')),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    try {
      await _stopPlayback(resetPosition: true);
      await widget.library.deleteAudio(recording.id);
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_recording_retry_load'));
      }
    }
  }

  Future<void> _deleteRecording() async {
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(T('i18n.quick_recording_delete')),
        content: Text(T('i18n.quick_recording_delete_hint')),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(T('i18n.cancel')),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(T('i18n.delete')),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    try {
      await _stopPlayback(resetPosition: true);
      await widget.library.delete(widget.id);
      if (mounted) Navigator.pop(context);
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_recording_retry_load'));
      }
    }
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showIosNotice(context, 'i18n.copied');
  }

  void _openFullTranscript(
    QuickRecording recording,
    RecordingTextVersion activeVersion,
  ) {
    Navigator.push<void>(
      context,
      appPageRoute(
        builder: (_) => QuickRecordingTranscriptScreen(
          id: recording.id,
          library: widget.library,
          initialVersion: activeVersion,
        ),
      ),
    );
  }

  Future<void> _showMoreMenu(QuickRecording recording) async {
    final choice = await showAppModalPopup<String>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        message: recording.hasAudio
            ? Text(
                F('i18n.quick_audio_size', [
                  formatRecordingBytes(recording.audioBytes),
                ]),
              )
            : null,
        actions: [
          if (recording.hasAudio)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'share'),
              child: Text(T('i18n.quick_share_audio')),
            ),
          if (recording.hasAudio)
            CupertinoActionSheetAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(sheet, 'delete_audio'),
              child: Text(T('i18n.quick_delete_audio')),
            ),
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(sheet, 'delete'),
            child: Text(T('i18n.quick_recording_delete')),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'share':
        await _shareAudio(recording);
      case 'delete_audio':
        await _deleteOriginalAudio(recording);
      case 'delete':
        await _deleteRecording();
    }
  }

  List<RecordingTextVersion> _presentVersions(QuickRecording recording) => [
    if (recording.parts.isNotEmpty) RecordingTextVersion.local,
    if (recording.hasQwen) RecordingTextVersion.qwen,
    if (recording.hasCorrected) RecordingTextVersion.corrected,
    if (recording.hasCloud || recording.parts.any((part) => part.cloudFailed))
      RecordingTextVersion.cloud,
  ];

  RecordingTextVersion _effectiveVersion(QuickRecording recording) {
    final present = _presentVersions(recording);
    if (_userPickedVersion && present.contains(_version)) return _version;
    if (recording.hasCorrected) return RecordingTextVersion.corrected;
    if (recording.hasCloud) return RecordingTextVersion.cloud;
    if (recording.hasQwen) return RecordingTextVersion.qwen;
    return RecordingTextVersion.local;
  }

  RecordingTextVersion? _summaryVersion(
    QuickRecording recording,
    RecordingTextVersion activeVersion,
  ) => [activeVersion, ..._presentVersions(recording)]
      .where((version) => recording.parts.any((part) => part.hasText(version)))
      .firstOrNull;

  String _appBarSubtitle(QuickRecording recording) {
    final isRecording = recording.phase == QuickRecordingPhase.recording;
    final parts = <String>[
      isRecording
          ? '${_status(recording)} · ${F('i18n.quick_recording_synced_duration', [formatRecordingDuration(recording.durationMs)])}'
          : '${_status(recording)} · ${formatRecordingDuration(recording.durationMs)}',
      if (recording.speakerCount > 0 && recording.hasLocalSpeakers)
        F('i18n.quick_speakers_detected', [recording.speakerCount]),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.library, _phoneRecorder]),
    builder: (context, _) {
      final recording = widget.library.byId(widget.id);
      final activeVersion = recording == null
          ? RecordingTextVersion.local
          : _effectiveVersion(recording);
      final copyText = recording == null
          ? ''
          : _tab == _DetailTab.summary
          ? (recording.summary?.text.trim() ?? '')
          : formatQuickRecordingCopyText(recording, activeVersion);
      return Scaffold(
        backgroundColor: IosColors.background,
        appBar: iosAppBar(
          title: recording == null
              ? T('i18n.quick_recordings')
              : _detailDate(context, recording.createdAt),
          titleWidget: recording == null
              ? null
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _detailDate(context, recording.createdAt),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: IosColors.label,
                      ),
                    ),
                    Text(
                      _appBarSubtitle(recording),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.normal,
                        color: IosColors.secondary,
                      ),
                    ),
                  ],
                ),
          leading: IosNavButton(
            icon: CupertinoIcons.back,
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            if (recording != null) ...[
              IosNavButton(
                tooltip: _tab == _DetailTab.summary
                    ? 'i18n.copy'
                    : 'i18n.quick_copy_full_text',
                icon: CupertinoIcons.doc_on_doc,
                onPressed: copyText.isEmpty ? null : () => _copyText(copyText),
              ),
              IosNavButton(
                key: _moreKey,
                onPressed: _activeJob != null || _preparingJob || _exporting
                    ? null
                    : () => _showMoreMenu(recording),
                icon: CupertinoIcons.ellipsis_circle,
                tooltip: 'i18n.quick_more_actions',
              ),
            ],
          ],
        ),
        body: recording == null
            ? const SizedBox.shrink()
            : _body(recording, activeVersion),
      );
    },
  );

  Future<void> _retryTranscript(String id) async {
    final statuses = await SystemVoice.offlineModelStatuses();
    if (!mounted) return;
    if (statuses[OfflineModelPack.senseVoice]?.installed != true) {
      await promptOfflineModelVoiceSettings(context, [
        T('i18n.offline_model_sensevoice_title'),
      ]);
      return;
    }
    widget.library.retry(id);
  }

  Future<void> _identifySpeakers(QuickRecording recording) async {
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
    widget.library.identifySpeakersNow(recording.id);
  }

  Widget _body(QuickRecording recording, RecordingTextVersion activeVersion) {
    final timeline = buildQuickRecordingTimeline(recording);
    final present = _presentVersions(recording);
    final canCorrect = recording.parts.any(
      (part) => part.correctionSource != null,
    );
    final summaryVersion = _summaryVersion(recording, activeVersion);
    final transcribing = widget.library.transcribing?.$1 == recording.id;
    final diarizing = widget.library.diarizingId == recording.id;
    final speakerTranscribing =
        widget.library.speakerTranscribing?.$1 == recording.id;
    final retry = widget.library.needsRetry(recording.id);
    final speakerRetry = widget.library.needsSpeakerRetry(recording.id);
    final busy = _activeJob != null || _preparingJob;

    return SafeArea(
      bottom: !recording.hasAudio,
      child: Column(
        children: [
          if (_phoneRecorder.isActive &&
              _phoneRecorder.activeId == recording.id)
            _PhoneRecordingControlBar(
              recorder: _phoneRecorder,
              library: widget.library,
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: SizedBox(
              width: double.infinity,
              child: CupertinoSlidingSegmentedControl<_DetailTab>(
                groupValue: _tab,
                children: {
                  _DetailTab.transcript: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Text(T('i18n.quick_tab_transcript')),
                  ),
                  _DetailTab.summary: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Text(T('i18n.quick_recording_ai_summary')),
                  ),
                },
                onValueChanged: (value) {
                  if (value != null) setState(() => _tab = value);
                },
              ),
            ),
          ),
          _statusBanner(
            recording: recording,
            transcribing: transcribing,
            diarizing: diarizing,
            speakerTranscribing: speakerTranscribing,
            retry: retry,
            speakerRetry: speakerRetry,
          ),
          Expanded(
            child: _tab == _DetailTab.transcript
                ? _transcriptTab(
                    recording: recording,
                    timeline: timeline,
                    present: present,
                    activeVersion: activeVersion,
                    readableVersion: summaryVersion,
                    canCorrect: canCorrect,
                    transcribing: transcribing,
                    busy: busy,
                    diarizing: diarizing,
                    speakerTranscribing: speakerTranscribing,
                  )
                : _summaryTab(
                    recording: recording,
                    activeVersion: activeVersion,
                    summaryVersion: summaryVersion,
                    waitingForText: transcribing || recording.waitingForWatch,
                    busy: busy,
                  ),
          ),
          if (recording.hasAudio) _playerBar(recording),
        ],
      ),
    );
  }

  String _activeJobTitle() => switch (_activeJob) {
    _ActiveRecordingJob.summary => T('i18n.quick_recording_generate_summary'),
    _ActiveRecordingJob.correction => T('i18n.quick_correct_text'),
    _ActiveRecordingJob.qwen => T('i18n.quick_qwen_retranscribe'),
    _ActiveRecordingJob.cloud => T('i18n.quick_cloud_retranscribe'),
    null => T('i18n.quick_recording_ai_summary'),
  };

  Widget _statusBanner({
    required QuickRecording recording,
    required bool transcribing,
    required bool diarizing,
    required bool speakerTranscribing,
    required bool retry,
    required bool speakerRetry,
  }) {
    final isRecording = recording.phase == QuickRecordingPhase.recording;
    final showBackgroundWork =
        isRecording ||
        recording.waitingForWatch ||
        transcribing ||
        diarizing ||
        speakerTranscribing;
    final backgroundPrimary = diarizing
        ? T('i18n.quick_speakers_analyzing')
        : speakerTranscribing
        ? F('i18n.quick_speakers_progress', [
            recording.speakerLocalDoneCount,
            recording.speakerPartTotal,
          ])
        : transcribing
        ? F('i18n.quick_recording_progress', [
            recording.transcribedCount,
            recording.parts.length,
          ])
        : recording.waitingForWatch
        ? F('i18n.quick_recording_waiting_parts', [
            recording.parts.length,
            recording.expectedCount,
          ])
        : T('i18n.quick_recording_sync_hint');
    final showSyncHint =
        isRecording &&
        (diarizing ||
            speakerTranscribing ||
            transcribing ||
            recording.waitingForWatch);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!recording.hasAudio && recording.parts.isNotEmpty)
          _audioRemovedBanner(),
        if (_activeJob != null)
          _bannerContainer(
            leading: const CupertinoActivityIndicator(),
            title: _jobProgress ?? _activeJobTitle(),
            subtitle: _jobProgress == null ? null : _activeJobTitle(),
            trailing: CupertinoButton(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: const Size(44, 28),
              onPressed: _cancelActiveJob,
              child: Text(
                T('i18n.cancel'),
                style: TextStyle(fontSize: 13, color: IosColors.destructive),
              ),
            ),
          )
        else if (showBackgroundWork)
          _bannerContainer(
            leading: transcribing || diarizing || speakerTranscribing
                ? const CupertinoActivityIndicator()
                : isRecording
                ? Icon(CupertinoIcons.waveform, size: 16, color: IosColors.blue)
                : const Icon(
                    CupertinoIcons.arrow_2_circlepath,
                    size: 16,
                    color: Colors.orange,
                  ),
            title: backgroundPrimary,
            subtitle: showSyncHint
                ? T('i18n.quick_recording_sync_hint')
                : transcribing && !diarizing && !speakerTranscribing
                ? 'SenseVoiceSmall'
                : null,
          ),
        if (retry)
          _bannerContainer(
            leading: Icon(
              CupertinoIcons.exclamationmark_circle,
              size: 16,
              color: Colors.orange,
            ),
            title: T('i18n.quick_recording_retry_transcript'),
            onTap: () => _retryTranscript(recording.id),
          )
        else if (speakerRetry)
          _bannerContainer(
            leading: Icon(
              CupertinoIcons.exclamationmark_circle,
              size: 16,
              color: Colors.orange,
            ),
            title: T('i18n.quick_speakers_retry'),
            onTap: () => widget.library.retrySpeakers(recording.id),
          ),
        if (_error case final error?)
          _bannerContainer(
            leading: Icon(
              CupertinoIcons.exclamationmark_triangle,
              size: 16,
              color: IosColors.destructive,
            ),
            title: error,
            titleColor: IosColors.label,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_showSettingsShortcut)
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    minimumSize: const Size(44, 28),
                    onPressed: () => Navigator.push<void>(
                      context,
                      appPageRoute(
                        builder: (_) => QuickRecordingSettingsScreen(
                          settings: widget.recordingSettings,
                        ),
                      ),
                    ),
                    child: Text(
                      T('i18n.quick_open_settings'),
                      style: TextStyle(fontSize: 12, color: IosColors.blue),
                    ),
                  ),
                CupertinoButton(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(28, 28),
                  onPressed: () => setState(() {
                    _error = null;
                    _showSettingsShortcut = false;
                  }),
                  child: Icon(
                    CupertinoIcons.xmark,
                    size: 14,
                    color: IosColors.secondary,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _bannerContainer({
    required Widget leading,
    required String title,
    String? subtitle,
    Widget? trailing,
    VoidCallback? onTap,
    Color? titleColor,
  }) {
    final row = Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: IosColors.surface,
        border: Border(
          bottom: BorderSide(color: IosColors.separator, width: .5),
        ),
      ),
      child: Row(
        children: [
          leading,
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    color: titleColor ?? IosColors.secondary,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 11, color: IosColors.secondary),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing],
        ],
      ),
    );
    return onTap == null
        ? row
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: row,
          );
  }

  Widget _transcriptTab({
    required QuickRecording recording,
    required List<QuickTimelineItem> timeline,
    required List<RecordingTextVersion> present,
    required RecordingTextVersion activeVersion,
    required RecordingTextVersion? readableVersion,
    required bool canCorrect,
    required bool transcribing,
    required bool busy,
    required bool diarizing,
    required bool speakerTranscribing,
  }) {
    final canCompare = present.length >= 2;
    final hasAnyOptimizeAction = canCorrect || recording.hasAudio;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canCompare || readableVersion != null || hasAnyOptimizeAction)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (canCompare) ...[
                  for (final version in present)
                    _versionPill(present, version, activeVersion),
                  _toolbarActionPill(
                    label: T('i18n.quick_compare_versions'),
                    selected: _compareMode,
                    onPressed: () {
                      setState(() {
                        _compareMode = !_compareMode;
                        if (_compareMode) {
                          final visibleInPresent = present
                              .where(_visibleVersions.contains)
                              .toList();
                          if (visibleInPresent.length < 2) {
                            _visibleVersions = {
                              ..._visibleVersions,
                              activeVersion,
                              present.firstWhere(
                                (item) => item != activeVersion,
                              ),
                            };
                          }
                        }
                      });
                    },
                  ),
                ] else if (readableVersion != null) ...[
                  Text(
                    recordingVersionLabel(activeVersion),
                    style: TextStyle(fontSize: 13, color: IosColors.secondary),
                  ),
                ],
                if (readableVersion != null)
                  _toolbarActionPill(
                    icon: CupertinoIcons.doc_text,
                    label: T('i18n.quick_full_transcript'),
                    selected: false,
                    onPressed: () =>
                        _openFullTranscript(recording, readableVersion),
                  ),
                if (hasAnyOptimizeAction)
                  _toolbarActionPill(
                    icon: CupertinoIcons.wand_stars,
                    label: T('i18n.quick_optimize_transcript'),
                    selected: false,
                    onPressed: busy
                        ? null
                        : () => _showOptimizeSheet(
                            recording: recording,
                            canCorrect: canCorrect,
                            waitingForText:
                                transcribing || recording.waitingForWatch,
                            diarizing: diarizing,
                            speakerTranscribing: speakerTranscribing,
                          ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.only(top: 4, bottom: 16),
            itemCount: timeline.length,
            itemBuilder: (context, index) => _timelineRow(
              recording,
              timeline[index],
              present,
              activeVersion,
              transcribing: transcribing,
            ),
          ),
        ),
      ],
    );
  }

  Widget _versionPill(
    List<RecordingTextVersion> present,
    RecordingTextVersion version,
    RecordingTextVersion activeVersion,
  ) {
    final selected = _compareMode
        ? _visibleVersions.contains(version)
        : version == activeVersion;
    final visibleCount = present.where(_visibleVersions.contains).length;
    return Semantics(
      selected: selected,
      child: CupertinoButton(
        minimumSize: const Size(36, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        color: selected
            ? IosColors.blue.withValues(alpha: .14)
            : IosColors.surface,
        disabledColor: IosColors.blue.withValues(alpha: .14),
        borderRadius: BorderRadius.circular(12),
        onPressed: _compareMode
            ? (selected && visibleCount <= 1
                  ? null
                  : () => _toggleVersion(version, !selected))
            : () => setState(() {
                _version = version;
                _userPickedVersion = true;
              }),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_compareMode && selected) ...[
              Icon(CupertinoIcons.check_mark, size: 12, color: IosColors.blue),
              const SizedBox(width: 4),
            ],
            Text(
              recordingVersionLabel(version),
              style: TextStyle(
                color: selected ? IosColors.blue : IosColors.secondary,
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolbarActionPill({
    IconData? icon,
    required String label,
    required bool selected,
    required VoidCallback? onPressed,
  }) => CupertinoButton(
    minimumSize: const Size(44, 44),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    color: selected ? IosColors.blue.withValues(alpha: .14) : IosColors.surface,
    borderRadius: BorderRadius.circular(12),
    onPressed: onPressed,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(
            icon,
            size: 13,
            color: onPressed == null
                ? IosColors.secondary
                : (selected ? IosColors.blue : IosColors.label),
          ),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: onPressed == null
                  ? IosColors.secondary
                  : (selected ? IosColors.blue : IosColors.label),
            ),
          ),
        ),
      ],
    ),
  );

  Future<void> _showOptimizeSheet({
    required QuickRecording recording,
    required bool canCorrect,
    required bool waitingForText,
    required bool diarizing,
    required bool speakerTranscribing,
  }) async {
    final canIdentifySpeakers =
        supportsSenseVoice &&
        recording.canTranscribeSpeakers &&
        !recording.hasSpeakerSegments &&
        !diarizing &&
        !speakerTranscribing;
    final action = await showAppModalPopup<String>(
      context: context,
      builder: (sheet) => CupertinoPopupSurface(
        child: ColoredBox(
          color: IosColors.background,
          child: SafeArea(
            top: false,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  IosSection(
                    title: T('i18n.quick_optimize_sheet_title'),
                    children: [
                      Semantics(
                        button: true,
                        enabled: canCorrect,
                        child: Opacity(
                          opacity: canCorrect ? 1 : .65,
                          child: IosRow(
                            title: T('i18n.quick_correct_text'),
                            titleMaxLines: 2,
                            subtitle: T(
                              canCorrect
                                  ? 'i18n.quick_correct_text_short_hint'
                                  : waitingForText
                                  ? 'i18n.quick_correction_waiting_for_text'
                                  : 'i18n.quick_correction_unavailable',
                            ),
                            subtitleMaxLines: 3,
                            leading: const Icon(CupertinoIcons.wand_stars),
                            chevron: canCorrect,
                            onTap: canCorrect
                                ? () => Navigator.pop(sheet, 'correct')
                                : null,
                          ),
                        ),
                      ),
                      if (supportsSenseVoice && recording.hasAudio)
                        IosRow(
                          title: T('i18n.quick_qwen_retranscribe'),
                          titleMaxLines: 2,
                          subtitle: T('i18n.quick_qwen_short_hint'),
                          subtitleMaxLines: 3,
                          leading: const Icon(
                            CupertinoIcons.device_phone_portrait,
                          ),
                          onTap: () => Navigator.pop(sheet, 'qwen'),
                        ),
                      if (recording.hasAudio)
                        IosRow(
                          title: T('i18n.quick_cloud_retranscribe'),
                          titleMaxLines: 2,
                          subtitle: T('i18n.quick_cloud_short_hint'),
                          subtitleMaxLines: 3,
                          leading: const Icon(CupertinoIcons.cloud_upload),
                          onTap: () => Navigator.pop(sheet, 'cloud'),
                        ),
                      if (canIdentifySpeakers)
                        IosRow(
                          title: T('i18n.quick_speakers_identify'),
                          titleMaxLines: 2,
                          subtitle: T('i18n.quick_speakers_short_hint'),
                          subtitleMaxLines: 3,
                          leading: const Icon(CupertinoIcons.person_2),
                          onTap: () => Navigator.pop(sheet, 'speakers'),
                        ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: CupertinoButton(
                      color: IosColors.surface,
                      borderRadius: BorderRadius.circular(14),
                      onPressed: () => Navigator.pop(sheet),
                      child: Text(
                        T('i18n.cancel'),
                        style: TextStyle(color: IosColors.blue),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'correct':
        await _correct(recording);
      case 'qwen':
        await _qwenRetranscribe(recording);
      case 'cloud':
        await _cloudRetranscribe(recording);
      case 'speakers':
        await _identifySpeakers(recording);
    }
  }

  Widget _summaryTab({
    required QuickRecording recording,
    required RecordingTextVersion activeVersion,
    required RecordingTextVersion? summaryVersion,
    required bool waitingForText,
    required bool busy,
  }) {
    final summary = recording.summary;
    final outdated =
        summary != null &&
        isQuickRecordingSummaryOutdated(recording, summary, activeVersion);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      child: summary == null
          ? Container(
              width: double.infinity,
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: IosColors.surface,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    CupertinoIcons.sparkles,
                    size: 32,
                    color: IosColors.blue,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    summaryVersion != null
                        ? F('i18n.quick_summary_empty_hint', [
                            recordingVersionLabel(summaryVersion),
                          ])
                        : T(
                            waitingForText
                                ? 'i18n.quick_summary_waiting_for_text'
                                : 'i18n.quick_summary_no_text',
                          ),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: IosColors.secondary),
                  ),
                  if (summaryVersion != null ||
                      _activeJob == _ActiveRecordingJob.summary) ...[
                    const SizedBox(height: 16),
                    CupertinoButton.filled(
                      onPressed: _activeJob == _ActiveRecordingJob.summary
                          ? _cancelActiveJob
                          : (!busy && summaryVersion != null)
                          ? () => _summarize(recording, summaryVersion)
                          : null,
                      child: Text(
                        T(
                          _activeJob == _ActiveRecordingJob.summary
                              ? 'i18n.quick_recording_cancel_summary'
                              : 'i18n.quick_recording_generate_summary',
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: IosColors.surface,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '${recordingVersionLabel(summary.version)} · ${summary.model} · '
                            '${formatRecordingDuration(summary.startMs)} – ${formatRecordingDuration(summary.endMs)}',
                            style: TextStyle(
                              fontSize: 12,
                              color: IosColors.secondary,
                            ),
                          ),
                          if (outdated)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.orange.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                T('i18n.quick_summary_outdated'),
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Colors.orange,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      AssistantMarkdown(data: summary.text, loadImages: false),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: CupertinoButton(
                        color: IosColors.surface,
                        borderRadius: BorderRadius.circular(12),
                        onPressed: _activeJob == _ActiveRecordingJob.summary
                            ? _cancelActiveJob
                            : (!busy && summaryVersion != null)
                            ? () => _summarize(recording, summaryVersion)
                            : null,
                        child: Text(
                          T(
                            _activeJob == _ActiveRecordingJob.summary
                                ? 'i18n.quick_recording_cancel_summary'
                                : 'i18n.quick_summary_regenerate',
                          ),
                          style: TextStyle(color: IosColors.blue),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    CupertinoButton(
                      color: IosColors.surface,
                      borderRadius: BorderRadius.circular(12),
                      onPressed: () => _copyText(summary.text),
                      child: Text(
                        T('i18n.copy'),
                        style: TextStyle(color: IosColors.blue),
                      ),
                    ),
                  ],
                ),
              ],
            ),
    );
  }

  Widget _playerBar(QuickRecording recording) {
    final totalMs = recording.timelineMs > 0
        ? recording.timelineMs
        : recording.durationMs;
    final currentMs = _playheadMs.clamp(0, totalMs);
    return Container(
      decoration: BoxDecoration(
        color: IosColors.surface,
        border: Border(top: BorderSide(color: IosColors.separator, width: .5)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (totalMs > 0)
                SizedBox(
                  height: 30,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 22),
                        child: IgnorePointer(
                          child: SizedBox(
                            height: 6,
                            child: CustomPaint(
                              size: const Size(double.infinity, 6),
                              painter: _RecordingActivityBarPainter(
                                recording,
                                totalMs,
                              ),
                            ),
                          ),
                        ),
                      ),
                      IosSlider(
                        label: 'i18n.quick_playback_position',
                        max: totalMs.toDouble(),
                        value: currentMs.toDouble(),
                        onChangeStart: (_) => _isSeekingSlider = true,
                        onChanged: (value) {
                          if (_isSeekingSlider) {
                            setState(() => _playheadMs = value.round());
                          } else {
                            unawaited(
                              _seekToTimeline(recording, value.round()),
                            );
                          }
                        },
                        onChangeEnd: (value) {
                          _isSeekingSlider = false;
                          unawaited(_seekToTimeline(recording, value.round()));
                        },
                      ),
                    ],
                  ),
                ),
              Row(
                children: [
                  Tooltip(
                    message: T(
                      _isPlaying
                          ? 'i18n.quick_pause_audio'
                          : 'i18n.quick_play_audio',
                    ),
                    child: CupertinoButton(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(44, 44),
                      onPressed: () => _togglePlay(recording),
                      child: Icon(
                        _isPlaying
                            ? CupertinoIcons.pause_circle_fill
                            : CupertinoIcons.play_circle_fill,
                        size: 32,
                        color: IosColors.blue,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${formatRecordingDuration(currentMs)} / ${formatRecordingDuration(totalMs)}',
                    style: const TextStyle(
                      fontSize: 13,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  const Spacer(),
                  Semantics(
                    toggled: _skipSilence,
                    child: CupertinoButton(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: const Size(44, 44),
                      color: _skipSilence
                          ? IosColors.blue.withValues(alpha: 0.14)
                          : IosColors.background,
                      borderRadius: BorderRadius.circular(14),
                      onPressed: () =>
                          setState(() => _skipSilence = !_skipSilence),
                      child: Text(
                        T('i18n.quick_skip_silence'),
                        style: TextStyle(
                          fontSize: 12,
                          color: _skipSilence
                              ? IosColors.blue
                              : IosColors.secondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _cancelActiveJob() {
    _canceled = true;
    _client?.cancel();
    _voiceClient?.close();
  }

  Widget _audioRemovedBanner() => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    decoration: BoxDecoration(
      color: IosColors.surface,
      border: Border(bottom: BorderSide(color: IosColors.separator, width: .5)),
    ),
    child: Row(
      children: [
        Icon(
          CupertinoIcons.speaker_slash,
          size: 16,
          color: IosColors.secondary,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            T('i18n.quick_audio_deleted_banner'),
            style: TextStyle(fontSize: 13, color: IosColors.secondary),
          ),
        ),
      ],
    ),
  );

  Widget _timelineRow(
    QuickRecording recording,
    QuickTimelineItem item,
    List<RecordingTextVersion> present,
    RecordingTextVersion activeVersion, {
    required bool transcribing,
  }) => switch (item) {
    TimelineGapItem() => _gapRow(item),
    TimelineSilenceGroup() => _silenceGroupRow(
      recording,
      item,
      present,
      activeVersion,
    ),
    TimelinePartItem() => _partRow(
      recording,
      item.part,
      present,
      activeVersion,
      hidePending: transcribing,
    ),
  };

  Widget _gapRow(TimelineGapItem gap) {
    final text = gap.missingSync
        ? F('i18n.quick_timeline_waiting_sync', [
            gap.missingIndices.isEmpty ? 1 : gap.missingIndices.length,
          ])
        : T(
            gap.interrupted
                ? 'i18n.quick_timeline_interrupted'
                : 'i18n.quick_timeline_paused_gap',
          );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: ColoredBox(
        color: IosColors.surface,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    gap.missingSync
                        ? CupertinoIcons.arrow_2_circlepath
                        : CupertinoIcons.exclamationmark_circle,
                    size: 16,
                    color: Colors.orange,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      text,
                      style: TextStyle(
                        fontSize: 13,
                        color: IosColors.secondary,
                      ),
                    ),
                  ),
                  if (gap.endMs > gap.startMs)
                    Text(
                      '${formatRecordingDuration(gap.startMs)} – ${formatRecordingDuration(gap.endMs)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: IosColors.secondary,
                      ),
                    ),
                ],
              ),
            ),
            Divider(height: .5, color: IosColors.separator),
          ],
        ),
      ),
    );
  }

  Widget _silenceGroupRow(
    QuickRecording recording,
    TimelineSilenceGroup group,
    List<RecordingTextVersion> present,
    RecordingTextVersion activeVersion,
  ) {
    final firstIndex = group.parts.first.index;
    final expanded = _expandedSilence.contains(firstIndex);
    final playingGroup = group.parts.any(
      (part) => part.index == _playingPartIndex && _isPlaying,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: ColoredBox(
        color: IosColors.background,
        child: Column(
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() {
                if (expanded) {
                  _expandedSilence.remove(firstIndex);
                } else {
                  _expandedSilence.add(firstIndex);
                }
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(
                      CupertinoIcons.speaker_slash,
                      size: 16,
                      color: IosColors.secondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        F('i18n.quick_timeline_silence', [
                          formatSilenceDuration(group.durationMs),
                        ]),
                        style: TextStyle(
                          fontSize: 13,
                          color: IosColors.secondary,
                        ),
                      ),
                    ),
                    Text(
                      '${formatRecordingDuration(group.startMs)} – ${formatRecordingDuration(group.endMs)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: IosColors.secondary,
                      ),
                    ),
                    if (group.parts.any((part) => part.hasAudio)) ...[
                      const SizedBox(width: 8),
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(28, 28),
                        onPressed: () {
                          final playable = group.parts
                              .where((part) => part.hasAudio)
                              .firstOrNull;
                          if (playable != null) {
                            unawaited(
                              _playPart(
                                recording,
                                playable,
                                respectSkipSilence: false,
                              ),
                            );
                          }
                        },
                        child: Icon(
                          playingGroup
                              ? CupertinoIcons.pause_circle
                              : CupertinoIcons.play_circle,
                          size: 20,
                          color: IosColors.blue,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (expanded)
              for (final part in group.parts)
                _partRow(recording, part, present, activeVersion),
            Divider(height: .5, color: IosColors.separator),
          ],
        ),
      ),
    );
  }

  Widget _partRow(
    QuickRecording recording,
    QuickRecordingPart part,
    List<RecordingTextVersion> present,
    RecordingTextVersion activeVersion, {
    bool hidePending = false,
  }) {
    final isCurrent = _playingPartIndex == part.index;
    final comparing = _compareMode && present.length >= 2;
    final showBody =
        comparing ||
        !hidePending ||
        activeVersion != RecordingTextVersion.local ||
        !part.hasAudio ||
        part.transcript != null ||
        part.hasText(activeVersion);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: IosColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            width: isCurrent ? 1 : .5,
            color: isCurrent
                ? IosColors.blue.withValues(alpha: .55)
                : IosColors.separator,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            IosRow(
              title:
                  '${formatRecordingDuration(part.offsetMs)} – ${formatRecordingDuration(part.endMs)}',
              subtitle: part.isAmbientOnly
                  ? T('i18n.quick_timeline_ambient')
                  : null,
              leading: part.hasAudio
                  ? Icon(
                      isCurrent && _isPlaying
                          ? CupertinoIcons.pause_circle
                          : CupertinoIcons.play_circle,
                      color: IosColors.blue,
                    )
                  : Icon(
                      CupertinoIcons.speaker_slash,
                      color: IosColors.secondary,
                    ),
              onTap: part.hasAudio
                  ? () => _playPart(
                      recording,
                      part,
                      respectSkipSilence: !part.isPureSilence,
                    )
                  : null,
              chevron: false,
            ),
            if (showBody)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                child: comparing
                    ? Column(
                        spacing: 7,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final version in present)
                            if (_visibleVersions.contains(version))
                              _versionRow(context, part, version),
                        ],
                      )
                    : _singleVersionContent(context, part, activeVersion),
              ),
          ],
        ),
      ),
    );
  }

  ({
    List<RecordingSpeakerTurn>? turns,
    String? text,
    String? statusKey,
    bool failed,
  })
  _resolveVersionBody(QuickRecordingPart part, RecordingTextVersion version) {
    final rawTurns = switch (version) {
      RecordingTextVersion.local => part.localSpeakers,
      RecordingTextVersion.qwen => part.qwenSpeakers,
      _ => null,
    };
    final turns = rawTurns == null
        ? null
        : mergeConsecutiveSpeakerTurns(rawTurns);
    final hasTurns = turns != null && turns.isNotEmpty;
    final text = part.text(version, useLocalFallback: false)?.trim();
    final hasText = hasTurns || (text != null && text.isNotEmpty);
    final failed = version == RecordingTextVersion.cloud && part.cloudFailed;
    final statusKey = switch ((version, text)) {
      (_, _) when failed => 'i18n.quick_cloud_clip_failed',
      (_, _) when hasText => null,
      (RecordingTextVersion.local, null) =>
        part.hasAudio
            ? 'i18n.quick_recording_pending'
            : 'i18n.quick_part_audio_removed_pending',
      (RecordingTextVersion.qwen, null) => 'i18n.quick_qwen_not_transcribed',
      (RecordingTextVersion.corrected, null)
          when part.transcript != null && part.correctionSource == null =>
        'i18n.quick_correction_clip_no_speech',
      (RecordingTextVersion.corrected, null) => 'i18n.quick_correction_pending',
      (RecordingTextVersion.cloud, null) => 'i18n.quick_cloud_not_transcribed',
      _ => 'i18n.quick_recording_no_speech',
    };
    return (
      turns: hasTurns ? turns : null,
      text: text,
      statusKey: statusKey,
      failed: failed,
    );
  }

  Widget _singleVersionContent(
    BuildContext context,
    QuickRecordingPart part,
    RecordingTextVersion version,
  ) {
    final resolved = _resolveVersionBody(part, version);
    if (resolved.turns case final turns?) {
      return _buildSpeakerTurnsColumn(context, turns);
    }
    if (resolved.text case final text? when text.isNotEmpty) {
      return Text(
        text,
        style: TextStyle(fontSize: 15, height: 1.45, color: IosColors.label),
      );
    }
    return Text(
      T(resolved.statusKey ?? 'i18n.quick_recording_no_speech'),
      style: TextStyle(
        fontSize: 13,
        color: resolved.failed ? IosColors.destructive : IosColors.secondary,
      ),
    );
  }

  Widget _buildSpeakerTurnsColumn(
    BuildContext context,
    List<RecordingSpeakerTurn> turns,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (var i = 0; i < turns.length; i++) ...[
        if (i > 0) const SizedBox(height: 8),
        Text(
          formatSpeakerLabel(turns[i].speakers),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: CupertinoDynamicColor.resolve(
              quickSpeakerColor(turns[i].speakers.first),
              context,
            ),
          ),
        ),
        const SizedBox(height: 2),
        Text(
          turns[i].text,
          style: TextStyle(fontSize: 15, height: 1.45, color: IosColors.label),
        ),
      ],
    ],
  );

  Widget _versionRow(
    BuildContext context,
    QuickRecordingPart part,
    RecordingTextVersion version,
  ) {
    final resolved = _resolveVersionBody(part, version);
    final hasText =
        resolved.turns != null ||
        (resolved.text != null && resolved.text!.isNotEmpty);
    final primary = hasText && version == RecordingTextVersion.corrected;
    final color = primary ? IosColors.blue : IosColors.secondary;
    final icon = switch (version) {
      RecordingTextVersion.local => CupertinoIcons.waveform,
      RecordingTextVersion.qwen => CupertinoIcons.device_phone_portrait,
      RecordingTextVersion.corrected => CupertinoIcons.checkmark_seal,
      RecordingTextVersion.cloud => CupertinoIcons.cloud,
    };
    return DecoratedBox(
      key: ValueKey((part.index, version)),
      decoration: BoxDecoration(
        color: primary
            ? Color.alphaBlend(
                IosColors.blue.withValues(alpha: .09),
                IosColors.surface,
              )
            : IosColors.background,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 14, color: color),
                    const SizedBox(width: 5),
                    Text(
                      recordingVersionLabel(version),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    ),
                  ],
                ),
                if (resolved.statusKey case final status?)
                  Text(
                    T(status),
                    style: TextStyle(
                      fontSize: 12,
                      color: resolved.failed
                          ? IosColors.destructive
                          : IosColors.secondary,
                    ),
                  ),
              ],
            ),
            if (resolved.turns case final turns?) ...[
              const SizedBox(height: 5),
              _buildSpeakerTurnsColumn(context, turns),
            ] else if (resolved.text case final text? when text.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                text,
                style: TextStyle(
                  fontSize: 15,
                  height: 1.45,
                  color: IosColors.label,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RecordingActivityBarPainter extends CustomPainter {
  _RecordingActivityBarPainter(this.recording, this.totalMs);

  final QuickRecording recording;
  final int totalMs;

  @override
  void paint(Canvas canvas, Size size) {
    if (totalMs <= 0 || size.width <= 0) return;
    final background = Paint()
      ..color = IosColors.separator.withValues(alpha: 0.4);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(2)),
      background,
    );
    for (final part in recording.parts) {
      final spans = part.activity;
      if (spans == null || spans.isEmpty) {
        final left = (part.offsetMs / totalMs) * size.width;
        final width = (part.durationMs / totalMs) * size.width;
        canvas.drawRect(
          Rect.fromLTWH(left, 0, width, size.height),
          Paint()..color = IosColors.secondary.withValues(alpha: 0.35),
        );
        continue;
      }
      for (final span in spans) {
        final left = ((part.offsetMs + span.startMs) / totalMs) * size.width;
        final width = ((span.endMs - span.startMs) / totalMs) * size.width;
        final color = switch (span.kind) {
          'speech' => IosColors.secondary.withValues(alpha: 0.65),
          'ambient' => IosColors.secondary.withValues(alpha: 0.35),
          _ => IosColors.separator.withValues(alpha: 0.5),
        };
        canvas.drawRect(
          Rect.fromLTWH(left, 0, width, size.height),
          Paint()..color = color,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_RecordingActivityBarPainter oldDelegate) =>
      oldDelegate.recording != recording || oldDelegate.totalMs != totalMs;
}

class _PhoneRecordingControlBar extends StatelessWidget {
  const _PhoneRecordingControlBar({
    required this.recorder,
    required this.library,
    this.onOpenActive,
  });

  final QuickRecordingPhoneRecorder recorder;
  final QuickRecordingLibrary library;
  final VoidCallback? onOpenActive;

  @override
  Widget build(BuildContext context) {
    if (!recorder.isActive && recorder.error == null) {
      return const SizedBox.shrink();
    }
    if (!recorder.isActive && recorder.error != null) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: IosColors.surface,
          border: Border(
            bottom: BorderSide(color: IosColors.separator, width: .5),
          ),
        ),
        child: Text(
          recorder.error!,
          style: TextStyle(fontSize: 13, color: IosColors.destructive),
        ),
      );
    }
    final isRecording = recorder.isRecording;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: IosColors.surface,
        border: Border(
          bottom: BorderSide(color: IosColors.separator, width: .5),
        ),
      ),
      child: Row(
        children: [
          Icon(
            isRecording
                ? CupertinoIcons.mic_fill
                : CupertinoIcons.pause_circle_fill,
            size: 18,
            color: isRecording ? IosColors.destructive : Colors.orange,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: GestureDetector(
              onTap: onOpenActive,
              behavior: HitTestBehavior.opaque,
              child: Text(
                '${T(isRecording ? 'i18n.quick_phone_recording_active' : 'i18n.quick_phone_recording_paused')} · ${formatRecordingDuration(recorder.elapsedMs)}',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: IosColors.label,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            minimumSize: const Size(44, 32),
            onPressed: () => isRecording
                ? unawaited(recorder.pause(library))
                : unawaited(recorder.resume(library)),
            child: Text(
              T(
                isRecording
                    ? 'i18n.quick_phone_record_pause'
                    : 'i18n.quick_phone_record_resume',
              ),
              style: TextStyle(fontSize: 13, color: IosColors.blue),
            ),
          ),
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            minimumSize: const Size(44, 32),
            onPressed: () => unawaited(recorder.finish(library)),
            child: Text(
              T('i18n.quick_phone_record_finish'),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: IosColors.destructive,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
