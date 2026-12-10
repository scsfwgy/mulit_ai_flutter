import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/chat/assistant_markdown.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_jobs.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_phone_recorder.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_transcript_screen.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_waveform.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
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

enum _DetailTab { operations, transcript }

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
      widget.library ?? QuickRecordingLibrary.shared;
  late final QuickRecordingPhoneRecorder _phoneRecorder =
      widget.phoneRecorder ?? QuickRecordingPhoneRecorder.instance;
  DateTime? _selectedDay;

  RecordingSettings get _settings =>
      widget.recordingSettings ?? RecordingSettings(ChatStore.instance);

  @override
  void initState() {
    super.initState();
    if (widget.library != null) WidgetsBinding.instance.addObserver(this);
    _phoneRecorder.attachLibrary(_library);
    if (supportsSenseVoice) {
      unawaited(_syncAutoSpeakers(openLibrary: widget.library == null));
      unawaited(_recoverPhoneRecordings());
    } else if (widget.library == null) {
      _library.open();
    }
  }

  Future<void> _recoverPhoneRecordings() async {
    try {
      await _phoneRecorder.recoverInterrupted(_library);
    } catch (_) {
      // Widget tests without path_provider or directory access skip recovery.
    }
  }

  Future<void> _syncAutoSpeakers({bool openLibrary = false}) async {
    try {
      final shared = widget.library == null;
      final enabled = await _settings.autoIdentifySpeakers();
      if (mounted || shared) _library.setAutoSpeakers(enabled);
      final defaults = await _settings.asrDefaults();
      if (mounted || shared) _library.setAsrDefaults(defaults);
    } catch (_) {
      // Widget tests without a stubbed database use the default setting.
    } finally {
      if (openLibrary) _library.open();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _library.setForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    if (widget.library != null) {
      WidgetsBinding.instance.removeObserver(this);
      _phoneRecorder.detachLibrary(_library);
    }
    super.dispose();
  }

  Future<void> _startPhoneRecording() async {
    final navigator = Navigator.of(context);
    final library = _library;
    final recorder = _phoneRecorder;
    final settings = widget.recordingSettings;
    final summaryAccess = widget.summaryAccess;
    PageRoute<void>? detailRoute;
    void open(String id) {
      if (!navigator.mounted) return;
      final existing = detailRoute;
      if (existing != null && existing.isActive) {
        if (!existing.isCurrent) {
          navigator.popUntil((route) => identical(route, existing));
        }
        return;
      }
      final route = appPageRoute<void>(
        builder: (_) => QuickRecordingDetailScreen(
          id: id,
          library: library,
          summaryAccess: summaryAccess,
          recordingSettings: settings,
          phoneRecorder: recorder,
        ),
      );
      detailRoute = route;
      unawaited(navigator.push(route));
    }

    final started = await recorder.start(library, onOpen: open);
    if (started && mounted) recorder.openActive?.call();
  }

  Future<void> _openSettings() async {
    await Navigator.push<void>(
      context,
      appPageRoute(
        builder: (_) => QuickRecordingSettingsScreen(
          settings: widget.recordingSettings,
          library: _library,
        ),
      ),
    );
    if (supportsSenseVoice) await _syncAutoSpeakers();
  }

  Future<void> _showListMenu() async {
    final choice = await showAppModalPopup<String>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        actions: [
          if (_library.recordings.isNotEmpty)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'date'),
              child: Text(T('i18n.quick_filter_date')),
            ),
          if (_selectedDay != null)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'all'),
              child: Text(T('i18n.quick_all_dates')),
            ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, 'settings'),
            child: Text(T('i18n.quick_recording_settings')),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case 'date':
        final days =
            _library.recordings
                .map(
                  (recording) =>
                      DateUtils.dateOnly(recording.createdAt.toLocal()),
                )
                .toSet()
                .toList()
              ..sort((a, b) => b.compareTo(a));
        if (days.isNotEmpty) await _pickDate(days);
      case 'all':
        setState(() => _selectedDay = null);
      case 'settings':
        await _openSettings();
    }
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

  int _visibleDuration(QuickRecording recording) =>
      _phoneRecorder.activeId == recording.id
      ? _phoneRecorder.elapsedMs
      : recording.durationMs;

  String _recordingSubtitle(QuickRecording recording) {
    final duration = formatRecordingDuration(_visibleDuration(recording));
    final status = _status(recording);
    if (_phoneRecorder.activeId == recording.id) return '$duration · $status';
    final audio = recording.hasAudio
        ? formatRecordingBytes(recording.audioBytes)
        : T('i18n.quick_audio_deleted_short');
    return '$duration · $status · $audio';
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

    return ListView.builder(
      itemCount: visible.length,
      itemBuilder: (context, index) {
        final day = visible[index];
        final recordings = byDay[day] ?? const <QuickRecording>[];
        final total = recordings.fold(
          0,
          (sum, item) => sum + _visibleDuration(item),
        );
        return IosSection(
          title:
              '${locale.formatFullDate(day)} · ${F('i18n.quick_daily_stats', [recordings.length, formatRecordingDuration(total)])}',
          children: [
            if (recordings.isEmpty)
              const IosRow(title: 'i18n.quick_date_empty', chevron: false),
            for (final item in recordings)
              IosRow(
                leading: Icon(CupertinoIcons.waveform, color: IosColors.blue),
                title: recordingTitleWithNumber(
                  item,
                  locale.formatTimeOfDay(
                    TimeOfDay.fromDateTime(item.createdAt.toLocal()),
                  ),
                ),
                subtitle: _recordingSubtitle(item),
                onTap:
                    item.id == _phoneRecorder.activeId &&
                        _phoneRecorder.openActive != null
                    ? _phoneRecorder.openActive
                    : () => Navigator.push<void>(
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
            onPressed: _showListMenu,
            icon: _selectedDay == null
                ? CupertinoIcons.ellipsis_circle
                : CupertinoIcons.ellipsis_circle_fill,
            tooltip: 'i18n.quick_more_actions',
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_phoneRecorder.error case final error?
                when !_phoneRecorder.isActive)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Text(
                  error,
                  style: TextStyle(color: IosColors.destructive),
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
  _DetailTab _tab = _DetailTab.operations;
  bool _compareMode = false;
  bool _showSegments = false;
  bool _showSummary = false;
  final _hiddenCloudVersions = <RecordingTextVersion>{};
  late Set<RecordingTextVersion> _visibleVersions = supportsSenseVoice
      ? RecordingTextVersion.values.toSet()
      : {
          RecordingTextVersion.local,
          RecordingTextVersion.corrected,
          RecordingTextVersion.cloud,
        };
  bool _editedVisibility = false;
  final _expandedSilence = <int>{};
  late final _jobs = QuickRecordingJobs.of(widget.library);
  AppTask? get _activeJob => _jobs.activeFor(widget.id);
  RecordingJobResult? _jobResult;
  bool _preparingJob = false;
  bool _exporting = false;
  bool _closingDiscarded = false;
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
    _jobs.addListener(_jobChanged);
    _phoneRecorder.addListener(_phoneRecordingChanged);
    unawaited(_loadVisibleVersions());
    final initial = widget.library.byId(widget.id);
    if (initial != null &&
        initial.transcriptVersions.any(
          (version) => initial.parts.any((part) => part.hasText(version)),
        )) {
      _tab = _DetailTab.transcript;
      _version = _effectiveVersion(initial);
    }
    _jobChanged();
  }

  void _phoneRecordingChanged() {
    if (_closingDiscarded || _phoneRecorder.lastDiscardedId != widget.id) {
      return;
    }
    _closingDiscarded = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route == null || !route.isActive) return;
      if (route.isCurrent) {
        unawaited(Navigator.maybePop(context));
      } else if (!route.isFirst) {
        Navigator.of(context).removeRoute(route);
      }
    });
  }

  void _jobChanged() {
    final result = _jobs.resultFor(widget.id);
    setState(() {
      if (identical(result, _jobResult)) return;
      _jobResult = result;
      if (result?.version case final version?) {
        final saveVisibility =
            version == RecordingTextVersion.qwen &&
            !_visibleVersions.contains(version);
        _ensureVersionVisible(version);
        if (_tab == _DetailTab.operations && version.isAsrModel) {
          _tab = _DetailTab.transcript;
        }
        if (saveVisibility) {
          _editedVisibility = true;
          unawaited(_settings.saveVisibleTranscriptVersions(_visibleVersions));
        }
      }
      _error = result?.error;
      _showSettingsShortcut = result?.showSettings ?? false;
    });
  }

  Future<void> _loadVisibleVersions() async {
    final versions = await _settings.visibleTranscriptVersions();
    if (mounted && !_editedVisibility) {
      setState(() => _visibleVersions = versions);
    }
  }

  void _toggleVersion(RecordingTextVersion version, bool show) {
    if (version.isCloudModel) {
      setState(() {
        if (show) {
          _hiddenCloudVersions.remove(version);
        } else {
          _hiddenCloudVersions.add(version);
        }
      });
      return;
    }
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

  bool _isVersionVisible(RecordingTextVersion version) => version.isCloudModel
      ? !_hiddenCloudVersions.contains(version)
      : _visibleVersions.contains(version);

  void _ensureVersionVisible(RecordingTextVersion version) {
    _version = version;
    _userPickedVersion = true;
    if (version.isCloudModel) {
      _hiddenCloudVersions.remove(version);
      return;
    }
    if (!_visibleVersions.contains(version)) {
      _visibleVersions = {..._visibleVersions, version};
    }
  }

  @override
  void dispose() {
    _jobs.removeListener(_jobChanged);
    _phoneRecorder.removeListener(_phoneRecordingChanged);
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
    if (!mounted) return null;
    if (resolved == null) {
      setState(() {
        _error = T('i18n.quick_recording_choose_model');
        _showSettingsShortcut = true;
      });
      return null;
    }
    final (provider, model) = resolved;
    final key = await _settings.store.apiKey(provider.id);
    if (!mounted) return null;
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
      if (range == null || !mounted) return;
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
      if (!await widget.summaryAccess() || !mounted) return;
      unawaited(
        _jobs.summarize(
          recording: recording,
          version: version,
          parts: chosen,
          provider: provider,
          model: model,
          apiKey: key,
        ),
      );
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_recording_summary_failed'));
      }
    } finally {
      if (mounted) setState(() => _preparingJob = false);
    }
  }

  Future<void> _correct(QuickRecording recording) async {
    if (_activeJob != null || _preparingJob) return;
    setState(() {
      _preparingJob = true;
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
      if (range == null || !mounted) return;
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
      if (!await widget.summaryAccess() || !mounted) return;
      unawaited(
        _jobs.correct(
          id: recording.id,
          parts: chosen,
          provider: provider,
          model: model,
          apiKey: key,
        ),
      );
    } on ApiException catch (error) {
      if (mounted) {
        setState(() {
          _error = error.message;
          _showSettingsShortcut = true;
        });
      }
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_correction_failed'));
      }
    } finally {
      if (mounted) setState(() => _preparingJob = false);
    }
  }

  Future<void> _cloudRetranscribe(
    QuickRecording recording,
    RecordingTextVersion version,
  ) async {
    if (_activeJob != null || _preparingJob || !recording.hasAudio) return;
    setState(() {
      _preparingJob = true;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      final voice = await _settings.voiceFor(version);
      if (!mounted) return;
      if (voice == null) {
        setState(() => _error = T('i18n.quick_asr_unavailable'));
        return;
      }
      final key = await _settings.store.voiceApiKey(voice);
      if (!mounted) return;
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
      if (range == null || !mounted) return;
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
      if (confirmed != true || !mounted) return;
      if (!await widget.summaryAccess() || !mounted) return;
      unawaited(
        _jobs.cloudTranscribe(
          id: recording.id,
          parts: targets,
          voice: voice,
          apiKey: key,
          clientFactory: widget.cloudClientFactory,
        ),
      );
    } on VoiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_cloud_failed'));
      }
    } finally {
      if (mounted) setState(() => _preparingJob = false);
    }
  }

  Future<void> _localRetranscribe(
    QuickRecording recording,
    RecordingTextVersion version,
  ) async {
    if (_activeJob != null || _preparingJob || !recording.hasAudio) return;
    setState(() {
      _preparingJob = true;
      _error = null;
      _showSettingsShortcut = false;
    });
    try {
      final isQwen = version == RecordingTextVersion.qwen;
      var installed = false;
      try {
        installed = isQwen
            ? await SystemVoice.isQwenInstalled()
            : (await SystemVoice.offlineModelStatuses())[OfflineModelPack
                          .senseVoice]
                      ?.installed ==
                  true;
      } on VoiceException {
        installed = false;
      }
      if (!mounted) return;
      if (!installed) {
        await promptOfflineModelVoiceSettings(context, [
          T(
            isQwen
                ? 'i18n.offline_model_qwen_title'
                : 'i18n.offline_model_sensevoice_title',
          ),
        ]);
        return;
      }
      final range = await _chooseRange(
        recording,
        F('i18n.quick_asr_action', [version.modelLabel]),
        T('i18n.quick_asr_local_scope'),
        T('i18n.quick_start_asr'),
      );
      if (range == null || !mounted) return;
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
      unawaited(
        _jobs.localTranscribe(
          recording: recording,
          parts: targets,
          version: version,
        ),
      );
    } on VoiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on PlatformException {
      if (mounted) {
        setState(() => _error = T('i18n.transcription_failed_try_again'));
      }
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.transcription_failed_try_again'));
      }
    } finally {
      if (mounted) setState(() => _preparingJob = false);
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

  Widget _copyMenuAction(
    BuildContext sheet,
    String labelKey,
    String choice,
    String text,
  ) {
    final label = T(labelKey);
    if (text.isEmpty) {
      return CupertinoButton(
        minimumSize: const Size(0, 56),
        onPressed: null,
        child: Text(
          label,
          style: TextStyle(color: IosColors.secondary, fontSize: 20),
        ),
      );
    }
    return CupertinoActionSheetAction(
      onPressed: () => Navigator.pop(sheet, choice),
      child: Text(label),
    );
  }

  Future<void> _showMoreMenu(QuickRecording recording) async {
    final transcript = quickRecordingFullText(
      recording,
      _effectiveVersion(recording),
    );
    final summary = recording.summary?.text.trim() ?? '';
    final present = _presentVersions(recording);
    final canCorrect = recording.parts.any(
      (part) => part.correctionSource != null,
    );
    final canIdentify =
        supportsSenseVoice &&
        recording.needsSpeakerLocalWork &&
        widget.library.diarizingId != recording.id &&
        widget.library.speakerTranscribing?.$1 != recording.id;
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
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, 'model'),
            child: Text(T('i18n.quick_recording_asr')),
          ),
          if (present.length > 1)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'versions'),
              child: Text(T('i18n.quick_versions_and_comparison')),
            ),
          if (canCorrect)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'correct'),
              child: Text(T('i18n.quick_correct_text')),
            ),
          if (canIdentify)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'speakers'),
              child: Text(T('i18n.quick_speakers_identify')),
            ),
          _copyMenuAction(
            sheet,
            'i18n.quick_copy_full_text',
            'copy_text',
            transcript,
          ),
          _copyMenuAction(
            sheet,
            'i18n.quick_copy_ai_summary',
            'copy_summary',
            summary,
          ),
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
      case 'model':
        await _chooseAsrForRecording(recording);
      case 'versions':
        await _showTranscriptVersions(present, _effectiveVersion(recording));
      case 'correct':
        await _correct(recording);
      case 'speakers':
        await _identifySpeakers(recording);
      case 'copy_text':
        await _copyText(transcript);
      case 'copy_summary':
        await _copyText(summary);
      case 'share':
        await _shareAudio(recording);
      case 'delete_audio':
        await _deleteOriginalAudio(recording);
      case 'delete':
        await _deleteRecording();
    }
  }

  List<RecordingTextVersion> _presentVersions(QuickRecording recording) =>
      recording.transcriptVersions;

  RecordingTextVersion _effectiveVersion(QuickRecording recording) {
    final present = _presentVersions(recording);
    if (_userPickedVersion && present.contains(_version)) return _version;
    if ((recording.asrOverride != null ||
            recording.automaticAsr != RecordingTextVersion.local) &&
        recording.parts.any((part) => part.hasText(recording.preferredAsr))) {
      return recording.preferredAsr;
    }
    if (recording.hasCorrected) return RecordingTextVersion.corrected;
    if (recording.hasCloud) return RecordingTextVersion.cloud;
    if (recording.hasQwen) return RecordingTextVersion.qwen;
    return present
            .where(
              (version) => recording.parts.any((part) => part.hasText(version)),
            )
            .firstOrNull ??
        present.firstOrNull ??
        recording.preferredAsr;
  }

  RecordingTextVersion? _summaryVersion(
    QuickRecording recording,
    RecordingTextVersion activeVersion,
  ) => [activeVersion, ..._presentVersions(recording)]
      .where((version) => recording.parts.any((part) => part.hasText(version)))
      .firstOrNull;

  String _appBarSubtitle(QuickRecording recording) {
    final duration = formatRecordingDuration(recording.durationMs);
    final time = recording.phase == QuickRecordingPhase.recording
        ? F('i18n.quick_recording_synced_duration', [duration])
        : duration;
    return recordingTitleWithNumber(recording, '${_status(recording)} · $time');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.library, _phoneRecorder]),
    builder: (context, _) {
      final recording = widget.library.byId(widget.id);
      final activeVersion = recording == null
          ? RecordingTextVersion.local
          : _effectiveVersion(recording);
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
    final model = widget.library.byId(id)?.automaticAsr;
    if (model?.isCloudModel == true) {
      widget.library.retry(id);
      return;
    }
    final pack = model == RecordingTextVersion.qwen
        ? OfflineModelPack.qwen
        : OfflineModelPack.senseVoice;
    final statuses = await SystemVoice.offlineModelStatuses();
    if (!mounted) return;
    if (statuses[pack]?.installed != true) {
      await promptOfflineModelVoiceSettings(context, [pack.label]);
      return;
    }
    widget.library.retry(id);
  }

  Future<void> _identifySpeakers(QuickRecording recording) async {
    final statuses = await SystemVoice.offlineModelStatuses();
    if (!mounted) return;
    final asrPack = recording.speakerUsesQwen
        ? OfflineModelPack.qwen
        : OfflineModelPack.senseVoice;
    final missing = <String>[
      if (statuses[OfflineModelPack.speakers]?.installed != true)
        T('i18n.offline_model_speakers_title'),
      if (statuses[asrPack]?.installed != true) asrPack.label,
    ];
    if (missing.isNotEmpty) {
      await promptOfflineModelVoiceSettings(context, missing);
      if (mounted) widget.library.refreshSpeakerAvailability();
      return;
    }
    widget.library.identifySpeakersNow(recording.id);
  }

  Widget _body(QuickRecording recording, RecordingTextVersion activeVersion) {
    final present = _presentVersions(recording);
    final summaryVersion = _summaryVersion(recording, activeVersion);
    final hasText = recording.parts.any((part) => part.hasText(activeVersion));
    final transcribing = widget.library.transcribing?.$1 == recording.id;
    final retry = widget.library.needsRetry(recording.id);
    final speakerRetry = widget.library.needsSpeakerRetry(recording.id);
    final busy = _activeJob != null || _preparingJob;

    return SafeArea(
      bottom: !recording.hasAudio,
      child: Column(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: IosColors.surface,
              border: Border(
                bottom: BorderSide(color: IosColors.separator, width: .5),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  CupertinoSlidingSegmentedControl<_DetailTab>(
                    groupValue: _tab,
                    children: {
                      _DetailTab.operations: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Text(T('i18n.quick_tab_asr_operations')),
                      ),
                      _DetailTab.transcript: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Text(T('i18n.quick_read_short')),
                      ),
                    },
                    onValueChanged: (value) {
                      if (value != null) setState(() => _tab = value);
                    },
                  ),
                ],
              ),
            ),
          ),
          _statusBanner(recording: recording, speakerRetry: speakerRetry),
          Expanded(
            child: switch (_tab) {
              _DetailTab.operations => _operationsTab(
                recording: recording,
                present: present,
                activeVersion: activeVersion,
                summaryVersion: summaryVersion,
                waitingForText: transcribing || recording.waitingForWatch,
                retry: retry,
                busy: busy,
              ),
              _DetailTab.transcript => _transcriptTab(
                recording: recording,
                activeVersion: activeVersion,
                hasText: hasText,
                transcribing: transcribing,
              ),
            },
          ),
          if (recording.hasAudio) _playerBar(recording),
        ],
      ),
    );
  }

  Widget _statusBanner({
    required QuickRecording recording,
    required bool speakerRetry,
  }) {
    final recordingOnWatch =
        recording.phase == QuickRecordingPhase.recording &&
        _phoneRecorder.activeId != recording.id;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!recording.hasAudio && recording.parts.isNotEmpty)
          _audioRemovedBanner(),
        if (recording.waitingForWatch || recordingOnWatch)
          _bannerContainer(
            leading: recordingOnWatch
                ? Icon(CupertinoIcons.waveform, size: 16, color: IosColors.blue)
                : const Icon(
                    CupertinoIcons.arrow_2_circlepath,
                    size: 16,
                    color: Colors.orange,
                  ),
            title: recording.waitingForWatch
                ? F('i18n.quick_recording_waiting_parts', [
                    recording.parts.length,
                    recording.expectedCount,
                  ])
                : T('i18n.quick_recording_sync_hint'),
            subtitle: recordingOnWatch && recording.waitingForWatch
                ? T('i18n.quick_recording_sync_hint')
                : null,
          ),
        if (speakerRetry)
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
                          library: widget.library,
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
                    _jobs.dismissError(widget.id);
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

  Future<void> _showTranscriptVersions(
    List<RecordingTextVersion> present,
    RecordingTextVersion activeVersion,
  ) => showAppModalPopup<void>(
    context: context,
    builder: (sheet) => StatefulBuilder(
      builder: (context, setSheetState) => CupertinoActionSheet(
        title: Text(T('i18n.quick_transcript_version')),
        actions: [
          for (final version in present)
            CupertinoActionSheetAction(
              onPressed: () {
                if (_compareMode) {
                  final selected = _isVersionVisible(version);
                  if (selected &&
                      present.where(_isVersionVisible).length <= 1) {
                    return;
                  }
                  _toggleVersion(version, !selected);
                  setSheetState(() {});
                } else {
                  setState(() {
                    _version = version;
                    _userPickedVersion = true;
                    _tab = _DetailTab.transcript;
                  });
                  Navigator.pop(sheet);
                }
              },
              child: Semantics(
                selected: _compareMode
                    ? _isVersionVisible(version)
                    : version == activeVersion,
                child: Row(
                  children: [
                    Expanded(child: Text(recordingVersionLabel(version))),
                    if (_compareMode
                        ? _isVersionVisible(version)
                        : version == activeVersion)
                      Icon(
                        CupertinoIcons.check_mark,
                        size: 17,
                        color: IosColors.blue,
                      ),
                  ],
                ),
              ),
            ),
          CupertinoActionSheetAction(
            onPressed: () {
              setState(() {
                _compareMode = !_compareMode;
                _showSegments = _compareMode;
                _tab = _compareMode
                    ? _DetailTab.operations
                    : _DetailTab.transcript;
                if (_compareMode &&
                    present.where(_isVersionVisible).length < 2) {
                  final other = present.firstWhere(
                    (version) => version != activeVersion,
                  );
                  _hiddenCloudVersions.removeAll([activeVersion, other]);
                  _visibleVersions = {
                    ..._visibleVersions,
                    activeVersion,
                    other,
                  };
                }
              });
              Navigator.pop(sheet);
            },
            child: Text(
              T(
                _compareMode
                    ? 'i18n.quick_exit_comparison'
                    : 'i18n.quick_compare_versions',
              ),
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.confirm')),
        ),
      ),
    ),
  );

  Widget _transcriptTab({
    required QuickRecording recording,
    required RecordingTextVersion activeVersion,
    required bool hasText,
    required bool transcribing,
  }) {
    if (!hasText) {
      final silenceOnly =
          recording.parts.isNotEmpty &&
          recording.parts.every(
            (part) =>
                part.isPureSilence ||
                part.text(activeVersion, useLocalFallback: false) == '',
          );
      final waiting = transcribing || recording.waitingForWatch;
      return ListView(
        padding: const EdgeInsets.fromLTRB(24, 44, 24, 20),
        children: [
          Icon(CupertinoIcons.doc_text, size: 30, color: IosColors.secondary),
          const SizedBox(height: 12),
          Text(
            T(
              silenceOnly
                  ? 'i18n.quick_recording_no_speech'
                  : 'i18n.quick_full_text_empty',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: IosColors.label,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (!silenceOnly && waiting) ...[
            const SizedBox(height: 6),
            Text(
              T('i18n.quick_full_text_waiting'),
              textAlign: TextAlign.center,
              style: TextStyle(color: IosColors.secondary, fontSize: 13),
            ),
          ],
          if (recording.hasAudio && !waiting)
            Center(
              child: CupertinoButton(
                onPressed: () => setState(() => _tab = _DetailTab.operations),
                child: Text(T('i18n.quick_go_to_asr')),
              ),
            ),
        ],
      );
    }
    final speechParts = recording.parts.where((part) => !part.isPureSilence);
    final available = speechParts
        .where(
          (part) => part.text(activeVersion, useLocalFallback: false) != null,
        )
        .length;
    final total =
        speechParts.length +
        (recording.expectedCount - recording.parts.length).clamp(
          0,
          recording.expectedCount,
        );
    final reader = QuickRecordingTranscript(
      key: ValueKey(activeVersion),
      recording: recording,
      version: activeVersion,
    );
    if (available >= total) return reader;
    return Column(
      children: [
        _bannerContainer(
          leading: Icon(
            CupertinoIcons.info_circle,
            size: 16,
            color: IosColors.blue,
          ),
          title: F('i18n.quick_full_text_partial', [available, total]),
          trailing: Icon(
            CupertinoIcons.chevron_right,
            size: 12,
            color: IosColors.secondary,
          ),
          onTap: () => setState(() {
            _tab = _DetailTab.operations;
            _showSegments = true;
          }),
        ),
        Expanded(child: reader),
      ],
    );
  }

  Future<void> _chooseAsrForRecording(QuickRecording recording) async {
    final services = await _settings.cloudProviders();
    if (!mounted) return;
    final chosen = await chooseRecordingAsr(
      context,
      services: services,
      choosingDefault: false,
      selected: recording.preferredAsr,
    );
    if (chosen == null || !mounted) return;
    if (chosen.configure) {
      await Navigator.push<void>(
        context,
        appPageRoute(builder: (_) => const VoiceSettingsScreen()),
      );
      return;
    }
    await widget.library.setRecordingAsr(recording.id, chosen.model);
    if (mounted) {
      setState(() {
        _userPickedVersion = false;
        _tab = _DetailTab.operations;
        _error = null;
      });
    }
  }

  Widget _operationsTab({
    required QuickRecording recording,
    required List<RecordingTextVersion> present,
    required RecordingTextVersion activeVersion,
    required RecordingTextVersion? summaryVersion,
    required bool waitingForText,
    required bool retry,
    required bool busy,
  }) {
    final model = recording.preferredAsr;
    final running = widget.library.isAutomaticTranscribing(recording.id, model);
    final segments = recording.parts.where(
      (part) => part.hasAudio && !part.isPureSilence,
    );
    final translated = segments
        .where((part) => part.text(model, useLocalFallback: false) != null)
        .length;
    final retryAutomatic =
        retry && model == recording.automaticAsr && !model.isCloudModel;
    final retryCloud =
        model.isCloudModel && segments.any((part) => part.failedFor(model));
    final activeAsr = switch (_activeJob?.kind) {
      AppTaskKind.localTranscription ||
      AppTaskKind.cloudTranscription => _activeJob,
      _ => null,
    };
    final canCancel = activeAsr?.canCancel == true;
    final failed = retryAutomatic || retryCloud;
    final progress = segments.isEmpty
        ? null
        : F('i18n.app_task_clip_count', [translated, segments.length]);
    final status = activeAsr != null
        ? (activeAsr.status ?? activeAsr.label)
        : running
        ? T('i18n.app_task_working')
        : failed
        ? T('i18n.quick_recording_retry_transcript')
        : model.isCloudModel && translated < segments.length
        ? T('i18n.quick_asr_waiting_upload')
        : null;
    final VoidCallback? onAction = canCancel
        ? activeAsr!.cancel
        : busy || !recording.hasAudio || running
        ? null
        : retryAutomatic
        ? () => _retryTranscript(recording.id)
        : model.isCloudModel
        ? () => _cloudRetranscribe(recording, model)
        : () => _localRetranscribe(recording, model);
    final timeline = _showSegments
        ? buildQuickRecordingTimeline(recording)
        : const <QuickTimelineItem>[];
    final versions = _compareMode && present.length > 1
        ? present.where(_isVersionVisible).toList()
        : [activeVersion];
    final overview = IosSection(
      children: [
        IosRow(
          title: 'i18n.quick_segment_transcription',
          subtitle: F(
            model.isCloudModel
                ? 'i18n.quick_asr_cloud_option'
                : 'i18n.quick_asr_local_option',
            [model.modelLabel],
          ),
          subtitleMaxLines: 2,
          chevron: false,
          trailing: Icon(
            _showSegments
                ? CupertinoIcons.chevron_up
                : CupertinoIcons.chevron_down,
            size: 14,
            color: IosColors.secondary,
          ),
          onTap: () => setState(() => _showSegments = !_showSegments),
        ),
        if (status != null || progress != null || onAction != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (status != null)
                        Text(
                          status,
                          style: TextStyle(
                            fontSize: 13,
                            color: !running && activeAsr == null && failed
                                ? IosColors.destructive
                                : IosColors.secondary,
                          ),
                        ),
                      if (progress != null && activeAsr == null)
                        Text(
                          progress,
                          style: TextStyle(
                            fontSize: 12,
                            color: IosColors.secondary,
                          ),
                        ),
                    ],
                  ),
                ),
                if (onAction != null) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: CupertinoButton(
                        minimumSize: const Size(44, 44),
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        onPressed: onAction,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (failed && !canCancel) ...[
                              Icon(
                                CupertinoIcons.arrow_clockwise,
                                size: 14,
                                color: IosColors.blue,
                              ),
                              const SizedBox(width: 5),
                            ],
                            Flexible(
                              child: Text(
                                T(
                                  canCancel
                                      ? 'i18n.cancel'
                                      : failed
                                      ? 'i18n.quick_retry_asr'
                                      : 'i18n.quick_start_asr',
                                ),
                                textAlign: TextAlign.end,
                                style: TextStyle(
                                  color: canCancel
                                      ? IosColors.secondary
                                      : IosColors.blue,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
    final summary = Column(
      children: [
        IosSection(
          children: [
            IosRow(
              title: 'i18n.quick_recording_ai_summary',
              subtitle: _isSummarizing
                  ? 'i18n.quick_summary_generating'
                  : recording.summary != null
                  ? 'i18n.quick_summary_ready'
                  : null,
              chevron: false,
              trailing: Icon(
                _showSummary
                    ? CupertinoIcons.chevron_up
                    : CupertinoIcons.chevron_down,
                size: 14,
                color: IosColors.secondary,
              ),
              onTap: () => setState(() => _showSummary = !_showSummary),
            ),
          ],
        ),
        if (_showSummary)
          _summaryContent(
            recording: recording,
            activeVersion: activeVersion,
            summaryVersion: summaryVersion,
            waitingForText: waitingForText,
            busy: busy,
          ),
      ],
    );
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: timeline.length + 2,
      itemBuilder: (context, index) {
        if (index == 0) return overview;
        if (index > timeline.length) return summary;
        final row = _timelineRow(recording, timeline[index - 1], versions);
        return index == 1
            ? Padding(padding: const EdgeInsets.only(top: 10), child: row)
            : row;
      },
    );
  }

  Widget _summaryContent({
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
    return Padding(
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
                  if (summaryVersion != null || _isSummarizing) ...[
                    const SizedBox(height: 16),
                    CupertinoButton.filled(
                      onPressed: _isSummarizing
                          ? _cancelSummary
                          : (!busy && summaryVersion != null)
                          ? () => _summarize(recording, summaryVersion)
                          : null,
                      child: Text(
                        T(
                          _isSummarizing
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
                        onPressed: _isSummarizing
                            ? _cancelSummary
                            : (!busy && summaryVersion != null)
                            ? () => _summarize(recording, summaryVersion)
                            : null,
                        child: Text(
                          T(
                            _isSummarizing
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
                  height: 42,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        left: 22,
                        right: 22,
                        top: 7,
                        bottom: 7,
                        child: IgnorePointer(
                          child: QuickRecordingWaveform(
                            key: ValueKey(recording.id),
                            library: widget.library,
                            recording: recording,
                            totalMs: totalMs,
                            positionMs: currentMs,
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
                  Expanded(
                    child: Text(
                      '${formatRecordingDuration(currentMs)} / ${formatRecordingDuration(totalMs)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  Flexible(
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: Semantics(
                        toggled: _skipSilence,
                        child: CupertinoButton(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(44, 44),
                          onPressed: () =>
                              setState(() => _skipSilence = !_skipSilence),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _skipSilence
                                    ? CupertinoIcons.checkmark_circle_fill
                                    : CupertinoIcons.circle,
                                size: 14,
                                color: _skipSilence
                                    ? IosColors.blue
                                    : IosColors.secondary,
                              ),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  T('i18n.quick_skip_silence'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: IosColors.label,
                                  ),
                                ),
                              ),
                            ],
                          ),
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

  bool get _isSummarizing => _activeJob?.kind == AppTaskKind.recordingSummary;

  VoidCallback? get _cancelSummary =>
      _activeJob?.canCancel == true ? _activeJob!.cancel : null;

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
  ) => switch (item) {
    TimelineGapItem() => _gapRow(item),
    TimelineSilenceGroup() => _silenceGroupRow(recording, item, present),
    TimelinePartItem() => _partRow(recording, item.part, present),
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
                _partRow(recording, part, present),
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
  ) {
    final isCurrent = _playingPartIndex == part.index;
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
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              child: Column(
                spacing: 7,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final version in present)
                    _versionRow(context, part, version),
                ],
              ),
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
    final failed = part.failedFor(version);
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
      (_, null) => 'i18n.quick_cloud_not_transcribed',
      _ => 'i18n.quick_recording_no_speech',
    };
    return (
      turns: hasTurns ? turns : null,
      text: text,
      statusKey: statusKey,
      failed: failed,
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
        Row(
          children: [
            Container(
              width: 6,
              height: 6,
              margin: const EdgeInsetsDirectional.only(end: 6),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: CupertinoDynamicColor.resolve(
                  quickSpeakerColor(turns[i].speakers.first),
                  context,
                ),
              ),
            ),
            Flexible(
              child: Text(
                formatSpeakerLabel(turns[i].speakers),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: IosColors.label,
                ),
              ),
            ),
          ],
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
      _ => CupertinoIcons.cloud,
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
