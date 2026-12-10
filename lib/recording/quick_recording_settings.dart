import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/chat/model_picker.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/core/storefront_policy.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';

String recordingCloudVoiceLabel(VoiceProviderConfig voice) =>
    voice.asrModel.trim().isEmpty
    ? voice.name
    : '${voice.name} · ${voice.asrModel}';

RecordingTextVersion recordingCloudVersion(VoiceProviderConfig voice) =>
    RecordingTextVersion.cloudModel(
      providerId: voice.id,
      model: voice.asrModel,
      label: recordingCloudVoiceLabel(voice),
    );

enum RecordingTask { summary, correction }

class RecordingSettings {
  RecordingSettings(this.store);

  final ChatStore store;
  static const cloudKey = 'quick_recording_cloud_voice';
  static const _asrDefaultsKey = 'quick_recording_asr_defaults';
  static const autoSpeakersKey = 'quick_recording_auto_speakers';
  static const _visibleVersionsKey = 'quick_recording_visible_versions';
  static String modelKey(RecordingTask task) =>
      'quick_recording_model_${task.name}';

  Future<(ProviderConfig, String)?> textModel(RecordingTask task) async {
    final saved = await store.setting(modelKey(task));
    final selection =
        ChatSelection.tryParse(saved) ?? await store.lastChatSelection();
    final providers = await store.providers();
    final provider = providers
        .where((item) => item.id == selection?.providerId)
        .firstOrNull;
    if (provider != null &&
        selection != null &&
        !StorefrontPolicy.instance.blocks(
          provider.baseUrl,
          presetId: provider.presetId,
          model: selection.model,
        )) {
      return (provider, selection.model);
    }
    if (saved != null) return null;
    final fallback = providers
        .where(
          (item) =>
              item.model.isNotEmpty &&
              !StorefrontPolicy.instance.blocks(
                item.baseUrl,
                presetId: item.presetId,
                model: item.model,
              ),
        )
        .firstOrNull;
    return fallback == null ? null : (fallback, fallback.model);
  }

  Future<List<VoiceProviderConfig>> cloudProviders() async {
    final legacy = await store.setting(cloudKey);
    final services = (await store.voiceProviders())
        .where(
          (item) =>
              (item.asrModel.isNotEmpty ||
                  item.protocol == VoiceProtocol.deepseek) &&
              !StorefrontPolicy.instance.blocks(
                item.baseUrl,
                model: item.asrModel,
              ),
        )
        .toList();
    final prior = services.indexWhere((voice) => voice.id == legacy);
    if (prior > 0) services.insert(0, services.removeAt(prior));
    return services;
  }

  Future<VoiceProviderConfig?> voiceFor(RecordingTextVersion version) async =>
      (await cloudProviders())
          .where((voice) => recordingCloudVersion(voice) == version)
          .firstOrNull;

  Future<List<RecordingAsrDefault>> asrDefaults() async {
    final stored = await store.setting(_asrDefaultsKey);
    if (stored == null) return const [];
    try {
      final entries = jsonDecode(stored);
      if (entries is List) {
        return entries.map(RecordingAsrDefault.fromJson).nonNulls.toList()
          ..sort((a, b) => a.sinceMs.compareTo(b.sinceMs));
      }
    } on FormatException {
      // A malformed preference should not prevent opening the archive.
    }
    return const [];
  }

  Future<List<RecordingAsrDefault>> saveDefaultAsr(
    RecordingTextVersion model,
  ) async {
    final entries = await asrDefaults();
    if (!model.isAsrModel ||
        model == (entries.lastOrNull?.model ?? RecordingTextVersion.local)) {
      return entries;
    }
    final updated = [
      ...entries,
      RecordingAsrDefault(DateTime.now().millisecondsSinceEpoch, model),
    ];
    await store.saveSetting(_asrDefaultsKey, jsonEncode(updated));
    return updated;
  }

  Future<void> saveTextModel(RecordingTask task, ChatSelection? choice) =>
      choice == null
      ? store.deleteSetting(modelKey(task))
      : store.saveSetting(modelKey(task), choice.toJson());

  Future<bool> autoIdentifySpeakers() async =>
      (await store.setting(autoSpeakersKey)) != '0';

  Future<void> saveAutoIdentifySpeakers(bool enabled) =>
      store.saveSetting(autoSpeakersKey, enabled ? '1' : '0');

