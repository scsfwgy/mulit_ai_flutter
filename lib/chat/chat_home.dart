// AI Link 聊天主页：ChatHome 及其状态机。
// 由 lib/main.dart 拆分而来；入口与应用外壳仍在 lib/main.dart。
import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart' as files;
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mulit_ai_flutter/agent/agent_runner.dart';
import 'package:mulit_ai_flutter/agent/agent_screen.dart';
import 'package:mulit_ai_flutter/agent/agent_presentation.dart';
import 'package:mulit_ai_flutter/agent/agent_store.dart';
import 'package:mulit_ai_flutter/agent/agent_policy.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_feature_hints.dart';
import 'package:mulit_ai_flutter/agent/chat_agent_card.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/chat/attachment_picker.dart';
import 'package:mulit_ai_flutter/chat/chat_context_screen.dart';
import 'package:mulit_ai_flutter/chat/chat_message_meta.dart';
import 'package:mulit_ai_flutter/chat/chat_model_selector.dart';
import 'package:mulit_ai_flutter/chat/chat_model_title.dart';
import 'package:mulit_ai_flutter/chat/chat_more_menu.dart';
import 'package:mulit_ai_flutter/chat/chat_scroll.dart';
import 'package:mulit_ai_flutter/chat/chat_draft_store.dart';
import 'package:mulit_ai_flutter/core/chat_draft.dart';
import 'package:mulit_ai_flutter/chat/chat_streaming_reply.dart';
import 'package:mulit_ai_flutter/chat/desktop_chat.dart';
import 'package:mulit_ai_flutter/chat/incoming_share.dart';
import 'package:mulit_ai_flutter/chat/memory_coordinator.dart';
import 'package:mulit_ai_flutter/chat/message_copy.dart';
import 'package:mulit_ai_flutter/chat/project_screen.dart';
import 'package:mulit_ai_flutter/chat/topic_screen.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_composer.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_error_card.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_welcome.dart';
import 'package:mulit_ai_flutter/chat/widgets/desktop_attachment_drop.dart';
import 'package:mulit_ai_flutter/chat/widgets/message_bubble.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/core/app_preferences.dart';
import 'package:mulit_ai_flutter/core/apple_purchases.dart';
import 'package:mulit_ai_flutter/core/attachment_store.dart';
import 'package:mulit_ai_flutter/core/chat_attachment.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/core/project.dart';
import 'package:mulit_ai_flutter/core/project_store.dart';
import 'package:mulit_ai_flutter/core/storefront_policy.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/provider/provider_screen.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_phone_recorder.dart';
import 'package:mulit_ai_flutter/recording/quick_recordings_screen.dart';
import 'package:mulit_ai_flutter/search/search_service.dart';
import 'package:mulit_ai_flutter/search/search_settings_screen.dart';
import 'package:mulit_ai_flutter/settings/purchase_screen.dart';
import 'package:mulit_ai_flutter/settings/settings_screen.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:mulit_ai_flutter/voice/voice_recording.dart';
import 'package:mulit_ai_flutter/voice/voice_recording_overlay.dart';
import 'package:mulit_ai_flutter/voice/voice_selection.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';
import 'package:mulit_ai_flutter/watch/watch_chat.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';

enum _AttachmentSource { camera, image, file }

class ChatHome extends StatefulWidget {
  const ChatHome({super.key, this.onReady});
  final VoidCallback? onReady;
  @override
  State<ChatHome> createState() => _ChatHomeState();
}

class _ChatHomeState extends State<ChatHome> with WidgetsBindingObserver {
  static const _watchUpdates = MethodChannel('between_models/watch_updates');
  static const _desktopMenu = MethodChannel('between_models/desktop_menu');
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _desktopNavigator = GlobalKey<NavigatorState>();
  final _desktopRevision = ValueNotifier<int>(0);
  bool _desktopWide = false;
  NavigatorState get _navigation =>
      isDesktopApp ? _desktopNavigator.currentState! : Navigator.of(context);

  Future<T?> _pushRoute<T>(PageRoute<T> route, {bool resetToChat = false}) {
    if (isDesktopApp && resetToChat) {
      _inputFocus.unfocus();
      _navigation.popUntil((route) => route.isFirst);
    }
    return _navigation.push(route);
  }

  void _showDesktopChat() {
    if (!isDesktopApp) return;
    _navigation.popUntil((route) => route.isFirst);
  }

  final _input = TextEditingController();
  List<ChatAttachment> _attachments = [];
  final _drafts = ChatDraftStore();
  Timer? _draftTimer;
  bool _draftReady = false;
  bool _switchingDraft = false;
  bool _draftSaveFailed = false;
  String get _draftKey =>
      chatDraftKey(topicId: _topic?.id, projectId: _draftProjectId);
  ChatDraft get _composition =>
      ChatDraft(text: _input.text, attachments: List.of(_attachments));

  void _draftChanged() {
    if (!_draftReady || _switchingDraft) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(
      const Duration(milliseconds: 350),
      () => unawaited(_saveDraft()),
    );
  }

  Future<bool> _saveDraft() async {
    _draftTimer?.cancel();
    if (!_draftReady) return true;
    try {
      await _drafts.save(_draftKey, _composition);
      _draftSaveFailed = false;
      return true;
    } catch (_) {
      if (mounted && !_draftSaveFailed) _notify(T('i18n.draft_save_failed'));
      _draftSaveFailed = true;
      return false;
    }
  }

  Future<void> _restoreDraft() async {
    _draftTimer?.cancel();
    _draftReady = false;
    final key = _draftKey;
    // Never show another conversation's input while loading this draft.
    _input.clear();
    _attachments = [];
    final draft = await _drafts.read(key);
    if (!mounted || key != _draftKey) return;
    setState(() {
      _input.value = TextEditingValue(
        text: draft.text,
        selection: TextSelection.collapsed(offset: draft.text.length),
      );
      _attachments = List.of(draft.attachments);
      _draftReady = true;
    });
  }

