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

String recordingCloudVoiceLabel(VoiceProviderConfig voice) =>
    voice.asrModel.trim().isEmpty
    ? voice.name
    : '${voice.name} · ${voice.asrModel}';

enum RecordingTask { summary, correction }

class RecordingSettings {
  RecordingSettings(this.store);

  final ChatStore store;
  static const cloudKey = 'quick_recording_cloud_voice';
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

  Future<List<VoiceProviderConfig>> cloudProviders() async =>
      (await store.voiceProviders())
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

  Future<VoiceProviderConfig?> cloudVoice() async {
    final id = await store.setting(cloudKey);
    return (await cloudProviders()).where((item) => item.id == id).firstOrNull;
  }

  Future<void> saveTextModel(RecordingTask task, ChatSelection? choice) =>
      choice == null
      ? store.deleteSetting(modelKey(task))
      : store.saveSetting(modelKey(task), choice.toJson());

  Future<void> saveCloudVoice(VoiceProviderConfig? choice) => choice == null
      ? store.deleteSetting(cloudKey)
      : store.saveSetting(cloudKey, choice.id);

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

class QuickRecordingSettingsScreen extends StatefulWidget {
  const QuickRecordingSettingsScreen({super.key, this.settings});

  final RecordingSettings? settings;

  @override
  State<QuickRecordingSettingsScreen> createState() =>
      _QuickRecordingSettingsScreenState();
}

class _QuickRecordingSettingsScreenState
    extends State<QuickRecordingSettingsScreen> {
  late final RecordingSettings _settings =
      widget.settings ?? RecordingSettings(ChatStore.instance);
  final _labels = <RecordingTask, String>{};
  String? _cloud;
  bool _autoSpeakers = true;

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
    final cloud = await _settings.cloudVoice();
    final autoSpeakers = await _settings.autoIdentifySpeakers();
    if (mounted) {
      setState(() {
        _labels.addAll(labels);
        _cloud = cloud == null ? null : recordingCloudVoiceLabel(cloud);
        _autoSpeakers = autoSpeakers;
      });
    }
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

  Future<void> _pickCloud() async {
    final services = await _settings.cloudProviders();
    if (!mounted) return;
    final choice = await chooseRecordingCloudVoice(
      context,
      services,
      allowClear: _cloud != null,
    );
    if (choice == null) return;
    await _settings.saveCloudVoice(choice.cleared ? null : choice.voice);
    await _load();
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
            footer: T('i18n.quick_recording_settings_hint'),
            children: [
              IosRow(
                title: T('i18n.quick_summary_model'),
                subtitle: _labels[RecordingTask.summary],
                onTap: () => _pickText(RecordingTask.summary),
              ),
              IosRow(
                title: T('i18n.quick_correction_model'),
                subtitle: _labels[RecordingTask.correction],
                onTap: () => _pickText(RecordingTask.correction),
              ),
              IosRow(
                title: T('i18n.quick_cloud_model'),
                subtitle: _cloud ?? T('i18n.not_set'),
                onTap: _pickCloud,
              ),
            ],
          ),
          if (supportsSenseVoice)
            IosSection(
              footer: T('i18n.quick_auto_speakers_hint'),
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
        ],
      ),
    ),
  );
}

class RecordingCloudVoiceChoice {
  const RecordingCloudVoiceChoice._(this.voice, this.cleared);

  const RecordingCloudVoiceChoice.selected(VoiceProviderConfig voice)
    : this._(voice, false);
  const RecordingCloudVoiceChoice.clear() : this._(null, true);

  final VoiceProviderConfig? voice;
  final bool cleared;
}

Future<RecordingCloudVoiceChoice?> chooseRecordingCloudVoice(
  BuildContext context,
  List<VoiceProviderConfig> services, {
  bool allowClear = false,
}) => showAppModalPopup<RecordingCloudVoiceChoice>(
  context: context,
  builder: (context) => CupertinoActionSheet(
    title: Text(T('i18n.quick_cloud_model')),
    message: services.isEmpty ? Text(T('i18n.quick_cloud_configure')) : null,
    actions: [
      if (allowClear)
        CupertinoActionSheetAction(
          onPressed: () =>
              Navigator.pop(context, const RecordingCloudVoiceChoice.clear()),
          child: Text(T('i18n.quick_clear_selection')),
        ),
      for (final voice in services)
        CupertinoActionSheetAction(
          onPressed: () =>
              Navigator.pop(context, RecordingCloudVoiceChoice.selected(voice)),
          child: Text(recordingCloudVoiceLabel(voice)),
        ),
    ],
    cancelButton: CupertinoActionSheetAction(
      onPressed: () => Navigator.pop(context),
      child: Text(T('i18n.cancel')),
    ),
  ),
);