  Future<Set<RecordingTextVersion>> visibleTranscriptVersions() async {
    final defaults = supportsSenseVoice
        ? RecordingTextVersion.values.toSet()
        : {
            RecordingTextVersion.local,
            RecordingTextVersion.corrected,
            RecordingTextVersion.cloud,
          };
    final value = await store.setting(_visibleVersionsKey);
    if (value == null) return defaults;
    final names = value.split(',');
    final versions = RecordingTextVersion.values
        .where((version) => names.contains(version.name))
        .toSet();
    return versions.isEmpty ? defaults : versions;
  }

  Future<void> saveVisibleTranscriptVersions(
    Set<RecordingTextVersion> versions,
  ) => store.saveSetting(
    _visibleVersionsKey,
    versions.map((version) => version.name).join(','),
  );
}

Future<({RecordingTextVersion? model, bool configure})?> chooseRecordingAsr(
  BuildContext context, {
  required List<VoiceProviderConfig> services,
  required bool choosingDefault,
  required RecordingTextVersion selected,
}) => showAppModalPopup<({RecordingTextVersion? model, bool configure})>(
  context: context,
  builder: (sheet) => CupertinoActionSheet(
    title: Text(
      T(
        choosingDefault ? 'i18n.quick_default_asr' : 'i18n.quick_recording_asr',
      ),
    ),
    message: Text(
      T(
        choosingDefault
            ? 'i18n.quick_default_asr_hint'
            : 'i18n.quick_choose_asr_hint',
      ),
    ),
    actions: [
      if (!choosingDefault)
        CupertinoActionSheetAction(
          onPressed: () =>
              Navigator.pop(sheet, (model: null, configure: false)),
          child: Text(T('i18n.quick_use_original_asr')),
        ),
      for (final version in [
        if (supportsSenseVoice) ...[
          RecordingTextVersion.local,
          RecordingTextVersion.qwen,
        ],
        ...services.map(recordingCloudVersion),
      ])
        CupertinoActionSheetAction(
          isDefaultAction: selected == version,
          onPressed: () =>
              Navigator.pop(sheet, (model: version, configure: false)),
          child: Text(
            F(
              version.isCloudModel
                  ? 'i18n.quick_asr_cloud_option'
                  : 'i18n.quick_asr_local_option',
              [version.modelLabel],
            ),
          ),
        ),
      CupertinoActionSheetAction(
        onPressed: () => Navigator.pop(sheet, (model: null, configure: true)),
        child: Text(T('i18n.offline_model_go_voice_settings')),
      ),
    ],
    cancelButton: CupertinoActionSheetAction(
      onPressed: () => Navigator.pop(sheet),
      child: Text(T('i18n.cancel')),
    ),
  ),
);

class QuickRecordingSettingsScreen extends StatefulWidget {
  const QuickRecordingSettingsScreen({super.key, this.settings, this.library});

  final RecordingSettings? settings;
  final QuickRecordingLibrary? library;

  @override
  State<QuickRecordingSettingsScreen> createState() =>
      _QuickRecordingSettingsScreenState();
}