  Future<bool> _draftToProject(
    ProviderConfig? provider,
    String? model,
    int? projectId,
  ) async {
    if (_switchingDraft) return false;
    setState(() => _switchingDraft = true);
    try {
      if (!await _saveDraft() || !mounted) return false;
      final sourceKey = _draftKey;
      final targetKey = chatDraftKey(projectId: projectId);
      final source = _composition;
      final target = await _drafts.read(targetKey);
      if (!source.isEmpty && sourceKey != targetKey && !target.isEmpty) {
        if (!mounted) return false;
        final confirmed = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(T('i18n.draft_replace_title')),
            content: Text(T('i18n.draft_replace_detail')),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(T('i18n.cancel')),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(T('i18n.draft_replace_action')),
              ),
            ],
          ),
        );
        if (confirmed != true) return false;
      }
      if (!source.isEmpty && sourceKey != targetKey) {
        await _drafts.save(targetKey, source, moveFrom: sourceKey);
        final kept = source.attachments.map((a) => a.fileName).toSet();
        try {
          await AttachmentStore.instance.delete(
            target.attachments
                .where((a) => !kept.contains(a.fileName))
                .toList(),
          );
        } catch (_) {}
      }
      if (!mounted) return false;
      _beginDraft(provider, model, projectId);
      await _restoreDraft();
      return true;
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = T('i18n.draft_load_failed');
          _errorAction = ChatErrorAction.none;
        });
      }
      return false;
    } finally {
      if (mounted) setState(() => _switchingDraft = false);
    }
  }

  bool _pickingAttachment = false;
  Timer? _shareTimer;
  bool _checkingShare = false;
  bool _sharePending = true;
  final _receivedShares = <String>{};
  final _deferredShares = <String>{};
  final _inputFocus = FocusNode();
  final _recorder = AudioRecorder();
  final _player = AudioPlayer();
  PcmVoiceRecording? _pcmRecording;
  String? _playingPath;
  bool _recording = false;
  bool _voiceMode = false;
  bool _voicePointerDown = false;
  int? _voicePointer;
  double _voiceStartX = 0;
  OverlayEntry? _voiceOverlay;
  final _recordElapsedMs = ValueNotifier<int>(0);
  final _recordLevel = ValueNotifier<double>(.1);
  final _voiceReleaseAction = ValueNotifier<VoiceReleaseAction>(
    VoiceReleaseAction.send,
  );
  final _recordClock = Stopwatch();
  StreamSubscription<Amplitude>? _amplitudeSubscription;
  String? _transcriptionStatusKey;
  bool get _transcribing => _transcriptionStatusKey != null;
  String? _recordingAsrId;
  bool get _recordingWithLocalAsr =>
      supportsSenseVoice && isPhoneLocalAsr(_recordingAsrId);
  bool get _recordingWithSystemVoice =>
      supportsSystemVoice && _recordingAsrId == systemVoiceId;
  bool _preparingVoiceRecording = false;
  bool _systemSpeechPlaying = false;
  int _transcriptionGeneration = 0;
  AppTask? _dictationTask;
  String get _speechLocale => AppPreferences.instance.english
      ? 'en-US'
      : I18n.current == AppLanguage.zhTW
      ? 'zh-TW'
      : 'zh-CN';
  bool _canSpeak = false;
  int _speechCheckRevision = 0;
  bool _speechCheckPending = false;
  Timer? _speechRetryTimer;
  StreamSubscription<bool>? _protectedDataChanges;
  int? _speechMessageId;
  SpeechPlaybackState _speechState = SpeechPlaybackState.idle;
  bool get _playing => _speechState != SpeechPlaybackState.idle;
  int _speechGeneration = 0;
  AppTask? _speechTask;
  VoiceClient? _speechClient;
  StreamSubscription<void>? _playbackCompletion;
  Timer? _recordTimer;
  final _chatScroll = ChatScrollController();
  final _revealKey = GlobalKey();
  int? _revealMessageId;
  Timer? _revealTimer;
  List<ProviderConfig> _providers = [];
  Set<int> _restrictedProviderIds = {};
  List<ChatTopic> _topics = [];
  List<ChatMessage> _messages = [];
  ChatTopic? _topic;
  int? _draftProjectId;
  ProjectSelection _topicProjectFilter = const ProjectSelection(null);
  int _chatLocationRevision = 0;
  List<ChatProject> _projects = [];
  List<KnowledgeSource> _replyKnowledge = [];
  int? get _currentProjectId =>
      _topic?.projectId ?? (_topic == null ? _draftProjectId : null);
  int? _draftProviderId;
  String? _draftModel;
  bool? _draftMemoryOverride;
  ModelApiClient? _activeClient;
  AgentRunner? _agentRunner;
  StreamSubscription<AgentTask>? _agentUpdates;
  bool get _agentRunningHere =>
      AgentRunner.active?.currentTask?.topicId == _topic?.id &&
      AgentRunner.active?.currentTask?.status == 'running';
  Map<int, AgentTask> _agentTasks = {};
  bool _globalMemoryActive = false;
  final _titleClients = <ModelApiClient>{};
  final _memory = MemoryCoordinator();
  final _reply = ValueNotifier<String>('');
  bool _contextTrimmed = false;
  final _replyElapsedMs = ValueNotifier<int>(0);
  Timer? _replyTimer;
  String? _error;
  ChatErrorAction _errorAction = ChatErrorAction.none;
  bool _loading = true;
  bool _starting = false;
  bool _sending = false;
  bool _searchEnabled = false;
  bool _searching = false;
  List<SearchSource> _replySources = const [];
  StreamSubscription<void>? _watchConfigSubscription;
  bool _watchConfigPending = false;
  bool _watchConfigSyncing = false;
  bool _watchProcessing = false;
  bool _cancelRequested = false;
  int? _sendingTopicId;

  int? get _currentProviderId => _topic?.providerId ?? _draftProviderId;
  String? get _currentModel => _topic?.model ?? _draftModel;
  bool get _hasDraft => _draftProviderId != null && _draftModel != null;

  @override
  void initState() {
    super.initState();
    _input.addListener(_draftChanged);
    _agentUpdates = AgentRunner.updates.listen((task) {
      if (!mounted ||
          task.topicId != _topic?.id ||
          task.userMessageId == null ||
          _agentRunner?.currentTask?.id == task.id) {
        return;
      }
      setState(() => _agentTasks[task.userMessageId!] = task);
      if (AgentRunner.active == null) unawaited(_load());
    });
    if (supportsIncomingShare) {
      IncomingShare.channel.setMethodCallHandler((call) async {
        if (call.method == 'failed' && mounted) {
          _notify(T('i18n.share_import_failed'));
        }
        if (call.method == 'changed') {
          _sharePending = true;
          await _receiveShare();
        }
      });
    }
    if (isDesktopApp) {
      _desktopMenu.setMethodCallHandler((call) async {
        if (!mounted || Navigator.of(context).canPop()) return;
        if (call.method == 'newConversation') await _newTopic();
        if (call.method == 'settings') await _openSettings();
      });
    }
    _watchUpdates.setMethodCallHandler((call) async {
      if (call.method == 'changed' && mounted && !_sending && !_starting) {
        await _load();
      }
    });
    WidgetsBinding.instance.addObserver(this);
    ApplePurchases.instance.start();
    ApplePurchases.instance.addListener(_purchaseChanged);
    StorefrontPolicy.instance.addListener(_storefrontChanged);
    if (supportsWatchCompanion) {
      _watchConfigSubscription = ChatStore.instance.watchConfigurationChanges
          .listen((_) {
            unawaited(_syncWatchConfiguration());
          });
      unawaited(_syncWatchConfiguration());
    }
    unawaited(_removeStaleVoiceFiles(DateTime.now()));
    _playbackCompletion = _player.onPlayerComplete.listen((_) {
      final path = _playingPath;
      _playingPath = null;
      if (path != null) File(path).delete().catchError((_) => File(path));
      if (mounted) {
        setState(() {
          _speechState = SpeechPlaybackState.idle;
          _speechMessageId = null;
        });
      }
    });
    unawaited(
      _load().then((_) async {
        if (kDebugMode &&
            const bool.fromEnvironment('AILINK_RECORDINGS') &&
            supportsSenseVoice &&
            mounted) {
          unawaited(_openQuickRecordings(context));
        }
        await _recoverAttachments();
        if (supportsIncomingShare && mounted) {
          _shareTimer = Timer.periodic(const Duration(seconds: 2), (_) {
            unawaited(_receiveShare());
          });
          await _receiveShare();
        }
      }),
    );
  }

  Future<void> _receiveShare() async {
    if (!_sharePending ||
        !supportsIncomingShare ||
        !mounted ||
        _loading ||
        _attachmentBusy ||
        _checkingShare ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        Navigator.of(context).canPop()) {
      return;
    }
    _checkingShare = true;
    try {
      final share = await IncomingShare.peek();
      if (!mounted) return;
      if (share == null || _deferredShares.contains(share.id)) {
        _sharePending = false;
        return;
      }
      if (_receivedShares.contains(share.id)) {
        await share.acknowledge();
        return;
      }
      _deferredShares.add(share.id);
      final revision = _chatLocationRevision;
      final shareTarget = chatDraftKey();
      final targetDraft = await _drafts.read(shareTarget);
      if (!mounted) return;
      if (_input.text.isNotEmpty ||
          _attachments.isNotEmpty ||
          !targetDraft.isEmpty) {
        final accept = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(T('i18n.share_received')),
            content: Text(T('i18n.share_replace_draft')),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(T('i18n.share_later')),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(T('i18n.share_open')),
              ),
            ],
          ),
        );
        if (accept != true) return;
      }
      if (!mounted || _attachmentBusy || revision != _chatLocationRevision) {
        return;
      }
      _closeTopics();
      setState(() => _pickingAttachment = true);
      List<ChatAttachment> imported;
      try {
        imported = await share.import(AttachmentStore.instance);
      } catch (error) {
        if (!mounted) return;
        final discard = await showCupertinoDialog<bool>(
          context: context,
          builder: (context) => CupertinoAlertDialog(
            title: Text(T('i18n.share_import_failed')),
            content: Text(
              error is AttachmentException
                  ? error.toString()
                  : T('i18n.attachment_unavailable'),
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(context, false),
                child: Text(T('i18n.share_later')),
              ),
              CupertinoDialogAction(
                isDestructiveAction: true,
                onPressed: () => Navigator.pop(context, true),
                child: Text(T('i18n.delete')),
              ),
            ],
          ),
        );
        if (discard == true) await share.acknowledge();
        return;
      }
      if (!mounted) {
        await AttachmentStore.instance.delete(imported);
        return;
      }
      final previous = _providers
          .where((p) => p.id == _currentProviderId)
          .firstOrNull;
      final provider = previous ?? _providers.firstOrNull;
      final model = previous == null ? provider?.model : _currentModel;
      if (!await _saveDraft()) {
        await AttachmentStore.instance.delete(imported);
        return;
      }
      try {
        await _drafts.save(shareTarget, ChatDraft(attachments: imported));
      } catch (_) {
        await AttachmentStore.instance.delete(imported);
        rethrow;
      }
      try {
        await AttachmentStore.instance.delete(targetDraft.attachments);
      } catch (_) {}
      if (!mounted) return;
      _draftReady = false;
      _beginDraft(provider, model, null);
      _input.clear();
      setState(() {
        _attachments = imported;
        _topicProjectFilter = const ProjectSelection(null);
        _voiceMode = false;
      });
      _draftReady = true;
      // Mark before ack so a transient native cleanup failure cannot duplicate a draft.
      _receivedShares.add(share.id);
      await share.acknowledge();
      if (mounted) _inputFocus.requestFocus();
    } on MissingPluginException {
      _sharePending = false;
      // Native sharing is unavailable in widget tests and desktop builds.
    } catch (error) {
      _sharePending = false;
      if (mounted) {
        _notify(
          error is AttachmentException
              ? error.toString()
              : T('i18n.share_import_failed'),
        );
      }
    } finally {
      if (mounted && _checkingShare) setState(() => _pickingAttachment = false);
      _checkingShare = false;
    }
  }

  Future<void> _removeStaleVoiceFiles(DateTime startedAt) async {
    try {
      final directory = await getTemporaryDirectory();
      await for (final entity in directory.list()) {
        final name = entity.uri.pathSegments.last;
        if (entity is File &&
            (name.startsWith('voice_') && name.endsWith('.wav') ||
                name.startsWith('reply_') &&
                    (name.endsWith('.wav') || name.endsWith('.mp3'))) &&
            (await entity.lastModified()).isBefore(startedAt)) {
          await entity.delete();
        }
      }
    } catch (_) {
      // Temporary files are also removed after each request and playback.
    }
  }

  @override
  void dispose() {
    unawaited(_agentUpdates?.cancel());
    _shareTimer?.cancel();
    _speechRetryTimer?.cancel();
    unawaited(_protectedDataChanges?.cancel());
    if (supportsIncomingShare) IncomingShare.channel.setMethodCallHandler(null);
    _revealTimer?.cancel();
    _input.removeListener(_draftChanged);
    _draftTimer?.cancel();
    unawaited(_saveDraft());
    if (isDesktopApp) _desktopMenu.setMethodCallHandler(null);
    _desktopRevision.dispose();
    _watchUpdates.setMethodCallHandler(null);
    unawaited(_watchConfigSubscription?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    ApplePurchases.instance.removeListener(_purchaseChanged);
    StorefrontPolicy.instance.removeListener(_storefrontChanged);
    _recordTimer?.cancel();
    _hideVoiceOverlay();
    _recordElapsedMs.dispose();
    _recordLevel.dispose();
    _voiceReleaseAction.dispose();
    if (_amplitudeSubscription case final subscription?) {
      unawaited(subscription.cancel());
    }
    if (_recording) _recorder.cancel();
    _recorder.dispose();
    _speechGeneration++;
    _transcriptionGeneration++;
    _dictationTask?.cancel();
    _dictationTask?.finish();
    _speechTask?.finish();
    if (supportsSystemVoice) {
      unawaited(SystemVoice.stop());
      unawaited(SystemVoice.cancelRecognition());
    }
    _speechClient?.close();
    unawaited(_playbackCompletion?.cancel());
    _player.dispose();
    unawaited(_pcmRecording?.discard());
    if (_playingPath case final path?) {
      File(path).delete().catchError((_) => File(path));
    }
    _inputFocus.dispose();
    _activeClient?.cancel();
    (_agentRunner ?? AgentRunner.active)?.pause();
    _replyTimer?.cancel();
    _replyElapsedMs.dispose();
    _reply.dispose();
    for (final client in _titleClients) {
      client.cancel();
    }
    _memory.dispose();
    _input.dispose();
    _chatScroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      (_agentRunner ?? AgentRunner.active)?.pause();
    }
    if (state == AppLifecycleState.resumed) {
      _retrySpeechCheck();
      _deferredShares.clear();
      _sharePending = true;
      unawaited(_receiveShare());
      unawaited(ApplePurchases.instance.refresh());
      unawaited(_syncWatchConfiguration());
    } else {
      unawaited(_saveDraft());
      final wasHolding = _voicePointerDown;
      _voicePointerDown = false;
      _voicePointer = null;
      _voiceReleaseAction.value = VoiceReleaseAction.send;
      _hideVoiceOverlay();
      if (wasHolding && mounted) setState(() {});
      if (_recording) unawaited(_cancelRecording());
      if (supportsSystemVoice) {
        _transcriptionGeneration++;
        _dictationTask?.cancel();
        _dictationTask?.finish();
        unawaited(SystemVoice.cancelRecognition());
        if (_systemSpeechPlaying) unawaited(SystemVoice.stop());
      }
    }
  }

  void _storefrontChanged() {
    if (!mounted) return;
    if (_activeClient?.provider case final provider?) {
      if (StorefrontPolicy.instance.blocks(
        provider.baseUrl,
        presetId: provider.presetId,
        model: provider.model,
      )) {
        _activeClient?.cancel();
      }
    }
    for (final client in _titleClients) {
      if (StorefrontPolicy.instance.blocks(
        client.provider.baseUrl,
        presetId: client.provider.presetId,
      )) {
        client.cancel();
      }
    }
    if (_speechClient case final client?) {
      if (StorefrontPolicy.instance.blocks(
        client.config.baseUrl,
        model: client.config.ttsModel,
      )) {
        client.close();
      }
    }
    unawaited(_load());
    unawaited(_syncWatchConfiguration());
  }

  void _purchaseChanged() {
    if (mounted) {
      setState(() {});
      unawaited(_syncWatchConfiguration());
    }
  }

  Future<bool> _ensurePurchaseAccess() async {
    if (await ApplePurchases.instance.refresh()) return mounted;
    if (!mounted) return false;
    if (_voicePointerDown) _endVoicePress();
    await Navigator.push<void>(
      context,
      appPageRoute(builder: (_) => const PurchaseScreen()),
    );
    if (!mounted) return false;
    return ApplePurchases.instance.refresh();
  }

  Future<void> _syncWatchConfiguration() async {
    if (!supportsWatchCompanion) return;
    _watchConfigPending = true;
    if (_watchConfigSyncing) return;
    _watchConfigSyncing = true;
    try {
      while (mounted && _watchConfigPending) {
        _watchConfigPending = false;
        try {
          final config = await WatchChatProcessor().configuration();
          if (!mounted) return;
          await const MethodChannel(
            'between_models/companion_install',
          ).invokeMethod<void>('syncConfiguration', {'configuration': config});
        } catch (_) {
          // Pairing can be unavailable; retry on foreground or the watch's next config request.
        }
      }
    } finally {
      _watchConfigSyncing = false;
    }
  }

  void _retrySpeechCheck() {
    if (!mounted || !_speechCheckPending) return;
    unawaited(_refreshSpeechAvailability(retry: true));
  }

  // A locked Keychain must not prevent SQLite history and drafts from loading.
  // Recheck only the current speech selection, never replay a chat request.
  Future<void> _refreshSpeechAvailability({bool retry = false}) async {
    if (!mounted) return;
    final revision = ++_speechCheckRevision;
    _speechRetryTimer?.cancel();
    _speechCheckPending = false;
    final store = ChatStore.instance;
    try {
      final ttsId = await selectedVoiceId(store, 'voice_tts_id');
      final speechService = (await store.voiceProviders())
          .where((service) => service.id == ttsId)
          .firstOrNull;
      final canSpeak =
          (supportsSystemVoice && ttsId == systemVoiceId) ||
          speechService != null &&
              !StorefrontPolicy.instance.blocks(
                speechService.baseUrl,
                model: speechService.ttsModel,
              ) &&
              speechService.ttsModel.trim().isNotEmpty &&
              speechService.voice.trim().isNotEmpty &&
              (await store.voiceApiKey(speechService))?.trim().isNotEmpty ==
                  true;
      if (!mounted || revision != _speechCheckRevision) return;
      if (_canSpeak != canSpeak) setState(() => _canSpeak = canSpeak);
    } catch (error) {
      if (!mounted || revision != _speechCheckRevision) return;
      final locked = ChatStore.isKeychainLocked(error);
      if (!locked && !retry) rethrow;
      if (_canSpeak) setState(() => _canSpeak = false);
      if (!locked) {
        _notify('i18n.speech_access_failed');
        return;
      }
      _speechCheckPending = true;
      _protectedDataChanges ??= store.protectedDataChanges?.listen((available) {
        if (available) _retrySpeechCheck();
      });
      // The unlock notification may have arrived while the read was in flight.
      if (!retry &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _speechRetryTimer = Timer(
          const Duration(milliseconds: 500),
          _retrySpeechCheck,
        );
      }
    }
  }

  Future<void> _load() async {
    final initialLoad = _loading;
    final previousDraftKey = _draftKey;
    try {
      final draftReset = await _drafts.refreshEpoch();
      if (draftReset) {
        _draftTimer?.cancel();
        _draftReady = false;
      }
      if (initialLoad) {
        try {
          await ChatStore.instance.removeOrphanAttachments(DateTime.now());
        } catch (_) {
          // Retry orphan cleanup on the next launch; never block chat startup.
        }
      }
      bool watchProcessing = false;
      try {
        if (supportsWatchCompanion) {
          watchProcessing =
              await _watchUpdates.invokeMethod<bool>('isProcessing') ?? false;
        }
      } on MissingPluginException {
        // Wear OS integration is only installed in the Android phone app.
      }
      final allProviders = await ChatStore.instance.providers();
      final providers = allProviders
          .where(
            (p) => !StorefrontPolicy.instance.blocks(
              p.baseUrl,
              presetId: p.presetId,
              model: p.model,
            ),
          )
          .toList();
      final store = ChatStore.instance;
      final searchEnabled = await store.setting('search_enabled') == '1';
      await _refreshSpeechAvailability();
      final topics = await ChatStore.instance.topics();
      final projects = await ChatStore.instance.projects();
      final savedSelection = _loading
          ? await ChatStore.instance.lastChatSelection()
          : null;
      final selected = _topic == null
          ? null
          : topics.where((item) => item.id == _topic!.id).firstOrNull;
      final messages = selected == null
          ? <ChatMessage>[]
          : await ChatStore.instance.messages(selected.id);
      final agentTasks = selected == null
          ? <int, AgentTask>{}
          : await AgentStore().forTopic(selected.id);
      if (!mounted) return;
      setState(() {
        _providers = providers;
        _restrictedProviderIds = allProviders
            .where(
              (p) => StorefrontPolicy.instance.blocks(
                p.baseUrl,
                presetId: p.presetId,
                model: p.model,
              ),
            )
            .map((p) => p.id)
            .toSet();
        _searchEnabled = searchEnabled;
        _agentTasks = agentTasks;
        _watchProcessing = watchProcessing;
        _topics = topics;
        _projects = projects;
        if (_topicProjectFilter.id != null &&
            !projects.any((p) => p.id == _topicProjectFilter.id)) {
          _topicProjectFilter = const ProjectSelection(null);
        }
        if (_topic?.id != selected?.id) _chatLocationRevision++;
        if (_draftProjectId != null &&
            !projects.any((p) => p.id == _draftProjectId)) {
          _draftProjectId = null;
        }
        _topic = selected;
        if (_topic == null &&
            (initialLoad ||
                _draftProviderId != null &&
                    !providers.any((item) => item.id == _draftProviderId))) {
          final selection = initialChatSelection(
            providers,
            topics,
            savedSelection,
          );
          _draftProviderId = selection?.providerId;
          _draftModel = selection?.model;
        }
        _messages = messages;
        _loading = false;
      });
      if (!_draftReady || previousDraftKey != _draftKey) await _restoreDraft();
      await _refreshFeatureHints();
      _chatScroll.scrollToLatest(force: initialLoad);
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = F('i18n.local_data_open_failed', [error]);
          _errorAction = ChatErrorAction.none;
        });
      }
    } finally {
      if (initialLoad && mounted) widget.onReady?.call();
    }
  }

  Future<void> _openProviders() async {
    await _pushRoute<bool>(
      appPageRoute(builder: (_) => const ProviderScreen()),
      resetToChat: true,
    );
    await _load();
  }

  Future<void> _openAgentDetails(AgentTask task) async {
    final target = await _pushRoute<AgentChatRequest>(
      appPageRoute(builder: (_) => AgentTaskScreen(task: task)),
    );
    if (target != null) {
      await _openAgentChat(target);
    } else {
      await _load();
    }
  }

  Future<void> _openAgentChat(AgentChatRequest request) async {
    if (!mounted || AgentRunner.isBusy) return;
    final task = request.task;
    if (task.topicId == null || task.userMessageId == null) return;
    _topics = await ChatStore.instance.topics();
    if (!mounted) return;
    if (!_topics.any((topic) => topic.id == task.topicId)) {
      _notify(T('i18n.agent_chat_changed'));
      return;
    }
    if (_topic?.id != task.topicId) {
      await _selectTopic(task.topicId!, messageId: task.userMessageId);
    }
    if (!mounted || _topic?.id != task.topicId) return;
    if (request.changeModel) await _changeModel();
  }

  Future<void> _resumeAgent(AgentTask task) async {
    if (_sending ||
        _starting ||
        !AppPreferences.instance.agentEnabled ||
        _topic?.id != task.topicId) {
      return;
    }
    await _retryReply();
  }

  Future<void> _openSettings() async {
    if (!await _saveDraft() || !mounted) return;
    final target = await _pushRoute<Object>(
      appPageRoute(
        builder: (_) => SettingsScreen(
          canClearData: _canClearData,
          onQuickRecordings: supportsSenseVoice ? _openQuickRecordings : null,
        ),
      ),
      resetToChat: true,
    );
    if (target is StoredChatFile) {
      _showDesktopChat();
      await _selectTopic(target.topicId, messageId: target.messageId);
    } else if (target is AgentChatRequest) {
      await _openAgentChat(target);
    } else {
      await _load();
    }
  }

  Future<void> _openSearchSettings() async {
    await _pushRoute<void>(
      appPageRoute(builder: (_) => const SearchSettingsScreen()),
      resetToChat: true,
    );
    await _load();
  }

  bool _canChangeSearch() =>
      !_sending && !_starting && !_recording && !_transcribing;

  Future<void> _openMessageSettings() async {
    final target = await _pushRoute<AgentChatRequest>(
      appPageRoute(
        builder: (_) => MessageSettingsScreen(
          canChangeSearch: _canChangeSearch,
          chatUsesMemory: _currentProjectId == null ? _chatUsesMemory : null,
          onToggleChatMemory: _currentProjectId == null
              ? _toggleChatMemory
              : null,
        ),
      ),
    );
    if (target != null) {
      await _openAgentChat(target);
    } else {
      await _load();
    }
  }

  Future<void> _openModelSettings() async {
    await _pushRoute<void>(
      appPageRoute(builder: (_) => const ModelSettingsScreen()),
      resetToChat: true,
    );
    await _load();
  }

  void _openTopics() => _scaffoldKey.currentState?.openDrawer();

  bool _canClearData() =>
      !AgentRunner.isBusy &&
      !_checkingShare &&
      !_pickingAttachment &&
      !_switchingDraft &&
      !_drafts.isBusy &&
      _draftTimer?.isActive != true &&
      !_sending &&
      !_watchProcessing &&
      !_starting &&
      !_recording &&
      !_transcribing &&
      !_playing &&
      _titleClients.isEmpty &&
      !_memory.isBusy;

  void _closeTopics() {
    _scaffoldKey.currentState?.closeDrawer();
  }

  Future<void> _chooseTopic(int id) async {
    _closeTopics();
    _showDesktopChat();
    await _selectTopic(id);
  }

  Future<void> _newFromDrawer() async {
    _closeTopics();
    await _newTopic();
  }

  Future<void> _newInProject(int? projectId) async {
    _closeTopics();
    await _newTopic(projectId: projectId, explicitProject: true);
  }

  Future<void> _chooseSearchMatch(int id, int? messageId) async {
    _closeTopics();
    _showDesktopChat();
    await _selectTopic(id, messageId: messageId);
  }

  Future<ProjectSelection?> _chooseProjects(bool moving) async {
    _closeTopics();
    final result = await _pushRoute<ProjectSelection>(
      appPageRoute(builder: (_) => ProjectsScreen(moving: moving)),
    );
    if (!mounted) return null;
    if (!moving && result != null) {
      if (_pickingAttachment ||
          _starting ||
          _sending ||
          _recording ||
          _transcribing) {
        _notify(T('i18n.stop_the_current_response_before'));
        return null;
      }
      final scoped = result.id != null || result.ungrouped;
      if (_topic != null && scoped && _topic!.projectId != result.id) {
        final previous = _providers
            .where((p) => p.id == _currentProviderId)
            .firstOrNull;
        final provider = previous ?? _providers.firstOrNull;
        final model = previous == null
            ? provider?.model
            : _currentModel ?? provider?.model;
        // Enter the selected workspace without moving the old conversation or
        // discarding text/files composed for the next message.
        if (!await _draftToProject(provider, model, result.id)) return null;
      } else if (_topic == null && _draftProjectId != result.id) {
        final provider = _providers
            .where((p) => p.id == _currentProviderId)
            .firstOrNull;
        if (!await _draftToProject(provider, _currentModel, result.id)) {
          return null;
        }
      }
      setState(() => _topicProjectFilter = result);
    }
    await _load();
    if (!moving && mounted && (!isDesktopApp || !_desktopWide)) {
      _scaffoldKey.currentState?.openDrawer();
    }
    return result;
  }

  bool get _canAssignProject =>
      !_loading &&
      !_starting &&
      !_sending &&
      !_pickingAttachment &&
      !_recording &&
      !_transcribing;

  Future<void> _assignCurrentProject() async {
    if (!_canAssignProject) return;
    final revision = _chatLocationRevision;
    final result = await _chooseProjects(true);
    if (!mounted ||
        result == null ||
        revision != _chatLocationRevision ||
        !_canAssignProject) {
      return;
    }
    try {
      if (_topic case final topic?) {
        await ChatStore.instance.moveTopic(topic.id, result.id);
      } else {
        final provider = _providers
            .where((p) => p.id == _currentProviderId)
            .firstOrNull;
        if (!await _draftToProject(provider, _currentModel, result.id)) return;
      }
      setState(() => _topicProjectFilter = result);
      await _load();
    } catch (_) {
      if (mounted) _notify(T('i18n.project_operation_failed'));
    }
  }

  Future<void> _manageCurrentProject() async {
    final project = await ChatStore.instance.project(_currentProjectId);
    if (!mounted || project == null) return;
    await _pushRoute<void>(
      appPageRoute(builder: (_) => ProjectScreen(project: project)),
    );
    await _load();
  }

  Future<void> _settingsFromDrawer() async {
    _closeTopics();
    await _openSettings();
  }

  Future<void> _openQuickRecordings(
    BuildContext origin, {
    bool resetToChat = false,
  }) async {
    if (!mounted || !origin.mounted) return;
    _closeTopics();
    await _pushRoute<void>(
      appPageRoute(
        builder: (_) =>
            QuickRecordingsScreen(summaryAccess: _ensurePurchaseAccess),
      ),
      resetToChat: resetToChat,
    );
  }

  Future<void> _newTopic({int? projectId, bool explicitProject = false}) async {
    if (_switchingDraft || _pickingAttachment || _starting && !_sending) return;
    setState(() => _switchingDraft = true);
    try {
      final nextProjectId = explicitProject
          ? projectId
          : _topicProjectFilter.id;
      (_agentRunner ?? AgentRunner.active)?.pause();
      _showDesktopChat();
      if (_providers.isEmpty) {
        await _openProviders();
        if (!mounted || _providers.isEmpty) return;
      }
      final previous = _providers
          .where((p) => p.id == _currentProviderId)
          .firstOrNull;
      final provider = previous ?? _providers.first;
      final model = previous == null
          ? provider.model
          : _currentModel ?? provider.model;
      if (!await _saveDraft() || !mounted) return;
      _beginDraft(provider, model, nextProjectId);
      await _restoreDraft();
      await ChatStore.instance.saveLastChatSelection(
        ChatSelection(provider.id, model),
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = T('i18n.draft_load_failed');
          _errorAction = ChatErrorAction.none;
        });
      }
    } finally {
      if (mounted) setState(() => _switchingDraft = false);
    }
  }

  void _beginDraft(ProviderConfig? provider, String? model, int? projectId) {
    _chatScroll.scrollToLatest(force: true);
    _scheduleMemoryUpdate(_topic, _messages);
    setState(() {
      _chatLocationRevision++;
      _topic = null;
      _draftProjectId = projectId;
      _draftProviderId = provider?.id;
      _draftModel = model;
      _messages = [];
      _agentTasks = {};
      _reply.value = '';
      _replySources = const [];
      _searching = false;
      _error = null;
      _errorAction = ChatErrorAction.none;
      _draftMemoryOverride = null;
      _globalMemoryActive = false;
    });
    unawaited(_refreshFeatureHints());
  }

  Future<void> _selectTopic(int id, {int? messageId}) async {
    if (_switchingDraft) return;
    if (messageId != null && (_sending || _starting || _pickingAttachment)) {
      _notify(T('i18n.stop_the_current_response_before'));
      return;
    }
    if (_pickingAttachment || _starting && !_sending) return;
    var topic = _topics.where((item) => item.id == id).firstOrNull;
    if (topic == null && messageId != null) {
      _topics = await ChatStore.instance.topics();
      topic = _topics.where((item) => item.id == id).firstOrNull;
    }
    if (topic == null) {
      if (messageId != null && mounted) _notify(T('i18n.library_missing'));
      return;
    }
    if (id != (AgentRunner.active?.currentTask?.topicId ?? _sendingTopicId)) {
      (_agentRunner ?? AgentRunner.active)?.pause();
    }
    setState(() => _switchingDraft = true);
    try {
      if (!await _saveDraft() || !mounted) return;
      final messages = await ChatStore.instance.messages(id);
      final agentTasks = await AgentStore().forTopic(id);
      if (messageId != null &&
          messages.every((message) => message.id != messageId)) {
        if (mounted) _notify(T('i18n.library_missing'));
        return;
      }
      if (_topic != null && _topic!.id != id) {
        _scheduleMemoryUpdate(_topic, _messages);
      }
      if (!mounted) return;
      setState(() {
        _chatLocationRevision++;
        _topic = topic;
        _draftProjectId = null;
        _draftProviderId = null;
        _draftModel = null;
        _draftMemoryOverride = null;
        _messages = messages;
        _agentTasks = agentTasks;
        _error = null;
        _errorAction = ChatErrorAction.none;
        _reply.value = '';
        _revealMessageId = messageId;
      });
      await _restoreDraft();
      await _refreshFeatureHints();
      if (topic.providerId case final providerId?) {
        await ChatStore.instance.saveLastChatSelection(
          ChatSelection(providerId, topic.model),
        );
      }
      if (messageId == null) {
        _chatScroll.scrollToLatest(force: true);
      } else {
        _chatScroll.stopFollowing();
        await _revealMessage(messageId);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = T('i18n.draft_load_failed');
          _errorAction = ChatErrorAction.none;
        });
      }
    } finally {
      if (mounted) setState(() => _switchingDraft = false);
    }
  }

  Future<void> _revealMessage(int messageId) async {
    _revealTimer?.cancel();
    var reset = false;
    for (var attempt = 0; attempt < 40; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _revealMessageId != messageId) return;
      final target = _revealKey.currentContext;
      if (target != null && target.mounted) {
        await Scrollable.ensureVisible(
          target,
          alignment: 0.2,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
        _revealTimer = Timer(const Duration(seconds: 2), () {
          if (mounted && _revealMessageId == messageId) {
            setState(() => _revealMessageId = null);
          }
        });
        return;
      }
      final controller = _chatScroll.controller;
      if (!controller.hasClients) continue;
      final position = controller.position;
      if (!reset && position.pixels != 0) {
        reset = true;
        controller.jumpTo(0);
        continue;
      }
      final step = position.viewportDimension == 0
          ? 400.0
          : position.viewportDimension;
      final next = (position.pixels + step).clamp(
        0.0,
        position.maxScrollExtent,
      );
      if (next <= position.pixels) return;
      controller.jumpTo(next);
    }
  }

  Future<void> _changeModel() async {
    final topic = _topic;
    final retryWithAttachments =
        _error != null &&
        _messages.lastOrNull?.role == 'user' &&
        _messages.any((m) => m.attachments.isNotEmpty);
    if (_providers.isEmpty) {
      await _openModelSettings();
      return;
    }
    if (_sending || _starting || _pickingAttachment) {
      _notify(T('i18n.stop_the_current_response_before'));
      return;
    }
    final selection = await _pushRoute<ChatModelSelection>(
      appPageRoute(
        builder: (_) => ChatModelSelector(
          providers: _providers,
          topics: _topics,
          providerId: _currentProviderId,
          model: _currentModel,
          loadModels: _loadModels,
          loadCachedModels: ChatStore.instance.cachedModels,
        ),
      ),
    );
    if (selection == null || !mounted || _topic?.id != topic?.id) return;
    if (topic == null) {
      setState(() {
        _draftProviderId = selection.providerId;
        _draftModel = selection.model;
        _error = null;
        _errorAction = ChatErrorAction.none;
      });
    } else {
      await ChatStore.instance.updateTopic(
        topic.id,
        providerId: selection.providerId,
        model: selection.model,
      );
      await _load();
      if (mounted) {
        setState(() {
          _error = retryWithAttachments
              ? T('i18n.attachment_model_changed_retry')
              : null;
          _errorAction = retryWithAttachments
              ? ChatErrorAction.retry
              : ChatErrorAction.none;
        });
      }
    }
    await ChatStore.instance.saveLastChatSelection(
      ChatSelection(selection.providerId, selection.model),
    );
  }

  Future<List<String>> _loadModels(ProviderConfig provider) async {
    final key = await ChatStore.instance.apiKey(provider.id);
    if (key == null || key.isEmpty) {
      throw ApiException(T('i18n.enter_api_key_in_settings'));
    }
    final models = await ModelApiClient(provider, key).fetchModels();
    if (models.isNotEmpty) {
      try {
        await ChatStore.instance.saveModelCache(provider, models);
      } catch (_) {
        // A cache write must not hide a usable model list returned by the API.
      }
    }
    return models;
  }

  Future<void> _editCurrentProvider() async {
    final provider = _providers
        .where((item) => item.id == _currentProviderId)
        .firstOrNull;
    if (provider == null) {
      await _openProviders();
      return;
    }
    final changed = await _pushRoute<bool>(
      appPageRoute(builder: (_) => ProviderEditor(config: provider)),
    );
    await _load();
    if (changed == true && mounted) {
      setState(() {
        _error = null;
        _errorAction = ChatErrorAction.none;
      });
    }
  }

  void _stopReply() {
    _cancelRequested = true;
    _activeClient?.cancel();
    (_agentRunner ?? AgentRunner.active)?.pause();
  }

  Future<VoiceProviderConfig?> _selectedVoiceService(
    String settingKey, {
    bool openSettings = true,
  }) async {
    final store = ChatStore.instance;
    final id = await store.setting(settingKey);
    final service = (await store.voiceProviders())
        .where((item) => item.id == id)
        .firstOrNull;
    if (service == null && openSettings && mounted) {
      await _pushRoute<void>(
        appPageRoute(builder: (_) => const VoiceSettingsScreen()),
      );
    }
    return service;
  }

  Future<void> _startRecording() async {
    if (_preparingVoiceRecording) return;
    _preparingVoiceRecording = true;
    try {
      await _prepareRecording();
    } finally {
      _preparingVoiceRecording = false;
    }
  }

  Future<void> _prepareRecording() async {
    if (!_voicePointerDown ||
        _recording ||
        _transcribing ||
        _sending ||
        _starting) {
      return;
    }
    _recordingAsrId = await selectedPhoneAsrId(ChatStore.instance);
    if (_recordingWithLocalAsr) {
      final pack = _recordingAsrId == qwenVoiceId
          ? OfflineModelPack.qwen
          : OfflineModelPack.senseVoice;
      final statuses = await SystemVoice.offlineModelStatuses();
      if (statuses[pack]?.installed != true) {
        _endVoicePress();
        if (mounted) {
          await promptOfflineModelVoiceSettings(context, [
            T(
              pack == OfflineModelPack.qwen
                  ? 'i18n.offline_model_qwen_title'
                  : 'i18n.offline_model_sensevoice_title',
            ),
          ]);
        }
        return;
      }
    }
    if (!_recordingWithLocalAsr &&
        !_recordingWithSystemVoice &&
        await _selectedVoiceService('voice_asr_id', openSettings: false) ==
            null) {
      _endVoicePress();
      if (mounted) await _selectedVoiceService('voice_asr_id');
      return;
    }
    try {
      if (!await _ensurePurchaseAccess()) return;
      if (_systemSpeechPlaying) await SystemVoice.stop();
      if (_recordingWithSystemVoice) {
        await SystemVoice.prepareRecognition(_speechLocale);
      }
      if (!await _recorder.hasPermission()) {
        _endVoicePress();
        if (mounted) {
          _notify(T('i18n.allow_microphone_access_and_try'));
        }
        return;
      }
      if (!_voicePointerDown || !mounted) return;
      final stream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
        ),
      );
      final recording = PcmVoiceRecording(stream);
      if (!mounted) {
        await _recorder.cancel();
        await recording.discard();
        return;
      }
      setState(() {
        _recording = true;
        _pcmRecording = recording;
      });
      if (!_voicePointerDown) {
        await _cancelRecording();
        return;
      }
      _recordClock
        ..reset()
        ..start();
      _recordElapsedMs.value = 0;
      _amplitudeSubscription = _recorder
          .onAmplitudeChanged(const Duration(milliseconds: 100))
          .listen((amplitude) {
            if (!amplitude.current.isFinite) return;
            final next = ((amplitude.current + 55) / 55)
                .clamp(.05, 1.0)
                .toDouble();
            _recordLevel.value = _recordLevel.value * .45 + next * .55;
          }, onError: (_) {});
      _recordTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (!mounted) return;
        _recordElapsedMs.value = _recordClock.elapsedMilliseconds;
        if (_recordElapsedMs.value >= 60000) {
          _completeVoiceRecording();
        }
      });
    } catch (error) {
      _endVoicePress();
      if (mounted) {
        _notify(
          error is VoiceException
              ? error.message
              : T('i18n.could_not_record_check_microphone'),
        );
      }
    }
  }

  Future<void> _cancelRecording() async {
    if (!_recording) return;
    _recordTimer?.cancel();
    _recordClock.stop();
    await _amplitudeSubscription?.cancel();
    _amplitudeSubscription = null;
    if (mounted) {
      setState(() {
        _recording = false;
      });
    }
    final recording = _pcmRecording;
    _pcmRecording = null;
    await _recorder.cancel();
    await recording?.discard();
  }

  Future<void> _finishRecording({required bool reviewBeforeSending}) async {
    if (!_recording) return;
    if (_recordClock.elapsedMilliseconds < 600) {
      await _cancelRecording();
      return;
    }
    _recordTimer?.cancel();
    _recordClock.stop();
    await _amplitudeSubscription?.cancel();
    _amplitudeSubscription = null;
    setState(() {
      _recording = false;
      _transcriptionStatusKey = _recordingWithLocalAsr
          ? 'i18n.local_dictation_queued'
          : 'i18n.transcribing';
    });
    final recording = _pcmRecording;
    _pcmRecording = null;
    final transcriptionGeneration = ++_transcriptionGeneration;
    VoiceClient? client;
    AppTask? task;
    var sendAfterTranscription = false;
    try {
      await _recorder.stop();
      if (recording == null) {
        throw VoiceException(T('i18n.audio_capture_failed_try_again'));
      }
      final data = await recording.finish(asWav: !_recordingWithLocalAsr);
      if (!await _ensurePurchaseAccess() ||
          !mounted ||
          transcriptionGeneration != _transcriptionGeneration) {
        return;
      }
      final String transcript;
      if (_recordingWithLocalAsr) {
        final qwen = _recordingAsrId == qwenVoiceId;
        final cancelled = Completer<void>();
        final localTask = task = _dictationTask = AppTasks.instance.start(
          AppTaskKind.localTranscription,
          label: () =>
              '${T(AppTaskKind.localTranscription.labelKey)} · ${qwen ? 'Qwen' : 'SenseVoiceSmall'}',
          onCancel: cancelled.complete,
        );
        localTask.update(status: () => T('i18n.local_dictation_queued'));
        final text = await SystemVoice.transcribeLocally(
          data,
          qwen: qwen,
          cancelled: cancelled.future,
          onStarted: () {
            localTask.update(status: () => T('i18n.transcribing'));
            if (mounted &&
                transcriptionGeneration == _transcriptionGeneration) {
              setState(() => _transcriptionStatusKey = 'i18n.transcribing');
            }
          },
        );
        if (text == null) return;
        transcript = text;
      } else if (_recordingWithSystemVoice) {
        task = _dictationTask = AppTasks.instance.start(
          AppTaskKind.systemTranscription,
        );
        transcript = await SystemVoice.transcribe(data, _speechLocale);
      } else {
        final service = await _selectedVoiceService(
          'voice_asr_id',
          openSettings: false,
        );
        if (service == null) {
          throw VoiceException(T('i18n.choose_a_transcription_service_first'));
        }
        final key = await ChatStore.instance.voiceApiKey(service);
        if (key == null || key.isEmpty) {
          throw VoiceException(T('i18n.voice_service_api_key'));
        }
        if (!mounted || transcriptionGeneration != _transcriptionGeneration) {
          return;
        }
        task = _dictationTask = AppTasks.instance.start(
          AppTaskKind.cloudTranscription,
        );
        client = VoiceClient(service, key);
        transcript = await client.transcribe(data);
      }
      if (!mounted || transcriptionGeneration != _transcriptionGeneration) {
        return;
      }
      sendAfterTranscription = !reviewBeforeSending;
      final old = _input.text.trim();
      _input.text = old.isEmpty ? transcript : '$old\n$transcript';
      _input.selection = TextSelection.collapsed(offset: _input.text.length);
      if (!sendAfterTranscription) {
        setState(() => _voiceMode = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _inputFocus.requestFocus();
        });
      }
    } catch (error) {
      if (mounted && transcriptionGeneration == _transcriptionGeneration) {
        _notify(
          error is VoiceException
              ? T(error.message)
              : T('i18n.transcription_failed_try_again'),
        );
      }
    } finally {
      task?.finish();
      if (identical(_dictationTask, task)) _dictationTask = null;
      client?.close();
      await recording?.discard();
      if (mounted) setState(() => _transcriptionStatusKey = null);
    }
    if (sendAfterTranscription && mounted) await _send();
  }

  void _voiceDown(PointerDownEvent event) {
    if (QuickRecordingPhoneRecorder.instance.isRecording) {
      _notify(T('i18n.quick_recording_pause_first'));
      return;
    }
    if (_voicePointerDown ||
        _preparingVoiceRecording ||
        _recording ||
        _transcribing ||
        _sending ||
        _starting) {
      return;
    }
    _voicePointerDown = true;
    _voicePointer = event.pointer;
    _voiceReleaseAction.value = VoiceReleaseAction.send;
    _voiceStartX = event.position.dx;
    setState(() {});
    _showVoiceOverlay();
    unawaited(_startRecording());
  }

  void _voiceMove(PointerMoveEvent event) {
    if (!_voicePointerDown || event.pointer != _voicePointer) return;
    _voiceReleaseAction.value = VoiceReleaseAction.fromDrag(
      event.position.dx - _voiceStartX,
    );
  }

  void _voiceUp(PointerUpEvent event) {
    if (!_voicePointerDown || event.pointer != _voicePointer) return;
    _voiceReleaseAction.value = VoiceReleaseAction.fromDrag(
      event.position.dx - _voiceStartX,
    );
    _completeVoiceRecording();
  }

  void _completeVoiceRecording() {
    if (!_voicePointerDown) return;
    final action = _voiceReleaseAction.value;
    _endVoicePress();
    if (_recording) {
      unawaited(
        action == VoiceReleaseAction.cancel
            ? _cancelRecording()
            : _finishRecording(
                reviewBeforeSending: action == VoiceReleaseAction.review,
              ),
      );
    }
  }

  void _voiceCancel(PointerCancelEvent event) {
    if (event.pointer != _voicePointer) return;
    _endVoicePress();
    if (_recording) unawaited(_cancelRecording());
  }

  void _showVoiceOverlay() {
    _hideVoiceOverlay();
    _voiceOverlay = OverlayEntry(
      builder: (_) => VoiceRecordingOverlay(
        elapsedMs: _recordElapsedMs,
        level: _recordLevel,
        releaseAction: _voiceReleaseAction,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(_voiceOverlay!);
  }

  void _hideVoiceOverlay() {
    _voiceOverlay?.remove();
    _voiceOverlay?.dispose();
    _voiceOverlay = null;
  }

  void _endVoicePress() {
    _voicePointerDown = false;
    _voicePointer = null;
    _voiceReleaseAction.value = VoiceReleaseAction.send;
    _hideVoiceOverlay();
    if (mounted) setState(() {});
  }

  void _toggleVoiceMode() {
    if (_recording || _voicePointerDown) return;
    setState(() => _voiceMode = !_voiceMode);
    if (_voiceMode) {
      _inputFocus.unfocus();
    }
  }

  Future<void> _playSpeech(String markdown, {required int messageId}) async {
    if (_speechState == SpeechPlaybackState.loading) return;
    if (_playing) {
      final generation = ++_speechGeneration;
      final oldPath = _playingPath;
      _playingPath = null;
      setState(() => _speechState = SpeechPlaybackState.loading);
      try {
        if (_systemSpeechPlaying) await SystemVoice.stop();
        await _player.stop();
      } finally {
        if (oldPath != null) {
          await File(oldPath).delete().catchError((_) => File(oldPath));
        }
        if (mounted && generation == _speechGeneration) {
          setState(() {
            _speechState = SpeechPlaybackState.idle;
            _speechMessageId = null;
          });
        }
      }
      return;
    }
    if (!_canSpeak || !mounted) return;
    if (!await _ensurePurchaseAccess()) return;
    final generation = ++_speechGeneration;
    setState(() {
      _speechState = SpeechPlaybackState.loading;
      _speechMessageId = messageId;
    });
    VoiceClient? client;
    String? path;
    try {
      if (await usesSystemVoice(ChatStore.instance, 'voice_tts_id')) {
        final voiceIdentifier = await ChatStore.instance.setting(
          systemSpeechVoiceSetting,
        );
        if (!mounted || generation != _speechGeneration) return;
        _systemSpeechPlaying = true;
        setState(() => _speechState = SpeechPlaybackState.playing);
        try {
          await SystemVoice.speak(
            readableMarkdown(markdown),
            _speechLocale,
            voiceIdentifier: voiceIdentifier,
          );
        } finally {
          _systemSpeechPlaying = false;
          if (mounted && generation == _speechGeneration) {
            setState(() {
              _speechState = SpeechPlaybackState.idle;
              _speechMessageId = null;
            });
          }
        }
        return;
      }
      final service = await _selectedVoiceService(
        'voice_tts_id',
        openSettings: false,
      );
      if (service == null) return;
      final key = await ChatStore.instance.voiceApiKey(service);
      if (key == null || key.isEmpty) {
        throw VoiceException(T('i18n.voice_service_api_key'));
      }
      if (!mounted || generation != _speechGeneration) return;
      client = VoiceClient(service, key);
      _speechClient = client;
      final task = _speechTask = AppTasks.instance.start(
        AppTaskKind.speechSynthesis,
      );
      final Uint8List bytes;
      try {
        bytes = await client.synthesize(readableMarkdown(markdown));
      } finally {
        task.finish();
        if (identical(_speechTask, task)) _speechTask = null;
      }
      if (!mounted || generation != _speechGeneration) return;
      final dir = await getTemporaryDirectory();
      path =
          '${dir.path}/reply_${DateTime.now().microsecondsSinceEpoch}.${service.audioFormat}';
      await File(path).writeAsBytes(bytes, flush: true);
      if (!mounted || generation != _speechGeneration) return;
      _playingPath = path;
      await _player.play(DeviceFileSource(path));
      if (mounted && generation == _speechGeneration && _playingPath == path) {
        setState(() => _speechState = SpeechPlaybackState.playing);
      }
    } catch (error) {
      if (mounted && generation == _speechGeneration) {
        _playingPath = null;
        setState(() {
          _speechState = SpeechPlaybackState.idle;
          _speechMessageId = null;
        });
        _notify(
          error is VoiceException
              ? T(error.message)
              : T('i18n.could_not_read_aloud_try'),
        );
      }
    } finally {
      client?.close();
      if (path != null && path != _playingPath) {
        await File(path).delete().catchError((_) => File(path!));
      }
      if (mounted &&
          generation == _speechGeneration &&
          _speechState == SpeechPlaybackState.loading) {
        setState(() {
          _speechState = SpeechPlaybackState.idle;
          _speechMessageId = null;
        });
      }
    }
  }

  Future<void> _removeAttachment(ChatAttachment attachment) async {
    setState(() => _attachments.remove(attachment));
    if (!await _saveDraft()) return;
    try {
      await AttachmentStore.instance.delete([attachment]);
    } catch (_) {
      if (mounted) _notify(T('i18n.attachment_cleanup_pending'));
    }
  }

  Future<void> _importAttachments(
    List<XFile> selected, {
    bool imageOnly = false,
  }) async {
    if (selected.isEmpty) return;
    final imported = <ChatAttachment>[];
    try {
      if (_attachments.length + selected.length > AttachmentStore.maxCount) {
        throw const AttachmentException('i18n.attachment_count_limit');
      }
      for (final selectedFile in selected) {
        imported.add(
          await AttachmentStore.instance.importFile(
            selectedFile.path,
            selectedFile.name,
            imageOnly: imageOnly,
          ),
        );
      }
      AttachmentStore.validateSelection([..._attachments, ...imported]);
      if (!mounted) return;
      setState(() {
        _attachments.addAll(imported);
        _voiceMode = false;
      });
      imported.clear();
      await _saveDraft();
    } finally {
      await AttachmentStore.instance.delete(imported);
    }
  }

  Future<void> _recoverAttachments() async {
    if (!supportsImagePickerRecovery || !mounted) return;
    setState(() => _pickingAttachment = true);
    try {
      final recovered = await ImagePicker().retrieveLostData();
      if (recovered.exception != null) {
        throw const AttachmentException('i18n.attachment_pick_failed');
      }
      if (recovered.files case final selected?) {
        await _importAttachments(selected, imageOnly: true);
      }
    } catch (_) {
      if (mounted) _notify(T('i18n.attachment_pick_failed'));
    } finally {
      if (mounted) setState(() => _pickingAttachment = false);
    }
  }

  bool get _attachmentBusy =>
      !_draftReady ||
      _switchingDraft ||
      _pickingAttachment ||
      _sending ||
      _starting ||
      _recording ||
      _transcribing;

  Future<void> _dropAttachments(List<DropItem> items) async {
    if (!mounted ||
        _attachmentBusy ||
        _navigation.canPop() ||
        Navigator.of(context).canPop()) {
      return;
    }
    setState(() => _pickingAttachment = true);
    try {
      if (_attachments.length + items.length > AttachmentStore.maxCount) {
        throw const AttachmentException('i18n.attachment_count_limit');
      }
      await importDroppedChatFiles(items, (files) => _importAttachments(files));
      if (mounted) _inputFocus.requestFocus();
    } catch (error) {
      if (mounted) {
        _notify(
          error is AttachmentException
              ? error.toString()
              : T('i18n.attachment_pick_failed'),
        );
      }
    } finally {
      if (mounted) setState(() => _pickingAttachment = false);
    }
  }

  Future<List<XFile>> _selectAttachmentFile() async {
    final file = await files.openFile();
    return file == null ? [] : [file];
  }

  Future<void> _pickAttachment() async {
    if (_attachmentBusy) return;
    _inputFocus.unfocus();
    final remaining = AttachmentStore.maxCount - _attachments.length;
    if (remaining <= 0) {
      _notify(T('i18n.attachment_count_limit'));
      return;
    }
    setState(() => _pickingAttachment = true);
    try {
      if (isDesktopApp) {
        await _importAttachments(await _selectAttachmentFile());
        return;
      }
      final source = await showAppModalPopup<_AttachmentSource>(
        context: context,
        builder: (context) => CupertinoActionSheet(
          title: Text(T('i18n.attachment_add')),
          message: Text(T('i18n.attachment_formats')),
          actions: [
            for (final source in _AttachmentSource.values)
              CupertinoActionSheetAction(
                onPressed: () => Navigator.pop(context, source),
                child: Text(
                  T(switch (source) {
                    _AttachmentSource.image => 'i18n.attachment_images',
                    _AttachmentSource.camera => 'i18n.attachment_camera',
                    _AttachmentSource.file => 'i18n.attachment_files',
                  }),
                ),
              ),
          ],
          cancelButton: CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context),
            child: Text(T('i18n.cancel')),
          ),
        ),
      );
      if (source == null || !mounted) return;
      final List<XFile> selected;
      switch (source) {
        case _AttachmentSource.image:
          selected = await pickChatImages(remaining);
        case _AttachmentSource.camera:
          if (!supportsCameraCapture) {
            throw const AttachmentException(
              'i18n.attachment_camera_unavailable',
            );
          }
          final photo = await ImagePicker().pickImage(
            source: ImageSource.camera,
            requestFullMetadata: false,
          );
          selected = photo == null ? [] : [photo];
        case _AttachmentSource.file:
          selected = await _selectAttachmentFile();
      }
      await _importAttachments(
        selected,
        imageOnly: source != _AttachmentSource.file,
      );
    } catch (error) {
      if (mounted) {
        _notify(
          error is AttachmentException
              ? error.toString()
              : T('i18n.attachment_pick_failed'),
        );
      }
    } finally {
      if (mounted) setState(() => _pickingAttachment = false);
    }
  }

  Future<void> _send() async {
    final content = _input.text.trim();
    if (!_draftReady ||
        _switchingDraft ||
        (content.isEmpty && _attachments.isEmpty) ||
        _pickingAttachment ||
        _starting ||
        _sending ||
        _recording ||
        _transcribing) {
      return;
    }
    if (AgentRunner.isBusy) {
      _notify(T('i18n.agent_busy'));
      return;
    }
    setState(() => _starting = true);
    try {
      await _sendMessage(content);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = F('i18n.send_failed', [error]);
          _errorAction = ChatErrorAction.none;
        });
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _sendMessage(String content) async {
    if (!await _ensurePurchaseAccess()) return;
    if (_providers.isEmpty) {
      await _openProviders();
      if (!mounted || _providers.isEmpty) return;
    }
    final initialTopicId = _topic?.id;
    final initialProjectId = _currentProjectId;
    final initialLocation = _chatLocationRevision;
    final providerId = _currentProviderId ?? _providers.first.id;
    final provider = _providers.where((p) => p.id == providerId).firstOrNull;
    if (provider == null) {
      setState(() {
        _error = T(
          _restrictedProviderIds.contains(providerId)
              ? 'i18n.openai_storefront_unavailable'
              : 'i18n.the_service_for_this_chat',
        );
        _errorAction = ChatErrorAction.model;
      });
      return;
    }
    final model = _currentModel ?? provider.model;
    final key = await ChatStore.instance.apiKey(provider.id);
    if (!mounted) return;
    if (key == null || key.isEmpty) {
      setState(() {
        _error = T('i18n.this_service_has_no_api');
        _errorAction = ChatErrorAction.configure;
      });
      return;
    }
    final systemPrompt = await ChatStore.instance.chatSystemPrompt(
      provider.id,
      model,
      topicId: _topic?.id,
      topicOverride: _topic == null ? _draftMemoryOverride : null,
      projectId: initialProjectId,
    );
    if (!mounted ||
        initialLocation != _chatLocationRevision ||
        initialProjectId != _currentProjectId ||
        _topic?.id != initialTopicId ||
        (_currentProviderId != null && _currentProviderId != providerId) ||
        (_currentModel != null && _currentModel != model)) {
      return;
    }
    if (AppPreferences.instance.agentEnabled &&
        _attachments.isEmpty &&
        AgentPolicy.isContinue(content) &&
        _topic != null) {
      final topic = _topic!;
      final history = await ChatStore.instance.messages(topic.id);
      final previous = (await AgentStore().forTopic(
        topic.id,
      ))[history.lastOrNull?.id];
      if (!mounted ||
          initialLocation != _chatLocationRevision ||
          _topic?.id != topic.id) {
        return;
      }
      if (previous != null &&
          previous.canResume &&
          previous.providerId == provider.id &&
          previous.protocol == provider.protocol &&
          previous.model == model &&
          previous.endpoint == provider.baseUrl) {
        if (!await _saveDraft()) return;
        _draftReady = false;
        try {
          await _drafts.save(_draftKey, const ChatDraft());
          _input.clear();
        } finally {
          _draftReady = true;
        }
        await _requestReply(topic, provider, key, systemPrompt, history);
        return;
      }
    }
    if (!await _saveDraft()) return;
    final sentDraftKey = _draftKey;
    _draftReady = false;
    ChatTopic topic;
    try {
      final attachments = List<ChatAttachment>.of(_attachments);
      AttachmentStore.validateSelection(attachments);
      if (_topic == null) {
        final id = await ChatStore.instance.createTopicWithMessage(
          provider,
          model,
          content,
          attachments: attachments,
          projectId: initialProjectId,
          draftKey: sentDraftKey,
        );
        _attachments = [];
        if (mounted) _input.clear();
        final topics = await ChatStore.instance.topics();
        topic = topics.firstWhere((item) => item.id == id);
        final draftMemory = _draftMemoryOverride;
        if (draftMemory != null) {
          await ChatStore.instance.setMemoryTopicOverride(id, draftMemory);
        }
        if (!mounted) return;
        setState(() {
          _topics = topics;
          _topic = topic;
          _draftProviderId = null;
          _draftModel = null;
          _draftMemoryOverride = null;
        });
      } else {
        topic = _topic!;
        final first = _messages.isEmpty;
        await ChatStore.instance.addMessage(
          topic.id,
          'user',
          content,
          draftKey: sentDraftKey,
          modelId: model,
          provider: provider,
          attachments: attachments,
        );
        _attachments = [];
        if (mounted) _input.clear();
        if (first) {
          await ChatStore.instance.updateTopic(
            topic.id,
            title: initialTopicTitle(
              content.isEmpty
                  ? attachments.map((a) => a.name).join(', ')
                  : content,
            ),
          );
        }
      }
      await ChatStore.instance.saveLastChatSelection(
        ChatSelection(provider.id, model),
      );
      if (mounted) _input.clear();
    } finally {
      _draftReady = true;
    }
    final history = await ChatStore.instance.messages(topic.id);
    await _requestReply(topic, provider, key, systemPrompt, history);
  }

  Future<void> _retryReply() async {
    final topic = _topic;
    if (topic == null || _starting || _sending) return;
    if (!await _ensurePurchaseAccess()) return;
    setState(() => _starting = true);
    try {
      final history = await ChatStore.instance.messages(topic.id);
      if (history.isEmpty || history.last.role != 'user') return;
      final provider = _providers
          .where((item) => item.id == topic.providerId)
          .firstOrNull;
      if (provider == null) {
        setState(() {
          _error = T(
            _restrictedProviderIds.contains(topic.providerId)
                ? 'i18n.openai_storefront_unavailable'
                : 'i18n.the_service_was_deleted_choose',
          );
          _errorAction = ChatErrorAction.model;
        });
        return;
      }
      final key = await ChatStore.instance.apiKey(provider.id);
      if (!mounted) return;
      if (key == null || key.isEmpty) {
        setState(() {
          _error = T('i18n.this_service_has_no_api');
          _errorAction = ChatErrorAction.configure;
        });
        return;
      }
      final systemPrompt = await ChatStore.instance.chatSystemPrompt(
        provider.id,
        topic.model,
        topicId: topic.id,
      );
      if (!mounted || _topic?.id != topic.id) return;
      await _requestReply(topic, provider, key, systemPrompt, history);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = F('i18n.retry_failed', [error]);
          _errorAction = ChatErrorAction.none;
        });
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _requestReply(
    ChatTopic topic,
    ProviderConfig provider,
    String key,
    String systemPrompt,
    List<ChatMessage> history,
  ) async {
    if (!mounted) return;
    final isAgent = AppPreferences.instance.agentEnabled;
    AgentTask? agentTask;
    setState(() {
      _messages = history;
      _sending = true;
      _sendingTopicId = topic.id;
      _reply.value = '';
      _replySources = const [];
      _replyKnowledge = [];
      _searching =
          !isAgent && _searchEnabled && history.last.content.trim().isNotEmpty;
      _contextTrimmed = false;
      _replyElapsedMs.value = 0;
      _error = null;
      _errorAction = ChatErrorAction.none;
      _cancelRequested = false;
    });
    _chatScroll.scrollToLatest(force: true);
    final client = ModelApiClient(provider, key);
    _activeClient = client;
    var answer = '';
    var completed = false;
    final watch = Stopwatch()..start();
    _replyTimer?.cancel();
    _replyTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (mounted && _sendingTopicId == topic.id) {
        _replyElapsedMs.value = watch.elapsedMilliseconds;
      }
    });
    int? firstTokenMs;
    ReplyUsage? usage;
    List<SearchSource> sources = const [];
    List<KnowledgeSource> knowledge = [];
    final searchEnabled =
        _searchEnabled && history.last.content.trim().isNotEmpty;
    try {
      await _refreshTopics();
      if (isAgent) {
        final repository = AgentStore();
        final previous = (await repository.forTopic(topic.id))[history.last.id];
        agentTask =
            previous != null &&
                previous.providerId == provider.id &&
                previous.protocol == provider.protocol &&
                previous.model == topic.model &&
                previous.endpoint == provider.baseUrl
            ? previous
            : AgentTask(
                providerId: provider.id,
                model: topic.model,
                protocol: provider.protocol,
                endpoint: provider.baseUrl,
                projectId: topic.projectId,
                topicId: topic.id,
                userMessageId: history.last.id,
                goal: history.last.titleContent,
                systemPrompt: systemPrompt,
                providerName: provider.name,
                providerPresetId: presetForProvider(provider)?.id,
              );
        final task = agentTask;
        final runner = AgentRunner(repository: repository);
        _agentRunner = runner;
        void progress() {
          if (!mounted || _topic?.id != topic.id) return;
          setState(() {
            _agentTasks[history.last.id] = task;
          });
          _reply.value = task.answer;
          if (task.answer.isNotEmpty) {
            firstTokenMs ??= watch.elapsedMilliseconds;
          }
          _chatScroll.scrollToLatest();
        }

        runner.addListener(progress);
        try {
          await runner.run(task);
        } finally {
          runner.removeListener(progress);
          runner.dispose();
          _agentRunner = null;
        }
        completed = task.status == 'completed';
        answer = completed ? task.answer : '';
        usage = task.usageComplete
            ? ReplyUsage(
                inputTokens: task.inputTokens,
                outputTokens: task.outputTokens,
              )
            : null;
        sources = task.sources
            .where(
              (s) =>
                  s['url'] is String &&
                  safeSearchUrl(s['url'] as String) != null,
            )
            .map(
              (s) => SearchSource(
                title: s['title'] as String? ?? '',
                url: s['url'] as String,
                excerpt: s['excerpt'] as String? ?? '',
              ),
            )
            .toList();
      } else {
        final currentProject = await ChatStore.instance.project(
          topic.projectId,
        );
        if (currentProject != null) {
          final questions = history.where((m) => m.role == 'user').toList();
          final query = questions.reversed
              .take(2)
              .map((m) => m.content)
              .join('\n');
          final room = AppPreferences.instance.contextWindowTokens ~/ 5;
          knowledge = await ChatStore.instance.retrieveKnowledge(
            currentProject.id,
            query,
            tokenBudget: room.clamp(512, 2400),
          );
          if (mounted && _topic?.id == topic.id) {
            setState(() => _replyKnowledge = knowledge);
          }
        }
        ({SearchProviderConfig config, String apiKey})? webSearch;
        if (searchEnabled) {
          final config = await ChatStore.instance.selectedSearchProvider();
          final searchKey = config == null
              ? null
              : await ChatStore.instance.searchApiKey(config);
          if (config == null || searchKey == null || searchKey.isEmpty) {
            throw SearchException(T('i18n.configure_a_search_service'));
          }
          webSearch = (config: config, apiKey: searchKey);
        }
        await for (final chunk in client.streamReply(
          history,
          topic.model,
          systemPrompt: systemPrompt,
          referenceContext: knowledgeContext(knowledge),
          contextWindowTokens: AppPreferences.instance.contextWindowTokens,
          onContextTrimmed: (omitted) {
            if (mounted &&
                _topic?.id == topic.id &&
                _contextTrimmed != (omitted > 0)) {
              setState(() => _contextTrimmed = omitted > 0);
            }
          },
          webSearch: webSearch,
          onSearchResults: (results) {
            sources = results;
            if (mounted) {
              setState(() {
                _replySources = results;
                _searching = false;
              });
            }
          },
          onUsage: (reported) {
            usage = (usage ?? const ReplyUsage()).merge(reported);
          },
        )) {
          answer += chunk;
          firstTokenMs ??= watch.elapsedMilliseconds;
          if (mounted && _topic?.id == topic.id) {
            _reply.value = answer;
            _chatScroll.scrollToLatest();
          }
        }
        completed = !_cancelRequested;
      }
    } catch (error) {
      if (!_cancelRequested && mounted && _topic?.id == topic.id) {
        setState(() {
          _error = error.toString();
          _errorAction = error is SearchException
              ? ChatErrorAction.search
              : error is ApiException
              ? switch (error.kind) {
                  ApiErrorKind.network when answer.isEmpty =>
                    ChatErrorAction.retry,
                  ApiErrorKind.auth => ChatErrorAction.configure,
                  ApiErrorKind.model => ChatErrorAction.model,
                  ApiErrorKind.context => ChatErrorAction.context,
                  _ => ChatErrorAction.request,
                }
              : ChatErrorAction.request;
        });
      }
    } finally {
      watch.stop();
      _replyTimer?.cancel();
      _replyTimer = null;
      client.cancel();
      _activeClient = null;
      int? answerMessageId = agentTask?.answerMessageId;
      if (!isAgent && answer.isNotEmpty) {
        answerMessageId = await ChatStore.instance.addMessage(
          topic.id,
          'assistant',
          answer,
          modelId: topic.model,
          provider: provider,
          firstTokenMs: firstTokenMs,
          totalMs: watch.elapsedMilliseconds,
          inputTokens: usage?.inputTokens,
          outputTokens: usage?.outputTokens,
          searchSources: sources,
          knowledgeSources: knowledge,
        );
      }
      final shouldGenerateTitle =
          completed &&
          answer.isNotEmpty &&
          history.length == 1 &&
          history.first.role == 'user';
      if (mounted) {
        setState(() {
          _sending = false;
          _sendingTopicId = null;
          _reply.value = '';
          _replySources = const [];
          _searching = false;
          _replyElapsedMs.value = 0;
        });
        if (_topic?.id == topic.id) {
          final messages = await ChatStore.instance.messages(topic.id);
          final tasks = await AgentStore().forTopic(topic.id);
          if (mounted && _topic?.id == topic.id) {
            setState(() {
              _messages = messages;
              _agentTasks = tasks;
            });
          }
          _chatScroll.scrollToLatest();
        }
        await _refreshTopics();
      }
      if (shouldGenerateTitle && mounted) {
        unawaited(
          _generateTitle(
            topic,
            provider,
            key,
            history.first.titleContent,
            answer,
          ),
        );
      }
      if (completed &&
          answer.isNotEmpty &&
          mounted &&
          !_playing &&
          answerMessageId != null &&
          AppPreferences.instance.autoReadReplies) {
        unawaited(_playSpeech(answer, messageId: answerMessageId));
      }
    }
  }

  void _scheduleMemoryUpdate(ChatTopic? topic, List<ChatMessage> messages) {
    if (topic == null ||
        topic.projectId != null ||
        _sending ||
        _starting ||
        _watchProcessing) {
      return;
    }
    final taskMessages = <int>{
      for (final task in _agentTasks.values) ...[
        if (task.userMessageId != null) task.userMessageId!,
        if (task.answerMessageId != null) task.answerMessageId!,
      ],
    };
    unawaited(
      _memory.schedule(
        topic,
        messages.where((m) => !taskMessages.contains(m.id)).toList(),
      ),
    );
  }

  Future<void> _generateTitle(
    ChatTopic topic,
    ProviderConfig provider,
    String key,
    String firstMessage,
    String answer,
  ) async {
    if (!await ApplePurchases.instance.refresh()) return;
    final client = ModelApiClient(provider, key);
    _titleClients.add(client);
    try {
      final title = await client
          .generateTopicTitle(topic.model, firstMessage, answer)
          .timeout(
            const Duration(seconds: 20),
            onTimeout: () {
              client.cancel();
              return null;
            },
          );
      if (title == null) return;
      final changed = await ChatStore.instance.updateTopicTitleIfUnchanged(
        topic.id,
        initialTopicTitle(firstMessage),
        title,
      );
      if (changed && mounted) await _refreshTopics();
    } catch (_) {
      // The first-message title remains available if summarization fails.
    } finally {
      _titleClients.remove(client);
    }
  }

  Future<void> _refreshTopics() async {
    final topics = await ChatStore.instance.topics();
    final projects = await ChatStore.instance.projects();
    if (!mounted) return;
    setState(() {
      _topics = topics;
      _projects = projects;
      if (_topic != null) {
        _topic = topics.where((item) => item.id == _topic!.id).firstOrNull;
      }
    });
  }

  Future<void> _refreshFeatureHints() async {
    final revision = _chatLocationRevision;
    final active = await _chatUsesMemory();
    if (mounted && revision == _chatLocationRevision) {
      setState(() => _globalMemoryActive = active);
    }
  }

  Future<bool> _chatUsesMemory() async {
    if (_currentProjectId != null) return false;
    final store = ChatStore.instance;
    final enabled = await store.memoryEnabled();
    final override = _topic == null
        ? _draftMemoryOverride
        : await store.memoryTopicOverride(_topic!.id);
    return topicUsesMemory(
      enabled: enabled,
      inGlobalPrompt: await store.memoryInGlobalPrompt(),
      topicOverride: override,
    );
  }

  Future<void> _toggleChatMemory() async {
    if (_currentProjectId != null) {
      _notify(T('i18n.project_memory_detail'));
      return;
    }
    final store = ChatStore.instance;
    if (!await store.memoryEnabled()) {
      if (mounted) _notify('i18n.memory_master_off');
      return;
    }
    final next = !(await _chatUsesMemory());
    final topic = _topic;
    if (topic == null) {
      if (mounted) {
        setState(() {
          _draftMemoryOverride = next;
          _globalMemoryActive = next;
        });
      }
      return;
    }
    await store.setMemoryTopicOverride(topic.id, next);
    await _refreshFeatureHints();
  }

  void _notify(String message) => showIosNotice(context, message);

  Future<void> _openMarkdownLink(String? href) async {
    final uri = href == null ? null : Uri.tryParse(href);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty) {
      _notify(T('i18n.unable_to_open_this_link'));
      return;
    }
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication) &&
          mounted) {
        _notify(T('i18n.unable_to_open_this_link'));
      }
    } catch (_) {
      if (mounted) _notify(T('i18n.unable_to_open_this_link'));
    }
  }

  Widget _topicsPanel({bool persistent = false}) => TopicScreen(
    key: ValueKey('topics_$persistent'),
    revision: Object.hashAll(
      _topics.map(
        (topic) => Object.hash(
          topic.id,
          topic.title,
          topic.projectId,
          topic.pinnedAt,
          topic.updatedAt,
        ),
      ),
    ),
    selection: _topicProjectFilter,
    onChooseProject: _chooseProjects,
    onSearchSelect: _chooseSearchMatch,
    onNewInProject: _newInProject,
    persistent: persistent,
    selectedId: _topic?.id,
    generatingTopicId: _sendingTopicId,
    onClose: _closeTopics,
    onSelect: _chooseTopic,
    onNew: _newFromDrawer,
    onSettings: _settingsFromDrawer,
    onQuickRecordings: supportsSenseVoice
        ? () => _openQuickRecordings(context, resetToChat: true)
        : null,
    onChanged: _load,
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide = isDesktopApp && constraints.maxWidth >= 900;
      if (!isDesktopApp) return _buildChat(context, false);
      _desktopWide = wide;
      _desktopRevision.value++;
      bool current() =>
          !Navigator.of(context).canPop() && !_navigation.canPop();
      return DesktopChatKeyboard(
        controller: _input,
        inputFocus: _inputFocus,
        onSend: () {
          if (current() && !_voiceMode) _send();
        },
        onNew: _newTopic,
        onSettings: _openSettings,
        child: DesktopChatLayout(
          showSidebar: wide,
          sidebar: _topicsPanel(persistent: true),
          chat: Navigator(
            key: _desktopNavigator,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
              pageBuilder: (context, _, _) => ValueListenableBuilder<int>(
                valueListenable: _desktopRevision,
                builder: (context, _, _) => _buildChat(context, _desktopWide),
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _attachmentDropArea(Widget child) => isDesktopApp
      ? DesktopAttachmentDrop(
          enabled:
              !_loading &&
              !_attachmentBusy &&
              (ModalRoute.of(context)?.isCurrent ?? true),
          onDrop: _dropAttachments,
          child: child,
        )
      : child;

  Widget _buildChat(BuildContext context, bool wide) {
    final provider = _providers
        .where((item) => item.id == _currentProviderId)
        .firstOrNull;
    final activeModel = _topic != null || _hasDraft;
    final title = activeModel
        ? '${provider?.name ?? T('i18n.service_deleted')} · ${_currentModel ?? ''}'
        : T('AI Link');
    return Scaffold(
      key: _scaffoldKey,
      // Subscribe to theme changes so the entire chat follows system appearance.
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      drawer: wide
          ? null
          : SizedBox(
              width:
                  MediaQuery.sizeOf(context).width
                      .clamp(0.0, 420.0)
                      .toDouble() *
                  .86,
              child: _topicsPanel(),
            ),
      appBar: iosAppBar(
        title: title,
        backgroundColor: IosColors.chatChrome,
        leading: wide
            ? null
            : IosNavButton(
                icon: CupertinoIcons.line_horizontal_3,
                onPressed: _openTopics,
              ),
        titleWidget: ChatModelTitle(
          label: title,
          providerName: provider?.name,
          providerPresetId: provider == null
              ? null
              : presetForProvider(provider)?.id,
          onPressed: _providers.isEmpty ? null : _changeModel,
        ),
        actions: [
          ChatMoreButton(
            onNewTopic: _newTopic,
            onProject: _canAssignProject ? _assignCurrentProject : null,
            projectAssigned: _currentProjectId != null,
            onModel: _changeModel,
            onSettings: _openSettings,
            onMessageSettings: _openMessageSettings,
          ),
        ],
      ),
      body: _attachmentDropArea(
        Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: isDesktopApp ? 960 : double.infinity,
            child: _loading
                ? const Center(child: CupertinoActivityIndicator(radius: 14))
                : Column(
                    children: [
                      if (_currentProjectId != null)
                        CupertinoButton(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 6,
                          ),
                          onPressed: _sending || _starting
                              ? null
                              : _manageCurrentProject,
                          child: Row(
                            children: [
                              const Icon(CupertinoIcons.folder, size: 16),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _projects
                                          .where(
                                            (p) => p.id == _currentProjectId,
                                          )
                                          .firstOrNull
                                          ?.name ??
                                      T('i18n.project_space'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const Icon(
                                CupertinoIcons.chevron_right,
                                size: 14,
                              ),
                            ],
                          ),
                        ),
                      Expanded(
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (_) => _inputFocus.unfocus(),
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: _topic == null && !_hasDraft
                                    ? ChatWelcome(
                                        hasProviders: _providers.isNotEmpty,
                                        onPrimary: _providers.isEmpty
                                            ? _openProviders
                                            : _newTopic,
                                      )
                                    : _chatList(),
                              ),
                              Positioned(
                                right: 16,
                                bottom: 12,
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _chatScroll.showLatest,
                                  builder: (_, visible, _) => !visible
                                      ? const SizedBox.shrink()
                                      : CupertinoButton(
                                          key: const Key('chat-return-latest'),
                                          minimumSize: const Size(44, 44),
                                          padding: const EdgeInsets.all(10),
                                          color: IosColors.surface,
                                          onPressed: () => _chatScroll
                                              .scrollToLatest(force: true),
                                          child: Icon(
                                            CupertinoIcons.arrow_down,
                                            color: IosColors.blue,
                                            size: 20,
                                            semanticLabel: T(
                                              'i18n.return_latest',
                                            ),
                                          ),
                                        ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_error != null)
                        ChatErrorCard(
                          messageKey: _error!,
                          action: _errorAction,
                          canRetryFromLastUser:
                              _messages.lastOrNull?.role == 'user',
                          onCheckProvider: _editCurrentProvider,
                          onCheckSearch: _openSearchSettings,
                          onRetry: _retryReply,
                          onAdjustContext: () => _pushRoute<void>(
                            appPageRoute(
                              builder: (_) => const ChatContextScreen(),
                            ),
                          ),
                          onNewTopic: _newTopic,
                          onChangeModel: _changeModel,
                        ),
                      ChatComposer(
                        attachments: _attachments,
                        pickingAttachment: _pickingAttachment,
                        onAddAttachment: _pickAttachment,
                        onRemoveAttachment: _removeAttachment,
                        controller: _input,
                        focusNode: _inputFocus,
                        voiceMode: _voiceMode,
                        transcribing: _transcribing,
                        transcriptionStatusKey: _transcriptionStatusKey,
                        voicePointerDown: _voicePointerDown,
                        sending: _sending || _agentRunningHere,
                        inputEnabled: _draftReady && !_switchingDraft,
                        starting: _starting || _switchingDraft || !_draftReady,
                        recording: _recording,
                        hasProviders: _providers.isNotEmpty,
                        onToggleVoiceMode: _toggleVoiceMode,
                        onVoiceDown: _voiceDown,
                        onVoiceMove: _voiceMove,
                        onVoiceUp: _voiceUp,
                        onVoiceCancel: _voiceCancel,
                        onSend: _send,
                        onStop: _stopReply,
                        featureHints: AnimatedBuilder(
                          animation: AppPreferences.instance,
                          builder: (context, _) => ChatFeatureHints(
                            search: _searchEnabled,
                            readAloud:
                                AppPreferences.instance.autoReadReplies &&
                                _canSpeak,
                            agent: AppPreferences.instance.agentEnabled,
                            memory:
                                _globalMemoryActive &&
                                _currentProjectId == null,
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  Widget _chatList() {
    final showReply = _sending && _sendingTopicId == _topic?.id;
    final count = _messages.length + (showReply ? 1 : 0);
    if (count == 0) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.chat_bubble_text,
              size: 40,
              color: IosColors.secondary,
            ),
            const SizedBox(height: 13),
            Text(
              T('i18n.start_new_chat'),
              style: TextStyle(
                color: IosColors.label,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              T('i18n.type_a_message_to_begin'),
              style: TextStyle(color: IosColors.secondary, fontSize: 14),
            ),
          ],
        ),
      );
    }
    return NotificationListener<ScrollNotification>(
      onNotification: _chatScroll.onScrollNotification,
      child: ListView.builder(
        controller: _chatScroll.controller,
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
        itemCount: count,
        itemBuilder: (context, index) {
          if (index == _messages.length) {
            return ChatStreamingReply(
              reply: _reply,
              builder: (context, text) => _agentRunningHere && text.isEmpty
                  ? const SizedBox.shrink()
                  : MessageBubble(
                      role: 'assistant',
                      content: text,
                      loading: true,
                      showLoadingStatus: !_agentRunningHere,
                      searchSources: _replySources,
                      knowledgeSources: _replyKnowledge,
                      replyElapsedMs: _replyElapsedMs,
                      searching: _searching,
                      contextTrimmed: _contextTrimmed,
                      speechState: SpeechPlaybackState.idle,
                      speechEnabled: false,
                      onCopy: () => _copyBubble(text, renderMarkdown: true),
                      onOpenLink: _openMarkdownLink,
                    ),
            );
          }
          final message = _messages[index];
          final messageId = message.id;
          final highlighted = message.id == _revealMessageId;
          return ColoredBox(
            key: highlighted ? _revealKey : null,
            color: highlighted
                ? IosColors.blue.withValues(alpha: .12)
                : const Color(0x00000000),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MessageBubble(
                  role: message.role,
                  content: message.content,
                  attachments: message.attachments,
                  messageId: messageId,
                  searchSources: message.searchSources,
                  knowledgeSources: message.knowledgeSources,
                  providerName: message.providerName,
                  providerPresetId: message.providerPresetId,
                  modelId: message.modelId,
                  firstTokenMs: message.firstTokenMs,
                  totalMs: message.totalMs,
                  inputTokens: message.inputTokens,
                  outputTokens: message.outputTokens,
                  replyElapsedMs: _replyElapsedMs,
                  searching: _searching,
                  contextTrimmed: _contextTrimmed,
                  speechState: messageId == _speechMessageId
                      ? _speechState
                      : SpeechPlaybackState.idle,
                  speechEnabled:
                      !_playing ||
                      (messageId == _speechMessageId &&
                          _speechState == SpeechPlaybackState.playing),
                  onSpeak: message.role == 'user' || !_canSpeak
                      ? null
                      : () =>
                            _playSpeech(message.content, messageId: messageId),
                  onCopy: () => _copyBubble(
                    message.content,
                    renderMarkdown: message.role != 'user',
                  ),
                  onOpenLink: _openMarkdownLink,
                ),
                for (final task in _agentTasks.values.where(
                  (t) =>
                      t.answerMessageId == message.id ||
                      t.userMessageId == message.id &&
                          t.answerMessageId == null,
                ))
                  ChatAgentCard(
                    task: task,
                    elapsedMilliseconds:
                        _sending && _sendingTopicId == task.topicId
                        ? _replyElapsedMs
                        : null,
                    running:
                        AgentRunner.active?.currentTask?.id == task.id &&
                        task.status == 'running',
                    onDetails: () => _openAgentDetails(task),
                    onOpenChat: _openAgentChat,
                    retryWithCurrentModel:
                        task.providerId != _currentProviderId ||
                        task.model != _currentModel ||
                        _providers.any(
                          (p) =>
                              p.id == _currentProviderId &&
                              (p.protocol != task.protocol ||
                                  task.endpoint.isNotEmpty &&
                                      p.baseUrl != task.endpoint),
                        ),
                    onPause: _stopReply,
                    onResume:
                        !_sending &&
                            !AgentRunner.isBusy &&
                            _messages.lastOrNull?.id == task.userMessageId
                        ? () => _resumeAgent(task)
                        : null,
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _copyBubble(
    String content, {
    required bool renderMarkdown,
  }) async {
    final format = await showAppModalPopup<MessageCopyFormat>(
      context: context,
      builder: (sheetContext) => CupertinoActionSheet(
        title: Text(T('i18n.copy_message')),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.pop(sheetContext, MessageCopyFormat.markdown),
            child: Text(T('i18n.copy_markdown_source')),
          ),
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.pop(sheetContext, MessageCopyFormat.formatted),
            child: Text(T('i18n.copy_formatted_text')),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheetContext),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (format == null) return;
    try {
      await copyMessage(content, format, renderMarkdown: renderMarkdown);
      if (mounted) _notify(T('i18n.copied'));
    } catch (_) {
      if (mounted) _notify(T('i18n.could_not_copy'));
    }
  }
}
