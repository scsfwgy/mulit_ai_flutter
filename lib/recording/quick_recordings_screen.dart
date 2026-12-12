import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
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
import 'package:mulit_ai_flutter/recording/recording_media.dart';
import 'package:mulit_ai_flutter/recording/recording_capture.dart';
import 'package:path/path.dart' as p;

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

enum _DetailTab { transcript, summary, marks, operations }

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
  String _query = '';
  bool _searching = false;
  AudioPlayer? _preview;
  String? _previewID;
  bool _starting = false;

  Future<void> _stopPreview() async {
    final old = _preview;
    _preview = null;
    _previewID = null;
    if (mounted) setState(() {});
    await old?.dispose();
  }

  Future<void> _listen(QuickRecording item) async {
    final stop = _previewID == item.id;
    await _stopPreview();
    if (stop || !mounted || _phoneRecorder.isActive) return;
    final clips = item.parts.where((p) => p.hasAudio).iterator;
    final player = AudioPlayer();
    _preview = player;
    setState(() => _previewID = item.id);
    Future<void> next() async {
      if (!mounted || _preview != player) return;
      if (!clips.moveNext()) return _stopPreview();
      try {
        await player.play(DeviceFileSource(clips.current.path));
      } on Exception {
        if (!mounted || _preview != player) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(T('i18n.quick_recording_play_failed'))),
        );
        await _stopPreview();
      }
    }

    player.onPlayerComplete.listen((_) => next());
    await next();
  }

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
    _library.setForeground(
      state == AppLifecycleState.resumed ||
          (isDesktopApp && state == AppLifecycleState.inactive),
    );
  }

  @override
  void dispose() {
    unawaited(_preview?.dispose());
    if (widget.library != null) {
      WidgetsBinding.instance.removeObserver(this);
      _phoneRecorder.detachLibrary(_library);
    }
    super.dispose();
  }

  Future<void> _startPhoneRecording() async {
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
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

    if (_starting) return;
    setState(() => _starting = true);
    try {
      await _stopPreview();
      if (!mounted) return;
      final started = await recorder.start(
        library,
        onOpen: open,
        onFinish: (discarded) {
          if (messenger == null || !messenger.mounted) return;
          messenger.showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(T(discarded ? 'i18n.rec_short' : 'i18n.rec_saved')),
            ),
          );
        },
      );
      if (started) {
        unawaited(HapticFeedback.mediumImpact());
        if (mounted) recorder.openActive?.call();
      }
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(T('i18n.audio_capture_failed_try_again'))),
        );
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _openSettings() async {
    await _stopPreview();
    if (!mounted) return;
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
          if (_library.recordings.isNotEmpty && !_searching)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, 'search'),
              child: Text(T('i18n.rec_find')),
            ),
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
      case 'search':
        setState(() => _searching = true);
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
    final count = recording.speakerCount;
    return [
      duration,
      if (recording.phase != QuickRecordingPhase.finished) status,
      if (count > 0) F('i18n.rec_people', [count]),
      if (recording.summary != null)
        T('i18n.rec_summary_done')
      else if (recording.preview.isNotEmpty)
        T('i18n.rec_done')
      else if (recording.phase == QuickRecordingPhase.finished &&
          recording.hasAudio &&
          !recording.parts.every((p) => p.isPureSilence))
        T('i18n.rec_pending'),
      if (!recording.hasAudio && recording.parts.isNotEmpty)
        T('i18n.quick_audio_deleted_short'),
    ].join(' · ');
  }

  Widget _row(QuickRecording item, MaterialLocalizations locale) {
    final time = locale.formatTimeOfDay(
      TimeOfDay.fromDateTime(item.createdAt.toLocal()),
    );
    final title = item.displayTitle;
    final active = item.id == _phoneRecorder.activeId;
    final rawPreview = item.preview;
    final preview = title.isNotEmpty && rawPreview.startsWith(title)
        ? rawPreview
              .substring(title.length)
              .replaceFirst(RegExp(r'^[。！？.!?\s]+'), '')
        : rawPreview;
    return InkWell(
      onTap: active && _phoneRecorder.openActive != null
          ? _phoneRecorder.openActive
          : () async {
              await _stopPreview();
              if (!mounted) return;
              await Navigator.push<void>(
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
              );
            },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(13, 14, 8, 14),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: (active ? IosColors.destructive : IosColors.secondary)
                    .withValues(alpha: .09),
              ),
              child: Icon(
                active
                    ? CupertinoIcons.waveform
                    : item.fromPhone
                    ? (isDesktopApp
                          ? CupertinoIcons.desktopcomputer
                          : CupertinoIcons.device_phone_portrait)
                    : Icons.watch_outlined,
                semanticLabel: T(
                  item.fromPhone
                      ? (isDesktopApp
                            ? 'i18n.quick_desktop_record_start'
                            : 'i18n.quick_phone_record_start')
                      : 'i18n.rec_watch',
                ),
                size: 17,
                color: active ? IosColors.destructive : IosColors.secondary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title.isEmpty
                              ? recordingTitleWithNumber(item, time)
                              : title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: IosColors.label,
                          ),
                        ),
                      ),
                      if (title.isNotEmpty)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(start: 6),
                          child: Text(
                            time,
                            style: TextStyle(
                              color: IosColors.secondary,
                              fontSize: 12,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (_query.trim().isNotEmpty &&
                      preview.isNotEmpty &&
                      preview != title)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        preview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: IosColors.secondary,
                        ),
                      ),
                    ),
                  const SizedBox(height: 4),
                  Text(
                    _recordingSubtitle(item),
                    style: TextStyle(
                      fontSize: 13,
                      color: active
                          ? IosColors.destructive
                          : IosColors.secondary,
                    ),
                  ),
                ],
              ),
            ),
            if (item.hasAudio && !_phoneRecorder.isActive)
              CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: () => _listen(item),
                child: Icon(
                  _previewID == item.id
                      ? CupertinoIcons.stop_circle_fill
                      : CupertinoIcons.play_circle,
                  semanticLabel: T(
                    _previewID == item.id
                        ? 'i18n.quick_pause_audio'
                        : 'i18n.rec_listen',
                  ),
                  size: 28,
                  color: IosColors.blue,
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.all(8),
                child: Icon(
                  CupertinoIcons.chevron_right,
                  color: IosColors.secondary,
                  size: 14,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _recordingList() {
    final byDay = <DateTime, List<QuickRecording>>{};
    for (final recording in _library.recordings) {
      if (!recording.matches(_query)) continue;
      final day = DateUtils.dateOnly(recording.createdAt.toLocal());
      (byDay[day] ??= []).add(recording);
    }
    final days = byDay.keys.toList()..sort((a, b) => b.compareTo(a));
    final selected = _selectedDay;
    final visible = selected == null ? days : [selected];
    final locale = MaterialLocalizations.of(context);

    if (visible.isEmpty) {
      return Center(
        child: Text(
          T('i18n.rec_none'),
          style: TextStyle(color: IosColors.secondary),
        ),
      );
    }
    return ListView.builder(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.only(bottom: 24),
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
            for (final item in recordings) _row(item, locale),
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
            IconButton(
              tooltip: T('i18n.rec_start'),
              onPressed: _starting ? null : _startPhoneRecording,
              icon: Icon(
                CupertinoIcons.mic_fill,
                color: IosColors.destructive,
                size: 21,
              ),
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
            if (_searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 4, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: CupertinoSearchTextField(
                        autofocus: true,
                        placeholder: T('i18n.rec_find'),
                        onChanged: (q) => setState(() => _query = q),
                      ),
                    ),
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onPressed: () => setState(() {
                        _searching = false;
                        _query = '';
                      }),
                      child: Text(T('i18n.cancel')),
                    ),
                  ],
                ),
              ),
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
  bool _playerExpanded = false;

  static const _sections = {
    _DetailTab.transcript: 'i18n.quick_read_short',
    _DetailTab.summary: 'i18n.rec_summary',
    _DetailTab.marks: 'i18n.rec_marks',
    _DetailTab.operations: 'i18n.quick_tab_asr_operations',
  };

  Future<void> _chooseSection() async {
    final choice = await showAppModalPopup<_DetailTab>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        actions: [
          for (final entry in _sections.entries)
            CupertinoActionSheetAction(
              isDefaultAction: entry.key == _tab,
              onPressed: () => Navigator.pop(sheet, entry.key),
              child: Text(T(entry.value)),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (mounted && choice != null) setState(() => _tab = choice);
  }

  bool _compareMode = false;
  bool _showSegments = false;
  String _template = 'i18n.rec_smart';
  String _custom = '';
  double _speed = 1;
  bool _played = false;
  bool _capturing = false;
  int _savedAt = 0;
  static const _formats = {
    'i18n.rec_smart': '',
    'i18n.rec_meeting': 'i18n.rec_meeting_prompt',
    'i18n.rec_class': 'i18n.rec_class_prompt',
    'i18n.rec_interview': 'i18n.rec_interview_prompt',
    'i18n.rec_idea': 'i18n.rec_idea_prompt',
    'i18n.rec_custom': '',
  };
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
        if (!_isPreparingPlayback) _publishPlayback();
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
    _capturing = _phoneRecorder.activeId == widget.id;
    if (initial != null) {
      _playheadMs = widget.library
          .position(initial)
          .clamp(0, initial.timelineMs);
    }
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
    if (_capturing && _phoneRecorder.activeId != widget.id) {
      _capturing = false;
      final discarded = _phoneRecorder.lastDiscardedId == widget.id;
      if (!discarded) _tab = _DetailTab.transcript;
    }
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
    _remember();
    unawaited(RecordingMedia.close(this));
    _jobs.removeListener(_jobChanged);
    _phoneRecorder.removeListener(_phoneRecordingChanged);
    unawaited(_onPosition?.cancel());
    unawaited(_onState?.cancel());
    unawaited(_onComplete?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  void _publishPlayback() {
    if (!mounted || !_played) return;
    final item = widget.library.byId(widget.id);
    if (item == null || !item.hasAudio) return;
    unawaited(
      RecordingMedia.update(
        this,
        position: _playheadMs,
        duration: item.timelineMs,
        speed: _isPlaying ? _speed : 0,
        command: _command,
      ),
    );
  }

  Future<void> _command(MethodCall call) async {
    if (!mounted || _phoneRecorder.isActive || _isPreparingPlayback) return;
    final item = widget.library.byId(widget.id);
    if (item == null || !item.hasAudio) return;
    switch (call.method) {
      case 'play':
        if (!_isPlaying) await _togglePlay(item);
      case 'pause':
        if (_isPlaying) await _togglePlay(item);
      case 'toggle':
        await _togglePlay(item);
      case 'seek':
        if (call.arguments case final int ms) await _seekToTimeline(item, ms);
      case 'forward':
        await _seekToTimeline(item, _playheadMs + 15000);
      case 'back':
        await _seekToTimeline(item, _playheadMs - 15000);
    }
  }

  void _remember() {
    if (!_played) return;
    _savedAt = _playheadMs;
    final item = widget.library.byId(widget.id);
    if (item != null) {
      unawaited(
        widget.library.savePosition(
          widget.id,
          _playheadMs >= item.timelineMs ? 0 : _playheadMs,
        ),
      );
    }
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
      if ((_playheadMs - _savedAt).abs() >= 5000) _remember();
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
        _remember();
        unawaited(RecordingMedia.close(this));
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
      unawaited(RecordingMedia.close(this));
    });
  }

  Future<void> _togglePlay(QuickRecording recording) async {
    if (!recording.hasAudio) return;
    if (_isPlaying) {
      await _player?.pause();
      _remember();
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
      _remember();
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
      _playheadMs = recording.timelineMs;
      await _stopPlayback(resetPosition: false);
      return;
    }
    if (_isPlaying) {
      await _seekAndPlay(recording, target);
    } else {
      setState(() => _playheadMs = target.globalMs);
      _publishPlayback();
    }
  }

  Future<void> _seekAndPlay(
    QuickRecording recording,
    RecordingSeekTarget target,
  ) async {
    if (_phoneRecorder.isActive) return;
    _played = true;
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
        if (_speed != 1) {
          try {
            await player.setPlaybackRate(_speed);
          } on PlatformException {
            _speed = 1;
          }
        }
        if (mounted && generation == _playGeneration) {
          setState(() => _isPlaying = true);
          _publishPlayback();
        }
      }
    } on Exception {
      if (mounted && generation == _playGeneration) {
        unawaited(RecordingMedia.close(this));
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
          instructions: _template == "i18n.rec_custom"
              ? _custom
              : T(_formats[_template]!),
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
      if (isDesktopApp) {
        final stamp = recording.createdAt;
        String two(int value) => value.toString().padLeft(2, '0');
        final suggested =
            'AILink-Recording-${stamp.year}${two(stamp.month)}${two(stamp.day)}-${two(stamp.hour)}${two(stamp.minute)}.m4a';
        final location = await getSaveLocation(
          suggestedName: suggested.isEmpty ? p.basename(exportedPath) : suggested,
          acceptedTypeGroups: const [
            XTypeGroup(label: 'M4A', extensions: ['m4a']),
          ],
        );
        if (location != null && location.path != exportedPath) {
          await File(exportedPath).copy(location.path);
        }
      } else {
        final box = _moreKey.currentContext?.findRenderObject() as RenderBox?;
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(exportedPath, mimeType: 'audio/mp4')],
            sharePositionOrigin: box == null
                ? null
                : box.localToGlobal(Offset.zero) & box.size,
          ),
        );
      }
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

  bool _canCorrect(QuickRecording item) =>
      item.parts.any((p) => p.correctionSource != null);

  bool _canIdentify(QuickRecording item) =>
      supportsSenseVoice &&
      item.needsSpeakerLocalWork &&
      widget.library.diarizingId != item.id &&
      widget.library.speakerTranscribing?.$1 != item.id;

  Future<void> _showMoreMenu(QuickRecording recording) async {
    final transcript = quickRecordingFullText(
      recording,
      _effectiveVersion(recording),
    );
    final summary = recording.summary?.text.trim() ?? '';
    final present = _presentVersions(recording);
    final canCorrect = _canCorrect(recording);
    final canIdentify = _canIdentify(recording);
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
            onPressed: () => Navigator.pop(sheet, 'rename'),
            child: Text(T('i18n.rename')),
          ),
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
              child: Text(
                T(
                  isDesktopApp
                      ? 'i18n.quick_export_audio'
                      : 'i18n.quick_share_audio',
                ),
              ),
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
      case 'rename':
        await _editNote('title', T('i18n.rename'), recording.displayTitle);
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
      if (recording != null && _phoneRecorder.activeId == widget.id) {
        return Scaffold(
          backgroundColor: IosColors.background,
          appBar: iosAppBar(
            title:
                recording.notes.title ??
                _detailDate(context, recording.createdAt),
            actions: [
              IosNavButton(
                icon: CupertinoIcons.ellipsis_circle,
                tooltip: 'i18n.quick_more_actions',
                onPressed: () => showAppModalPopup<void>(
                  context: context,
                  builder: (sheet) => CupertinoActionSheet(
                    actions: [
                      CupertinoActionSheetAction(
                        onPressed: () {
                          Navigator.pop(sheet);
                          _editNote(
                            'title',
                            T('i18n.rename'),
                            recording.notes.title ?? '',
                          );
                        },
                        child: Text(T('i18n.rename')),
                      ),
                    ],
                    cancelButton: CupertinoActionSheetAction(
                      onPressed: () => Navigator.pop(sheet),
                      child: Text(T('i18n.cancel')),
                    ),
                  ),
                ),
              ),
            ],
            leading: IosNavButton(
              icon: CupertinoIcons.chevron_down,
              onPressed: () => Navigator.maybePop(context),
            ),
          ),
          body: GestureDetector(
            onVerticalDragEnd: (e) {
              if ((e.primaryVelocity ?? 0) > 400) Navigator.maybePop(context);
            },
            child: RecordingCapture(
              recorder: _phoneRecorder,
              item: recording,
              mark: () => _addMark(_phoneRecorder.elapsedMs),
            ),
          ),
        );
      }
      return Scaffold(
        backgroundColor: IosColors.background,
        appBar: iosAppBar(
          title: recording == null
              ? T('i18n.quick_recordings')
              : _detailDate(context, recording.createdAt),
          titleWidget: recording == null
              ? null
              : CupertinoButton(
                  key: const ValueKey('recording-section'),
                  onPressed: _chooseSection,
                  padding: EdgeInsets.zero,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              recording.notes.title ??
                                  _detailDate(context, recording.createdAt),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: IosColors.label,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(
                            CupertinoIcons.chevron_down,
                            size: 13,
                            color: IosColors.secondary,
                          ),
                        ],
                      ),
                      Text(
                        '${T(_sections[_tab]!)} · ${_appBarSubtitle(recording)}',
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
                ),
          leading: IosNavButton(
            icon: CupertinoIcons.back,
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            if (recording != null && _phoneRecorder.activeId != widget.id) ...[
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
          _statusBanner(recording: recording, speakerRetry: speakerRetry),
          Expanded(
            child: switch (_tab) {
              _DetailTab.operations => _operationsTab(
                recording: recording,
                present: present,
                activeVersion: activeVersion,
                retry: retry,
                busy: busy,
              ),
              _DetailTab.marks => _marks(recording),
              _DetailTab.summary => ListView(
                children: [
                  if (_isSummarizing)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Center(
                        child: Text(T('i18n.quick_summary_generating')),
                      ),
                    ),
                  IosSection(
                    footer: T('i18n.rec_cost'),
                    children: [
                      IosRow(
                        title: 'i18n.rec_template',
                        subtitle: _template == 'i18n.rec_custom'
                            ? _custom
                            : T(_template),
                        onTap: busy ? null : _chooseTemplate,
                      ),
                    ],
                  ),
                  _summaryContent(
                    recording: recording,
                    activeVersion: activeVersion,
                    summaryVersion: summaryVersion,
                    waitingForText: transcribing || recording.waitingForWatch,
                    busy: busy,
                  ),
                ],
              ),
              _DetailTab.transcript => _transcriptTab(
                recording: recording,
                activeVersion: activeVersion,
                hasText: hasText,
                transcribing: transcribing,
              ),
            },
          ),
          if (!_phoneRecorder.isActive &&
              recording.hasAudio &&
              MediaQuery.viewInsetsOf(context).bottom == 0)
            _playerBar(recording),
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
        message: Text(
          "${T('i18n.rec_local')} · SenseVoice / Qwen\n${T('i18n.rec_cloud')}",
        ),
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
          if (!_compareMode)
            CupertinoActionSheetAction(
              onPressed: () {
                Navigator.pop(sheet);
                final item = widget.library.byId(widget.id);
                if (item != null) _chooseAsrForRecording(item);
              },
              child: Text(T('i18n.quick_recording_asr')),
            ),
          if (!_compareMode &&
              _activeJob == null &&
              !_preparingJob &&
              !_exporting)
            if (widget.library.byId(widget.id) case final item?) ...[
              if (_canIdentify(item))
                CupertinoActionSheetAction(
                  onPressed: () {
                    Navigator.pop(sheet);
                    _identifySpeakers(item);
                  },
                  child: Text(T('i18n.quick_speakers_identify')),
                ),
              if (_canCorrect(item))
                CupertinoActionSheetAction(
                  onPressed: () {
                    Navigator.pop(sheet);
                    _correct(item);
                  },
                  child: Text(T('i18n.quick_correct_text')),
                ),
            ],
          if (present.length > 1)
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
      position: _playheadMs,
      playing: _isPlaying,
      onSeek: (ms) => _jump(recording, ms),
      onVersion: () =>
          _showTranscriptVersions(_presentVersions(recording), activeVersion),
      onSpeaker: (id) => _editNote(
        'speaker/$id',
        T('i18n.rec_speaker'),
        recording.notes.speaker(id),
      ),
      onEdit: (key, body, raw) =>
          _editNote(key, T('i18n.rec_edit'), body, raw: raw),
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
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: timeline.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) return overview;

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

  Future<String?> _prompt(
    String title,
    String initial, {
    bool multi = false,
    bool restore = false,
  }) async {
    var text = initial;
    return showCupertinoDialog<String>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(title),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: CupertinoTextFormFieldRow(
            initialValue: initial,
            padding: EdgeInsets.zero,
            autofocus: true,
            placeholder: initial.isEmpty ? title : null,
            maxLines: multi ? 7 : 1,
            onChanged: (v) => text = v,
          ),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog),
            child: Text(T('i18n.cancel')),
          ),
          if (restore)
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, ''),
              child: Text(T('i18n.rec_restore')),
            ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(dialog, text.trim()),
            child: Text(T('i18n.save')),
          ),
        ],
      ),
    );
  }

  Future<bool> _writeNote(String key, String? value) async {
    try {
      await widget.library.updateNote(widget.id, key, value);
      return true;
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(T('i18n.rec_fail'))));
      }
      return false;
    }
  }

  Future<void> _editNote(
    String key,
    String title,
    String initial, {
    String? raw,
  }) async {
    final value = await _prompt(
      title,
      initial,
      multi: raw != null,
      restore: raw != null && initial != raw,
    );
    if (value != null && value != initial && mounted) {
      await _writeNote(key, value.isEmpty || value == raw ? null : value);
    }
  }

  Future<void> _addMark(int ms) async {
    final item = widget.library.byId(widget.id);
    if (item == null) return;
    final time = ms == item.timelineMs && ms > 0 ? ms - 1 : ms;
    if (item.notes.marks.containsKey(time)) return;
    if (!await _writeNote('mark/$time', '')) return;
    if (!mounted) return;
    unawaited(HapticFeedback.selectionClick());
    if (_tab != _DetailTab.marks && _phoneRecorder.activeId != widget.id) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              F('i18n.rec_mark_added', [formatRecordingDuration(time)]),
            ),
            duration: const Duration(seconds: 1),
          ),
        );
    }
  }

  Widget _marks(QuickRecording item) {
    final marks = item.notes.marks;
    final times = marks.keys.toList()..sort();
    return ListView(
      children: [
        IosSection(
          footer: times.isEmpty ? T('i18n.rec_empty') : null,
          children: [
            if (item.hasAudio)
              IosRow(
                leading: Icon(
                  CupertinoIcons.bookmark_fill,
                  color: IosColors.blue,
                ),
                title: 'i18n.rec_add',
                subtitle: formatRecordingDuration(_playheadMs),
                onTap: () => _addMark(_playheadMs),
                chevron: false,
              ),
            for (final (i, ms) in times.indexed)
              IosRow(
                title: marks[ms]!.isEmpty
                    ? F('i18n.rec_mark', [i + 1])
                    : marks[ms]!,
                titleMaxLines: 3,
                subtitle: formatRecordingDuration(ms),
                leading: Icon(
                  item.hasAudio
                      ? CupertinoIcons.play_circle
                      : CupertinoIcons.bookmark,
                  color: IosColors.blue,
                ),
                onTap: item.hasAudio ? () => _jump(item, ms) : null,
                chevron: false,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: T('i18n.rec_note'),
                      icon: Icon(
                        CupertinoIcons.pencil,
                        color: IosColors.blue,
                        size: 20,
                      ),
                      onPressed: () async {
                        final value = await _prompt(
                          T('i18n.rec_note'),
                          marks[ms]!,
                        );
                        if (value != null && mounted) {
                          await _writeNote('mark/$ms', value);
                        }
                      },
                    ),
                    IconButton(
                      tooltip: T('i18n.delete'),
                      icon: Icon(
                        CupertinoIcons.trash,
                        color: IosColors.destructive,
                        size: 19,
                      ),
                      onPressed: () async {
                        if (!await _writeNote('mark/$ms', null) || !mounted) {
                          return;
                        }
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(
                              content: Text(T('i18n.rec_removed')),
                              action: SnackBarAction(
                                label: T('i18n.rec_undo'),
                                onPressed: () {
                                  if (mounted) {
                                    _writeNote('mark/$ms', marks[ms]);
                                  }
                                },
                              ),
                            ),
                          );
                      },
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _jump(QuickRecording item, int time) async {
    final target = resolveRecordingPosition(item, time, skipSilence: false);
    if (target != null) await _seekAndPlay(item, target);
  }

  Future<void> _chooseTemplate() async {
    final choice = await showAppModalPopup<String>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        title: Text(T('i18n.rec_template')),
        actions: [
          for (final key in _formats.keys)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, key),
              child: Text(T(key)),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'i18n.rec_custom') {
      final custom = await _prompt(T(choice), _custom, multi: true);
      if (custom == null || custom.isEmpty || !mounted) return;
      _custom = custom;
    }
    setState(() => _template = choice);
  }

  Future<void> _chooseSpeed() async {
    final speed = await showAppModalPopup<double>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        title: Text(T('i18n.rec_rate')),
        actions: [
          for (final value in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(sheet, value),
              child: Text('$value×'),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (speed == null || !mounted) return;
    try {
      if (_player?.source != null) await _player?.setPlaybackRate(speed);
      if (mounted) setState(() => _speed = speed);
      _publishPlayback();
    } on Exception {
      if (mounted) {
        setState(() => _error = T('i18n.quick_recording_play_failed'));
      }
    }
  }

  Widget _playButton(QuickRecording recording, double size) => IconButton(
    tooltip: T(_isPlaying ? 'i18n.quick_pause_audio' : 'i18n.quick_play_audio'),
    padding: EdgeInsets.zero,
    icon: Icon(
      _isPlaying
          ? CupertinoIcons.pause_circle_fill
          : CupertinoIcons.play_circle_fill,
      size: size,
      color: IosColors.blue,
    ),
    onPressed: () => _togglePlay(recording),
  );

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
          padding: EdgeInsets.fromLTRB(
            12,
            _playerExpanded ? 6 : 0,
            12,
            _playerExpanded ? 8 : 0,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!_playerExpanded)
                Row(
                  children: [
                    _playButton(recording, 34),
                    Expanded(
                      child: CupertinoButton(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        onPressed: () => setState(() => _playerExpanded = true),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Text(
                                '${formatRecordingDuration(currentMs)} / ${formatRecordingDuration(totalMs)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: IosColors.secondary,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            Icon(
                              CupertinoIcons.chevron_up,
                              size: 16,
                              color: IosColors.secondary,
                              semanticLabel: T('i18n.rec_expand_player'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                )
              else ...[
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
                            unawaited(
                              _seekToTimeline(recording, value.round()),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                Row(
                  children: [
                    Text(
                      '${formatRecordingDuration(currentMs)} / ${formatRecordingDuration(totalMs)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: IosColors.secondary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const Spacer(),
                    Flexible(
                      child: CupertinoButton(
                        minimumSize: const Size(36, 32),
                        padding: EdgeInsets.zero,
                        onPressed: () =>
                            setState(() => _skipSilence = !_skipSilence),
                        child: Text(
                          "${_skipSilence ? '✓ ' : ''}${T('i18n.quick_skip_silence')}",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: _skipSilence
                                ? IosColors.blue
                                : IosColors.secondary,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: T('i18n.rec_collapse_player'),
                      icon: Icon(
                        CupertinoIcons.chevron_down,
                        size: 16,
                        color: IosColors.secondary,
                      ),
                      onPressed: () => setState(() => _playerExpanded = false),
                    ),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: _chooseSpeed,
                      child: Text(
                        '$_speed×',
                        style: TextStyle(fontSize: 15, color: IosColors.blue),
                      ),
                    ),
                    IconButton(
                      tooltip: T('i18n.rec_back'),
                      icon: Icon(
                        CupertinoIcons.gobackward_15,
                        color: IosColors.label,
                      ),
                      onPressed: () => _seekToTimeline(
                        recording,
                        (currentMs - 15000).clamp(0, totalMs),
                      ),
                    ),
                    _playButton(recording, 46),
                    IconButton(
                      tooltip: T('i18n.rec_forward'),
                      icon: Icon(
                        CupertinoIcons.goforward_15,
                        color: IosColors.label,
                      ),
                      onPressed: () => _seekToTimeline(
                        recording,
                        (currentMs + 15000).clamp(0, totalMs),
                      ),
                    ),
                    IconButton(
                      tooltip: T('i18n.rec_add'),
                      icon: Icon(
                        CupertinoIcons.bookmark,
                        color: IosColors.blue,
                      ),
                      onPressed: () => _addMark(currentMs),
                    ),
                  ],
                ),
              ],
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
        : mergeConsecutiveSpeakerTurns([
            for (final t in rawTurns)
              RecordingSpeakerTurn(
                t.startMs,
                t.speakers,
                part.turnText(version, t),
              ),
          ]);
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
                widget.library
                    .byId(widget.id)!
                    .notes
                    .speakers(turns[i].speakers),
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