class _QuickRecordingSettingsScreenState
    extends State<QuickRecordingSettingsScreen> {
  late final RecordingSettings _settings =
      widget.settings ?? RecordingSettings(ChatStore.instance);
  final _labels = <RecordingTask, String>{};
  bool _autoSpeakers = true;
  RecordingTextVersion _defaultAsr = RecordingTextVersion.local;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final labels = <RecordingTask, String>{};
    for (final task in RecordingTask.values) {
      final saved = await _settings.store.setting(
        RecordingSettings.modelKey(task),
      );
      final model = await _settings.textModel(task);
      labels[task] = switch ((saved, model)) {
        (null, _) => T('i18n.quick_follow_chat'),
        (_, (final provider, final id)) => '${provider.name} · $id',
        _ => T('i18n.quick_recording_choose_model'),
      };
    }
    final autoSpeakers = await _settings.autoIdentifySpeakers();
    final defaults = await _settings.asrDefaults();
    if (mounted) {
      setState(() {
        _labels.addAll(labels);
        _autoSpeakers = autoSpeakers;
        _defaultAsr = defaults.lastOrNull?.model ?? RecordingTextVersion.local;
      });
    }
  }

  Future<void> _chooseDefaultAsr() async {
    final services = await _settings.cloudProviders();
    if (!mounted) return;
    final choice = await chooseRecordingAsr(
      context,
      services: services,
      choosingDefault: true,
      selected: _defaultAsr,
    );
    if (!mounted || choice == null) return;
    if (choice.configure) {
      await Navigator.push<void>(
        context,
        appPageRoute(builder: (_) => const VoiceSettingsScreen()),
      );
      return;
    }
    final model = choice.model;
    if (model == null) return;
    final defaults = await _settings.saveDefaultAsr(model);
    final library = widget.library ?? QuickRecordingLibrary.shared;
    library.setAsrDefaults(defaults);
    if (mounted) setState(() => _defaultAsr = model);
    await library.refresh();
  }

  Future<void> _pickText(RecordingTask task) async {
    final providers = (await _settings.store.providers())
        .where(
          (provider) => !StorefrontPolicy.instance.blocks(
            provider.baseUrl,
            presetId: provider.presetId,
          ),
        )
        .toList();
    if (!mounted) return;
    final chosen = await showAppModalPopup<int>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(T('i18n.choose_model')),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, 0),
            child: Text(T('i18n.quick_follow_chat')),
          ),
          for (final provider in providers)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, provider.id),
              child: Text(provider.name),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(T('i18n.cancel')),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    if (chosen == 0) {
      await _settings.saveTextModel(task, null);
      await _load();
      return;
    }
    final provider = providers.firstWhere((value) => value.id == chosen);
    final cache = await _settings.store.cachedModels(provider);
    final key = await _settings.store.apiKey(provider.id);
    if (!mounted) return;
    List<String> allowed(Iterable<String> values) => values
        .where(
          (model) =>
              model.isNotEmpty &&
              !StorefrontPolicy.instance.blocks(
                provider.baseUrl,
                presetId: provider.presetId,
                model: model,
              ),
        )
        .toSet()
        .toList();
    final model = await Navigator.push<String>(
      context,
      appPageRoute(
        builder: (_) => ModelPicker(
          models: allowed([provider.model, ...?cache?.models]),
          fetchedAt: cache?.fetchedAt,
          onRefresh: key == null || key.isEmpty
              ? null
              : () async {
                  final models = await ModelApiClient(
                    provider,
                    key,
                  ).fetchModels();
                  await _settings.store.saveModelCache(provider, models);
                  return allowed(models);
                },
        ),
      ),
    );
    if (model != null) {
      await _settings.saveTextModel(task, ChatSelection(provider.id, model));
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: IosColors.background,
    appBar: iosAppBar(
      title: T('i18n.quick_recording_settings'),
      leading: IosNavButton(
        icon: CupertinoIcons.back,
        onPressed: () => Navigator.pop(context),
      ),
    ),
    body: SafeArea(
      child: ListView(
        children: [
          IosSection(
            title: 'i18n.quick_settings_transcription',
            footer: 'i18n.quick_default_asr_hint',
            children: [
              IosRow(
                title: 'i18n.quick_default_asr',
                subtitle: _defaultAsr.modelLabel,
                subtitleMaxLines: 2,
                onTap: _chooseDefaultAsr,
              ),
              IosRow(
                title: 'i18n.voice_services',
                subtitle: 'i18n.quick_settings_voice_services_hint',
                onTap: () => Navigator.push<void>(
                  context,
                  appPageRoute(builder: (_) => const VoiceSettingsScreen()),
                ),
              ),
            ],
          ),
          if (supportsSenseVoice)
            IosSection(
              title: 'i18n.quick_settings_speakers',
              footer: 'i18n.quick_auto_speakers_hint',
              children: [
                IosRow(
                  title: T('i18n.quick_auto_speakers'),
                  chevron: false,
                  trailing: CupertinoSwitch(
                    value: _autoSpeakers,
                    activeTrackColor: IosColors.blue,
                    onChanged: (value) async {
                      setState(() => _autoSpeakers = value);
                      await _settings.saveAutoIdentifySpeakers(value);
                    },
                  ),
                ),
              ],
            ),
          IosSection(
            title: 'i18n.quick_settings_text_processing',
            children: [
              IosRow(
                title: 'i18n.quick_correction_model',
                subtitle: _labels[RecordingTask.correction],
                onTap: () => _pickText(RecordingTask.correction),
              ),
              IosRow(
                title: 'i18n.quick_summary_model',
                subtitle: _labels[RecordingTask.summary],
                onTap: () => _pickText(RecordingTask.summary),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
