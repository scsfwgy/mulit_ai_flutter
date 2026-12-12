import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_transcript_screen.dart';
import 'package:mulit_ai_flutter/recording/quick_recordings_screen.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_waveform.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';

import 'sqflite_stub.dart';

const _id = '7BD5B0EB-587A-4485-B4BD-87D971B0F915';
const _start = 1796690000000;

class _PendingSummaryHttpClient extends Fake implements HttpClient {
  final request = Completer<HttpClientRequest>();

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> postUrl(Uri url) => request.future;

  @override
  void close({bool force = false}) {
    if (!request.isCompleted) {
      request.completeError(const SocketException('Cancelled'));
    }
  }
}

class _FakeChatStore extends Fake implements ChatStore {
  final values = <String, String>{};
  final providerList = <ProviderConfig>[];
  final voiceList = <VoiceProviderConfig>[];
  final voiceKeys = <String, String?>{};
  final providerKeys = <int, String?>{};
  ChatSelection? chatSelection;

  @override
  Future<String?> setting(String key) async => values[key];

  @override
  Future<void> saveSetting(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> deleteSetting(String key) async {
    values.remove(key);
  }

  @override
  Future<List<ProviderConfig>> providers() async => providerList;

  @override
  Future<ChatSelection?> lastChatSelection() async => chatSelection;

  @override
  Future<String?> apiKey(int providerId) async => providerKeys[providerId];

  @override
  Future<List<VoiceProviderConfig>> voiceProviders() async => voiceList;

  @override
  Future<String?> voiceApiKey(VoiceProviderConfig config) async =>
      voiceKeys[config.id];
}

class _TestQuickRecordingLibrary extends QuickRecordingLibrary {
  _TestQuickRecordingLibrary(super.root);

  @override
  Future<void> saveEdition(
    String id,
    RecordingTextVersion version,
    Map<int, String> parts,
  ) async {
    recordings = [
      for (final rec in recordings)
        if (rec.id == id)
          QuickRecording(
            id: rec.id,
            createdAt: rec.createdAt,
            phase: rec.phase,
            expectedCount: rec.expectedCount,
            number: rec.number,
            automaticAsr: rec.automaticAsr,
            asrOverride: rec.asrOverride,
            summary: rec.summary,
            speakerSegments: rec.speakerSegments,
            parts: [
              for (final part in rec.parts)
                if (parts.containsKey(part.index))
                  QuickRecordingPart(
                    index: part.index,
                    offsetMs: part.offsetMs,
                    durationMs: part.durationMs,
                    path: part.path,
                    transcript: version == RecordingTextVersion.local
                        ? parts[part.index]
                        : part.transcript,
                    qwen: version == RecordingTextVersion.qwen
                        ? parts[part.index]
                        : part.qwen,
                    corrected: version == RecordingTextVersion.corrected
                        ? parts[part.index]
                        : part.corrected,
                    cloud: version == RecordingTextVersion.cloud
                        ? parts[part.index]
                        : part.cloud,
                    cloudFailed: version != RecordingTextVersion.cloud && part.cloudFailed,
                    cloudEditions: {
                      ...part.cloudEditions,
                      if (version.isCloudModel)
                        version: (text: parts[part.index], failed: false),
                    },
                    audioBytes: part.audioBytes,
                    activity: part.activity,
                    localSpeakers: part.localSpeakers,
                    qwenSpeakers: part.qwenSpeakers,
                  )
                else
                  part,
            ],
          )
        else
          rec,
    ];
    notifyListeners();
  }
}

Future<void> _chooseSection(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(const ValueKey('recording-section')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.tap(find.widgetWithText(CupertinoActionSheetAction, T(key)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _openDetailMenu(WidgetTester tester) async {
  await tester.tap(find.byTooltip(T('i18n.quick_more_actions')));
  await tester.pumpAndSettle();
}

Future<void> _openVersions(WidgetTester tester) async {
  await _openDetailMenu(tester);
  await tester.tap(find.text(T('i18n.quick_versions_and_comparison')));
  await tester.pumpAndSettle();
}

Future<void> _openSummary(WidgetTester tester) async {
  await _chooseSection(tester, 'i18n.rec_summary');
  await tester.pumpAndSettle();
}

Future<void> _selectRecordingAsr(
  WidgetTester tester,
  String label, {
  bool cloud = false,
}) async {
  await _chooseSection(tester, 'i18n.quick_tab_asr_operations');
  await tester.pumpAndSettle();
  await _openDetailMenu(tester);
  await tester.tap(find.text(T('i18n.quick_recording_asr')));
  await tester.pumpAndSettle();
  final option = find.widgetWithText(
    CupertinoActionSheetAction,
    F(cloud ? 'i18n.quick_asr_cloud_option' : 'i18n.quick_asr_local_option', [label]),
  );
  await tester.tap(option);
  await tester.pumpAndSettle();
  final selected = find.text(
    F(cloud ? 'i18n.quick_asr_cloud_option' : 'i18n.quick_asr_local_option', [
      label,
    ]),
  );
  for (var attempt = 0; attempt < 100 && selected.evaluate().isEmpty; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(selected, findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(useSqflitePluginFactory);
  setUp(() {
    const record = MethodChannel('com.llfbandit.record/messages');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(record, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(record, null));
  });

  test('RecordingSettings falls back to chat model and persists overrides', () async {
    final store = _FakeChatStore()
      ..providerList.addAll(const [
        ProviderConfig(
          id: 1,
          name: 'OpenAI',
          baseUrl: 'https://api.openai.com/v1',
          model: 'gpt-4o-mini',
          protocol: ApiProtocol.openAi,
        ),
        ProviderConfig(
          id: 2,
          name: 'Claude',
          baseUrl: 'https://api.anthropic.com',
          model: 'claude-sonnet',
          protocol: ApiProtocol.anthropic,
        ),
      ])
      ..chatSelection = const ChatSelection(1, 'gpt-4o');
    final settings = RecordingSettings(store);

    final fallback = await settings.textModel(RecordingTask.summary);
    expect(fallback?.$1.id, 1);
    expect(fallback?.$2, 'gpt-4o');

    await settings.saveTextModel(
      RecordingTask.correction,
      const ChatSelection(2, 'claude-haiku'),
    );
    final chosen = await settings.textModel(RecordingTask.correction);
    expect(chosen?.$1.id, 2);
    expect(chosen?.$2, 'claude-haiku');
  });

  test('cloudTranscribeQuickRecording skips silence and saves per clip', () async {
    final parts = [
      const QuickRecordingPart(
        index: 0,
        offsetMs: 0,
        durationMs: 25000,
        path: '/tmp/0.m4a',
        transcript: '',
        audioBytes: 1024,
        activity: [RecordingActivity(0, 25000, 'silence')],
      ),
      const QuickRecordingPart(
        index: 1,
        offsetMs: 25000,
        durationMs: 25000,
        path: '/tmp/1.m4a',
        transcript: '旧文字',
        audioBytes: 2048,
        activity: [RecordingActivity(0, 25000, 'speech')],
      ),
    ];
    final voice = VoiceProviderConfig(
      id: 'v1',
      name: 'DeepSeek Voice',
      protocol: VoiceProtocol.deepseek,
      baseUrl: 'https://api.deepseek.com',
      asrModel: '',
      ttsModel: '',
      voice: '',
    );
    expect(recordingCloudVoiceLabel(voice), 'DeepSeek Voice');

    final saved = <int, String>{};
    final progress = <(int, int)>[];
    final loadedIndices = <int>[];

    await cloudTranscribeQuickRecording(
      parts: parts,
      voice: voice,
      apiKey: 'secret-key',
      loadPcm: (index) async {
        loadedIndices.add(index);
        return Uint8List(3200);
      },
      canceled: () => false,
      clientChanged: (_) {},
      onProgress: (done, total) => progress.add((done, total)),
      save: (batch) async => saved.addAll(batch),
      clientFactory: (cfg, key) => VoiceClient(
        cfg,
        key,
        client: MockClient((request) async {
          expect(request.url.path, '/tools/asr');
          return http.Response.bytes(
            utf8.encode(jsonEncode({'text': '云端准确转写'})),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      ),
    );

    expect(loadedIndices, [1]);
    expect(saved, {1: '云端准确转写'});
    expect(progress, [(0, 1), (1, 1)]);
  });

  testWidgets(
    'QuickRecordingsScreen shows size, opens settings, and checks delete-audio dialog',
    timeout: const Timeout(Duration(seconds: 15)),
    (tester) async {
      late Directory root;
      late QuickRecordingLibrary library;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-widget-test-');
        final folder = await Directory('${root.path}/$_id').create();
        await File(
          '${folder.path}/part-0.m4a',
        ).writeAsBytes(List.filled(2048, 7));
        await File('${folder.path}/part-0.json').writeAsString(
          jsonEncode({
            'id': _id,
            'index': 0,
            'createdAt': _start,
            'startedAt': _start,
            'durationMs': 25000,
          }),
        );
        await File('${folder.path}/text-0.txt').writeAsString('测试语音内容');
        await File('${folder.path}/activity-0.json').writeAsString(
          jsonEncode({
            'spans': [
              {'start': 0, 'end': 25000, 'kind': 'speech'},
            ],
          }),
        );
        await File('${folder.path}/state.json').writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
        );
        library = _TestQuickRecordingLibrary(root);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });

      final voiceConfig = VoiceProviderConfig(
        id: 'cloud-1',
        name: 'Cloud ASR',
        protocol: VoiceProtocol.openAi,
        baseUrl: 'https://api.example.com/v1',
        asrModel: 'whisper-1',
        ttsModel: '',
        voice: '',
      );
      final store = _FakeChatStore()
        ..voiceList.add(voiceConfig)
        ..values[RecordingSettings.cloudKey] = 'cloud-1';
      final settings = RecordingSettings(store);

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingsScreen(
            summaryAccess: () async => true,
            library: library,
            recordingSettings: settings,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('2.0 KB'), findsNothing);
      expect(find.text(T('i18n.quick_default_asr')), findsNothing);
      expect(find.byIcon(CupertinoIcons.mic_fill), findsOneWidget);
      expect(find.byType(CupertinoSearchTextField), findsNothing);
      await _openDetailMenu(tester);
      await tester.tap(find.text(T('i18n.rec_find')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(CupertinoSearchTextField), 'no-such-recording');
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.rec_none')), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoSearchTextField), findsNothing);
      final more = find.byTooltip(T('i18n.quick_more_actions'));
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_recording_settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_default_asr')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(
        CupertinoActionSheetAction,
        F('i18n.quick_asr_local_option', ['Qwen']),
      ));
      await tester.pumpAndSettle();
      expect(settings.asrDefaults().then((items) => items.last.model), completion(RecordingTextVersion.qwen));
      expect(library.byId(_id)?.preferredAsr, RecordingTextVersion.local);

      expect(find.text('Qwen'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.watch_outlined));
      await tester.pumpAndSettle();

      expect(find.textContaining('跳过静音'), findsNothing);
      await tester.tap(find.byIcon(CupertinoIcons.chevron_up));
      await tester.pumpAndSettle();
      expect(find.textContaining('跳过静音'), findsOneWidget);
      await tester.tap(find.byTooltip(T('i18n.rec_collapse_player')));
      await tester.pumpAndSettle();
      expect(find.textContaining('跳过静音'), findsNothing);
      await _selectRecordingAsr(tester, 'Cloud ASR · whisper-1', cloud: true);
      await _openDetailMenu(tester);
      expect(find.text('文字校正'), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      // Missing key stops before upload and shows guidance.
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      expect(find.text('前往录音设置'), findsOneWidget);

      // Verify delete original audio dialog displays freed size.
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis_circle));
      await tester.pumpAndSettle();
      expect(find.text('删除整条录音'), findsOneWidget);
      await tester.tap(find.text('仅删除音频'));
      await tester.pumpAndSettle();
      expect(find.textContaining('2.0 KB'), findsWidgets);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Verify navigating back and opening Recording Settings works.
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_recording_settings')));
      await tester.pumpAndSettle();
      expect(find.text('AI 总结模型'), findsOneWidget);
      expect(find.text('文字校正模型'), findsOneWidget);
      expect(find.text(T('i18n.voice_services')), findsOneWidget);
    },
  );

  test('cloud re-transcription marks the failed clip and stops the batch', () async {
    final failed = <int>[];
    final loaded = <int>[];
    await expectLater(
      cloudTranscribeQuickRecording(
        parts: [
          for (var index = 0; index < 2; index++)
            QuickRecordingPart(
              index: index,
              offsetMs: index * 25000,
              durationMs: 25000,
              path: '/part-$index.m4a',
              transcript: null,
              audioBytes: 1,
            ),
        ],
        voice: VoiceProviderConfig(
          id: 'test',
          name: 'Test ASR',
          protocol: VoiceProtocol.openAi,
          baseUrl: 'https://api.example.com/v1',
          asrModel: 'whisper-1',
          ttsModel: '',
          voice: '',
        ),
        apiKey: 'fake',
        loadPcm: (index) async {
          loaded.add(index);
          return Uint8List(3200);
        },
        canceled: () => false,
        clientChanged: (_) {},
        onProgress: (_, _) {},
        save: (_) async => fail('no failed transcript should be saved'),
        saveFailure: (index) async => failed.add(index),
        clientFactory: (config, key) => VoiceClient(
          config,
          key,
          client: MockClient((_) async => http.Response('unavailable', 503)),
        ),
      ),
      throwsA(isA<VoiceException>()),
    );
    expect(loaded, [0]);
    expect(failed, [0]);
  });

  testWidgets(
    'Confirmed cloud and local transcription survive closing and reopening the detail route',
    timeout: const Timeout(Duration(seconds: 15)),
    (tester) async {
      late Directory root;
      late QuickRecordingLibrary library;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-cloud-gate-');
        final folder = await Directory('${root.path}/$_id').create();
        for (var index = 0; index < 3; index++) {
          final kind = index == 1 ? 'silence' : 'speech';
          await File('${folder.path}/part-$index.m4a').writeAsBytes([1]);
          await File('${folder.path}/part-$index.json').writeAsString(
            jsonEncode({
              'id': _id,
              'index': index,
              'createdAt': _start,
              'startedAt': _start + 25000 * index,
              'durationMs': 25000,
            }),
          );
          if (index != 0) {
            await File('${folder.path}/text-$index.txt')
                .writeAsString(index == 1 ? '' : '本地转写');
          }
          await File('${folder.path}/activity-$index.json').writeAsString(
            jsonEncode({
              'spans': [
                {'start': 0, 'end': 25000, 'kind': kind},
              ],
            }),
          );
        }
        await File('${folder.path}/state.json').writeAsString(
          jsonEncode({
            'createdAt': _start,
            'phase': 'finished',
            'partCount': 3,
          }),
        );
        library = _TestQuickRecordingLibrary(root)..setAutoSpeakers(false);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });

      final voiceConfig = VoiceProviderConfig(
        id: 'cloud-1',
        name: 'Cloud ASR',
        protocol: VoiceProtocol.openAi,
        baseUrl: 'https://api.example.com/v1',
        asrModel: 'whisper-1',
        ttsModel: '',
        voice: '',
      );
      final store = _FakeChatStore()
        ..voiceList.add(voiceConfig)
        ..voiceKeys['cloud-1'] = 'fake-api-key'
        ..values[RecordingSettings.cloudKey] = 'cloud-1';
      final settings = RecordingSettings(store);

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final loaded = <int>[];
      final localResult = Completer<Map<String, Object?>?>();
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'pcm') {
          loaded.add((call.arguments as Map)['index'] as int);
          return Uint8List(3200);
        }
        if (call.method == 'analyze') return localResult.future;
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          QuickRecordingLibrary.channel,
          null,
        ),
      );

      var uploads = 0;
      final cloudResponse = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(child: child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => QuickRecordingDetailScreen(
                      id: _id,
                      library: library,
                      summaryAccess: () async => true,
                      recordingSettings: settings,
                      cloudClientFactory: (cfg, key) => VoiceClient(
                        cfg,
                        key,
                        client: MockClient((_) async {
                          uploads++;
                          await cloudResponse.future;
                          return http.Response.bytes(
                            utf8.encode(jsonEncode({'text': '云端新结果'})),
                            200,
                            headers: {'content-type': 'application/json; charset=utf-8'},
                          );
                        }),
                      ),
                    ),
                  ),
                ),
                child: const Text('Open recording'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open recording'));
      await tester.pumpAndSettle();

      await _selectRecordingAsr(tester, 'Cloud ASR · whisper-1', cloud: true);
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('云端大模型重新转写').last);
      await tester.pumpAndSettle();

      // Explicit token/cost warning dialog must appear before any upload!
      expect(find.text('确认上传原音到云端？'), findsOneWidget);
      expect(find.textContaining('Token'), findsOneWidget);
      expect(find.textContaining('0:00 – 0:25\n0:50 – 1:15'), findsOneWidget);
      expect(uploads, 0);

      // Canceling does not upload.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(uploads, 0);

      // Confirming uploads and switches to cloud transcript view.
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      final sliders = find.descendant(
        of: find.byType(CupertinoAlertDialog),
        matching: find.byType(CupertinoSlider),
      );
      expect(sliders, findsNWidgets(2));
      final start = tester.widget<CupertinoSlider>(sliders.first);
      expect(start.divisions, 2);
      start.onChanged!(1);
      await tester.pumpAndSettle();
      await tester.tap(find.text('云端大模型重新转写').last);
      await tester.pumpAndSettle();
      final confirmation = find.byType(CupertinoAlertDialog);
      expect(
        find.descendant(of: confirmation, matching: find.textContaining('0:50 – 1:15')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: confirmation, matching: find.textContaining('0:00 – 0:25')),
        findsNothing,
      );
      await tester.tap(find.text('确认上传转写'));
      library.retry(_id);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('正在处理 2 项任务 · #1'), findsOneWidget);
      await tester.tap(find.text('正在处理 2 项任务 · #1'));
      await tester.pump();
      expect(find.text('#1 · 本机转写 · SenseVoiceSmall'), findsOneWidget);
      expect(find.text('#1 · Cloud ASR · whisper-1 转写'), findsOneWidget);
      expect(find.text('2/3 段'), findsOneWidget);
      expect(find.text('0/1 段'), findsNWidgets(2));
      expect(find.byType(LinearProgressIndicator), findsNWidgets(2));

      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingDetailScreen), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNWidgets(2));

      await tester.tap(find.text('Open recording'));
      await tester.pumpAndSettle();
      await _chooseSection(tester, 'i18n.quick_tab_asr_operations');
      await tester.pumpAndSettle();
      expect(find.widgetWithText(CupertinoButton, T('i18n.cancel')), findsWidgets);
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();

      cloudResponse.complete();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();

      expect(uploads, 1);
      expect(loaded, [2]);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('#1 · 本机转写 · SenseVoiceSmall'), findsOneWidget);
      expect(find.byType(QuickRecordingDetailScreen), findsNothing);
      await tester.tap(find.text('Open recording'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('云端新结果'),
        150,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ).first,
      );
      expect(find.text('云端新结果'), findsOneWidget);
      localResult.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text(T('i18n.quick_recording_retry_transcript')), findsNothing);
      expect(formatRecordingBytes(1024), '1.0 KB');
    },
  );

  testWidgets('shows one recovery action and a readable empty transcript', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final messenger = tester.binding.defaultBinaryMessenger;
    var attemptedClips = 0;
    messenger.setMockMethodCallHandler(
      QuickRecordingLibrary.channel,
      (call) async {
        if (call.method == 'analyze') attemptedClips++;
        return null;
      },
    );
    messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
      if (call.method == 'offlineModelStatuses') {
        return {'sensevoice': {'installed': true, 'bytes': 1000}};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
      messenger.setMockMethodCallHandler(SystemVoice.channel, null);
    });

    final library = QuickRecordingLibrary()
      ..loading = false
      ..setAutoSpeakers(false)
      ..recordings = [
        QuickRecording(
          id: _id,
          createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
          phase: QuickRecordingPhase.finished,
          expectedCount: 131,
          number: 19,
          parts: [
            for (var index = 0; index < 131; index++)
              QuickRecordingPart(
                index: index,
                offsetMs: index * 25000,
                durationMs: 25000,
                path: '/tmp/clip-$index.m4a',
                transcript: null,
                audioBytes: 1024,
              ),
          ],
        ),
      ];
    addTearDown(library.dispose);
    library.retry(_id);
    await tester.pumpWidget(
      MaterialApp(
        home: QuickRecordingDetailScreen(
          id: _id,
          library: library,
          summaryAccess: () async => true,
          recordingSettings: RecordingSettings(_FakeChatStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(attemptedClips, 131);
    expect(find.text(T('i18n.quick_recording_retry_transcript')), findsOneWidget);
    expect(find.text(T('i18n.quick_retry_asr')), findsOneWidget);
    expect(find.text('0/131 段'), findsOneWidget);
    expect(find.text(T('i18n.quick_start_asr')), findsNothing);
    expect(find.text(T('i18n.quick_correct_text')), findsNothing);

    await _chooseSection(tester, 'i18n.quick_read_short');
    await tester.pumpAndSettle();
    expect(find.text(T('i18n.quick_full_text_empty')), findsOneWidget);
    expect(find.text(T('i18n.quick_recording_pending')), findsNothing);
    expect(find.text('SenseVoiceSmall'), findsNothing);
    expect(find.byType(CupertinoSlider), findsNothing);
    await tester.tap(find.text(T('i18n.quick_go_to_asr')));
    await tester.pumpAndSettle();
    expect(find.text(T('i18n.quick_retry_asr')), findsOneWidget);
    await tester.tap(find.text(T('i18n.quick_retry_asr')));
    await tester.pumpAndSettle();
    expect(attemptedClips, 262);
  });

  testWidgets('filters daily totals and compares independently visible versions', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final doubao = RecordingTextVersion.cloudModel(providerId: 'doubao', model: 'asr', label: '豆包');
    final cloud = RecordingTextVersion.cloudModel(providerId: 'cloud-b', model: 'asr', label: '云端 B');
    QuickRecording recording(String id, int number, int day, int hour, int duration) => QuickRecording(
      id: id,
      createdAt: DateTime(2026, 12, day, hour),
      number: number,
      phase: QuickRecordingPhase.finished,
      expectedCount: 1,
      parts: [
        QuickRecordingPart(
          index: 0,
          offsetMs: 0,
          durationMs: duration,
          path: '/part-0.m4a',
          transcript: '原始内容',
          corrected: '校验内容',
          cloudFailed: true,
          cloudEditions: {
            doubao: (text: '豆包字稿', failed: false),
            cloud: (text: '云端 B 字稿', failed: false),
          },
          audioBytes: 1,
        ),
      ],
    );
    final library = QuickRecordingLibrary()
      ..loading = false
      ..recordings = [
        recording('today-2', 12, 8, 12, 45000),
        recording('today-1', 10, 8, 9, 35000),
        recording('yesterday', 9, 7, 9, 25000),
      ];
    addTearDown(library.dispose);
    final store = _FakeChatStore();
    await tester.pumpWidget(MaterialApp(
      home: QuickRecordingsScreen(
        library: library,
        recordingSettings: RecordingSettings(store),
        summaryAccess: () async => true,
      ),
    ));
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);
    expect(find.textContaining('1 次 · 共 0:25'), findsOneWidget);
    expect(find.text('原始内容'), findsNWidgets(3));
    final more = find.byTooltip(T('i18n.quick_more_actions'));
    Future<void> openDatePicker() async {
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_filter_date')));
      await tester.pumpAndSettle();
    }

    expect(find.text('筛选日期'), findsNothing);
    await openDatePicker();
    final picker = find.byType(CupertinoDatePicker);
    expect(picker, findsOneWidget);
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);

    await openDatePicker();
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsNothing);
    expect(find.textContaining('1 次 · 共 0:25'), findsOneWidget);

    expect(find.byIcon(CupertinoIcons.ellipsis_circle_fill), findsOneWidget);
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text(T('i18n.quick_all_dates')));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);
    await openDatePicker();
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.watch_outlined));
    await tester.pumpAndSettle();
    expect(find.textContaining('#9 · 已结束'), findsOneWidget);
    expect(find.text('校验内容'), findsOneWidget);
    expect(find.text('原始内容'), findsNothing);
    expect(find.text('文字校验'), findsNothing);
    await _openVersions(tester);
    await tester.tap(find.text(T('i18n.quick_compare_versions')));
    await tester.pumpAndSettle();
    expect(find.text('原始内容'), findsOneWidget);
    expect(find.text('校验内容'), findsOneWidget);
    expect(find.text('云端转写失败'), findsOneWidget);
    expect(find.text('豆包字稿'), findsOneWidget);
    expect(find.text('云端 B 字稿'), findsOneWidget);
    final original = tester.widget<DecoratedBox>(find.byKey(
      const ValueKey((0, RecordingTextVersion.local)),
    ));
    final corrected = tester.widget<DecoratedBox>(find.byKey(
      const ValueKey((0, RecordingTextVersion.corrected)),
    ));
    expect(corrected.decoration, isNot(original.decoration));
    await _openVersions(tester);
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, '云端转写'));
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, T('i18n.confirm')));
    await tester.pumpAndSettle();
    expect(find.text('云端转写失败'), findsNothing);
    expect(await RecordingSettings(store).visibleTranscriptVersions(), {
      RecordingTextVersion.local,
      RecordingTextVersion.qwen,
      RecordingTextVersion.corrected,
    });
    await _openVersions(tester);
    await tester.tap(find.text(T('i18n.quick_exit_comparison')));
    await tester.pumpAndSettle();
    expect(find.text('原始内容'), findsNothing);
    expect(find.text('校验内容'), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.doc_on_doc), findsNothing);
    expect(find.byType(QuickRecordingTranscript), findsOneWidget);
    await _openVersions(tester);
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'SenseVoiceSmall'));
    await tester.pumpAndSettle();
    expect(find.text('原始内容'), findsOneWidget);
    expect(find.text('校验内容'), findsNothing);
  });

  testWidgets('resuming after a paused cross-clip seek loads the new file', (
    tester,
  ) async {
    final library = QuickRecordingLibrary()
      ..recordings = [
        QuickRecording(
          id: _id,
          createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
          phase: QuickRecordingPhase.finished,
          expectedCount: 2,
          parts: [
            for (var index = 0; index < 2; index++)
              QuickRecordingPart(
                index: index,
                offsetMs: index * 25000,
                durationMs: 25000,
                path: '/part-$index.m4a',
                transcript: 'clip $index',
                audioBytes: 1,
              ),
          ],
        ),
      ];
    addTearDown(library.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    final waveformRequests = <int>[];
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (call) async {
      if (call.method != 'waveform') return null;
      final index = (call.arguments as Map)['index'] as int;
      waveformRequests.add(index);
      return Uint8List.fromList(index == 0 ? [0, 255] : [96, 0]);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null));
    const player = MethodChannel('xyz.luan/audioplayers');
    const global = MethodChannel('xyz.luan/audioplayers.global');
    const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
    late MethodChannel playerEvents;
    final sources = <String>[];
    final seeks = <int>[];
    messenger.setMockMethodCallHandler(global, (_) async => null);
    messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
    messenger.setMockMethodCallHandler(player, (call) async {
      final args = call.arguments as Map;
      Future<void> sendEvent(String event, [Object? value]) =>
          messenger.handlePlatformMessage(
            playerEvents.name,
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': event,
              'value': value,
            }),
            null,
          );
      switch (call.method) {
        case 'create':
          playerEvents = MethodChannel(
            'xyz.luan/audioplayers/events/${args['playerId']}',
          );
          messenger.setMockMethodCallHandler(playerEvents, (_) async => null);
        case 'setSourceUrl':
          sources.add(args['url'] as String);
          await sendEvent('audio.onPrepared', true);
        case 'seek':
          seeks.add(args['position'] as int);
          await sendEvent('audio.onSeekComplete');
      }
      return null;
    });

    await tester.pumpWidget(
      MaterialApp(
        home: QuickRecordingDetailScreen(
          id: _id,
          library: library,
          summaryAccess: () async => true,
          recordingSettings: RecordingSettings(_FakeChatStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(waveformRequests, isEmpty);
    await tester.tap(find.byIcon(CupertinoIcons.chevron_up));
    await tester.pumpAndSettle();
    expect(waveformRequests, [0, 1]);
    final waveform = find.byType(QuickRecordingWaveform);
    expect(waveform, paints..rrect(color: IosColors.secondary.withValues(alpha: .5)));
    await tester.tap(find.byIcon(CupertinoIcons.play_circle_fill));
    await tester.pump();
    await tester.pump();
    expect(sources, ['/part-0.m4a']);
    await tester.tap(find.byIcon(CupertinoIcons.pause_circle_fill));
    await tester.pumpAndSettle();

    final slider = tester.widget<CupertinoSlider>(find.byType(CupertinoSlider));
    slider.onChangeStart!(0);
    slider.onChanged!(30000);
    slider.onChangeEnd!(30000);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(CupertinoIcons.play_circle_fill));
    await tester.pump();
    await tester.pump();
    expect(sources, ['/part-0.m4a', '/part-1.m4a']);
    expect(seeks, [5000]);
    expect(waveform, paints..rrect(color: IosColors.blue));
    expect(waveformRequests, [0, 1]);

    await tester.tap(find.byIcon(CupertinoIcons.pause_circle_fill));
    await tester.pumpAndSettle();

    final track = tester.getRect(find.byType(CupertinoSlider));
    await tester.tapAt(Offset(
      track.left + 22 + (track.width - 44) * .1,
      track.center.dy,
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(CupertinoIcons.play_circle_fill));
    await tester.pump();
    await tester.pump();
    expect(sources, ['/part-0.m4a', '/part-1.m4a', '/part-0.m4a']);
    expect(seeks, [5000, 5000]);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    for (final channel in [player, global, globalEvents, playerEvents]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  testWidgets(
    'Speaker recognition can be started from more and appears in the full transcript',
    (tester) async {
      late Directory root;
      late QuickRecordingLibrary library;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-speaker-ui-');
        final folder = await Directory('${root.path}/$_id').create();
        await File('${folder.path}/part-0.m4a').writeAsBytes([1, 2, 3, 4]);
        await File('${folder.path}/part-0.json').writeAsString(
          jsonEncode({
            'id': _id,
            'index': 0,
            'createdAt': _start,
            'startedAt': _start,
            'durationMs': 25000,
          }),
        );
        await File('${folder.path}/text-0.txt').writeAsString('普通全文内容');
        await File('${folder.path}/activity-0.json').writeAsString(
          jsonEncode({
            'spans': [
              {'start': 0, 'end': 25000, 'kind': 'speech'},
            ],
          }),
        );
        await File('${folder.path}/state.json').writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
        );
        library = _TestQuickRecordingLibrary(root);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });

      final messenger = tester.binding.defaultBinaryMessenger;
      var speakersInstalled = false;
      var senseVoiceInstalled = false;
      final voiceCalls = <String>[];
      var diarizeCalls = 0;
      var segmentCalls = 0;
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        voiceCalls.add(call.method);
        if (call.method == 'offlineModelStatuses') {
          return {
            'sensevoice': {
              'installed': senseVoiceInstalled,
              'bytes': senseVoiceInstalled ? 228 * 1024 * 1024 : 0,
              'partialBytes': 0,
            },
            'qwen': {'installed': false, 'bytes': 0, 'partialBytes': 0},
            'speakers': {
              'installed': speakersInstalled,
              'bytes': speakersInstalled ? 34 * 1024 * 1024 : 0,
              'partialBytes': 0,
            },
          };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'diarizeSpeakers') {
          diarizeCalls++;
          return [
            {
              'part': 0,
              'start': 0,
              'end': 10000,
              'globalStart': 0,
              'speakers': [1, 2],
            },
            {
              'part': 0,
              'start': 12000,
              'end': 24000,
              'globalStart': 65000,
              'speakers': [1],
            },
          ];
        }
        if (call.method == 'transcribeSegments') {
          segmentCalls++;
          return [
            {
              'start': 0,
              'speakers': [1, 2],
              'text': '一起讨论方案',
            },
            {
              'start': 65000,
              'speakers': [1],
              'text': '由我来跟进',
            },
          ];
        }
        return null;
      });
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(SystemVoice.channel, null);
        messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            recordingSettings: RecordingSettings(_FakeChatStore()),
            summaryAccess: () async => true,
          ),
        ),
      );
      await _chooseSection(tester, 'i18n.quick_tab_asr_operations');
      await tester.pumpAndSettle();
      await _openDetailMenu(tester);
      expect(find.text(T('i18n.quick_speakers_identify')), findsNothing);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            recordingSettings: RecordingSettings(_FakeChatStore()),
            summaryAccess: () async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openDetailMenu(tester);
      expect(find.text(T('i18n.quick_speakers_identify')), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            recordingSettings: RecordingSettings(_FakeChatStore()),
            summaryAccess: () async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openDetailMenu(tester);
      expect(find.text(T('i18n.quick_speakers_identify')), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            recordingSettings: RecordingSettings(_FakeChatStore()),
            summaryAccess: () async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openDetailMenu(tester);
      expect(find.text(T('i18n.quick_speakers_identify')), findsOneWidget);

      await tester.tap(find.text(T('i18n.quick_speakers_identify')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.offline_model_required_title')), findsOneWidget);
      expect(find.text(T('i18n.offline_model_go_voice_settings')), findsOneWidget);
      expect(diarizeCalls, 0);
      expect(voiceCalls, isNot(contains('prepareSpeakerModels')));
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      speakersInstalled = true;
      senseVoiceInstalled = true;
      await _openDetailMenu(tester);
      await tester.tap(find.text(T('i18n.quick_speakers_identify')));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        if (library.byId(_id)?.hasLocalSpeakers == true &&
            library.diarizingId == null &&
            library.speakerTranscribing == null) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(diarizeCalls, 1);
      expect(segmentCalls, 1);
      expect(find.text(T('i18n.quick_speakers_identify')), findsNothing);
      await _chooseSection(tester, 'i18n.quick_read_short');
      await tester.pumpAndSettle();
      final richText = tester.widget<SelectableText>(find.byType(SelectableText));
      final plain = richText.textSpan!.toPlainText();
      expect(plain, '说话人 1 / 说话人 2\n一起讨论方案\n\n说话人 1\n由我来跟进');
      expect(find.byIcon(CupertinoIcons.doc_on_doc), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  test('transcribeLocalQuickRecording skips silence, saves incrementally, and honors cancel', () async {
    final parts = [
      const QuickRecordingPart(
        index: 0,
        offsetMs: 0,
        durationMs: 25000,
        path: '/tmp/0.m4a',
        transcript: '',
        audioBytes: 512,
        activity: [RecordingActivity(0, 25000, 'silence')],
      ),
      const QuickRecordingPart(
        index: 1,
        offsetMs: 25000,
        durationMs: 25000,
        path: '/tmp/1.m4a',
        transcript: '旧结果',
        audioBytes: 1024,
        activity: [RecordingActivity(0, 25000, 'speech')],
      ),
    ];
    final called = <int>[];
    final saved = <int, String>{};
    final progress = <(int, int)>[];

    await transcribeLocalQuickRecording(
      parts: parts,
      transcribe: (index) async {
        called.add(index);
        return '  Qwen 转写结果  ';
      },
      canceled: () => false,
      onProgress: (done, total) => progress.add((done, total)),
      save: (batch) async => saved.addAll(batch),
    );

    expect(called, [1]);
    expect(saved, {1: 'Qwen 转写结果'});
    expect(progress, [(0, 1), (1, 1)]);
  });

  testWidgets(
    'QuickRecordingDetailScreen adds Qwen offline transcription and side-by-side comparison on iOS',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      late Directory root;
      late _TestQuickRecordingLibrary library;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-qwen-detail-');
        final folder = await Directory('${root.path}/$_id').create();
        await File('${folder.path}/part-0.m4a').writeAsBytes([1, 2, 3]);
        await File('${folder.path}/part-0.json').writeAsString(
          jsonEncode({
            'id': _id,
            'index': 0,
            'createdAt': _start,
            'startedAt': _start,
            'durationMs': 25000,
          }),
        );
        await File('${folder.path}/text-0.txt').writeAsString('SenseVoice 结果');
        await File('${folder.path}/activity-0.json').writeAsString(
          jsonEncode({
            'spans': [
              {'start': 0, 'end': 25000, 'kind': 'speech'},
            ],
          }),
        );
        await File('${folder.path}/state.json').writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'recording', 'partCount': 1}),
        );
        library = _TestQuickRecordingLibrary(root);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });

      final messenger = tester.binding.defaultBinaryMessenger;
      var qwenInstalled = false;
      final voiceCalls = <String>[];
      final recCalls = <MethodCall>[];
      installEmptyDatabaseStub();
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        voiceCalls.add(call.method);
        if (call.method == 'isQwenInstalled') return qwenInstalled;
        if (call.method == 'offlineModelStatuses') {
          return {
            'qwen': {
              'installed': qwenInstalled,
              'bytes': qwenInstalled ? 1024 * 1024 * 1024 : 0,
              'partialBytes': 0,
            },
            'speakers': {'installed': false, 'bytes': 0, 'partialBytes': 0},
          };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'waveform') return null;
        recCalls.add(call);
        if (call.method == 'transcribe') return 'Qwen 离线对比文本';
        return null;
      });
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(SystemVoice.channel, null);
        messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(T('i18n.quick_compare_versions')), findsNothing);
      await _selectRecordingAsr(tester, 'Qwen');
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.offline_model_required_title')), findsOneWidget);
      await tester.tap(find.text(T('i18n.offline_model_go_voice_settings')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.offline_speech_models')), findsOneWidget);
      expect(voiceCalls, isNot(contains('prepareQwen')));

      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();

      qwenInstalled = true;
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_start_asr')).last);
      await tester.pumpAndSettle();

      expect(voiceCalls, contains('isQwenInstalled'));
      expect(voiceCalls, isNot(contains('prepareQwen')));
      expect(recCalls.single.method, 'transcribe');
      expect(recCalls.single.arguments, {
        'id': _id,
        'index': 0,
        'model': 'qwen3-asr-0.6b',
      });
      expect(find.text('Qwen 离线对比文本'), findsOneWidget);
      expect(find.text('Qwen 转写'), findsOneWidget);
      await tester.binding.setSurfaceSize(const Size(320, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingTranscript), findsOneWidget);
      expect(find.text(T('i18n.quick_tab_asr_operations')), findsNothing);
      expect(find.text(T('i18n.quick_read_short')), findsNothing);
      expect(find.text(T('i18n.rec_summary')), findsNothing);
      await _openVersions(tester);
      await tester.tap(find.text(T('i18n.quick_compare_versions')));
      await tester.pumpAndSettle();
      final timelineScrollable = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.text('SenseVoice 结果'),
        200,
        scrollable: timelineScrollable,
      );
      expect(find.text('SenseVoice 结果'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Qwen 离线对比文本'),
        200,
        scrollable: timelineScrollable,
      );
      expect(find.text('Qwen 离线对比文本'), findsOneWidget);

      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'QuickRecordingDetailScreen shows synced duration and 25s sync hint while recording',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      late Directory root;
      late _TestQuickRecordingLibrary library;
      late File stateFile;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-active-hint-');
        final folder = await Directory('${root.path}/$_id').create();
        await File('${folder.path}/part-0.m4a').writeAsBytes([1, 2, 3]);
        await File('${folder.path}/part-0.json').writeAsString(
          jsonEncode({
            'id': _id,
            'index': 0,
            'createdAt': _start,
            'startedAt': _start,
            'durationMs': 25000,
          }),
        );
        await File('${folder.path}/text-0.txt').writeAsString('片段一');
        stateFile = File('${folder.path}/state.json');
        await stateFile.writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'recording', 'partCount': 1}),
        );
        library = _TestQuickRecordingLibrary(root);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('正在录音 · 已同步 0:25'), findsOneWidget);
      expect(
        find.text('手表每 25 秒自动同步一段并离线转写，页面会自动刷新。'),
        findsOneWidget,
      );

      await tester.runAsync(() async {
        await stateFile.writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
        );
        await library.refresh();
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('已结束 · 0:25'), findsOneWidget);
      expect(
        find.text('手表每 25 秒自动同步一段并离线转写，页面会自动刷新。'),
        findsNothing,
      );
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'QuickRecordingDetailScreen renders inline speaker turns and reuses speaker segments for Qwen',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      late Directory root;
      late QuickRecordingLibrary library;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('qr-speaker-detail-');
        final folder = await Directory('${root.path}/$_id').create();
        await File('${folder.path}/part-0.m4a').writeAsBytes([1, 2, 3]);
        await File('${folder.path}/part-0.json').writeAsString(
          jsonEncode({
            'id': _id,
            'index': 0,
            'createdAt': _start,
            'startedAt': _start,
            'durationMs': 25000,
          }),
        );
        await File('${folder.path}/text-0.txt').writeAsString('原始文字');
        await File('${folder.path}/activity-0.json').writeAsString(
          jsonEncode({
            'spans': [
              {'start': 0, 'end': 25000, 'kind': 'speech'},
            ],
          }),
        );
        await File('${folder.path}/speaker-segments.json').writeAsString(
          jsonEncode({
            'version': 1,
            'segments': [
              {
                'part': 0,
                'start': 0,
                'end': 12000,
                'globalStart': 0,
                'speakers': [1],
              },
              {
                'part': 0,
                'start': 12500,
                'end': 24000,
                'globalStart': 12500,
                'speakers': [2],
              },
            ],
          }),
        );
        await File('${folder.path}/local-speakers-0.json').writeAsString(
          jsonEncode({
            'turns': [
              {
                'start': 0,
                'speakers': [1],
                'text': '你好，开始讨论。',
              },
              {
                'start': 12500,
                'speakers': [2],
                'text': '好的，我看一下。',
              },
            ],
          }),
        );
        await File('${folder.path}/state.json').writeAsString(
          jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
        );
        library = QuickRecordingLibrary(root);
        await library.refresh();
      });
      addTearDown(() async {
        library.dispose();
        await root.delete(recursive: true);
      });

      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        if (call.method == 'isQwenInstalled') return true;
        return null;
      });
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'waveform') return null;
        calls.add(call);
        if (call.method == 'transcribeSegments') {
          return [
            {
              'start': 0,
              'speakers': [1],
              'text': 'Qwen 第一句',
            },
            {
              'start': 12500,
              'speakers': [2],
              'text': 'Qwen 第二句',
            },
          ];
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemVoice.channel, null);
        messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('说话人 1\n你好，开始讨论。\n\n说话人 2\n好的，我看一下。'),
        findsOneWidget,
      );

      await _selectRecordingAsr(tester, 'Qwen');
      await tester.tap(find.text(T('i18n.quick_start_asr')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.quick_start_asr')).last);
      await tester.pump();
      for (var i = 0; i < 120; i++) {
        if (library.byId(_id)?.hasQwenSpeakers == true &&
            find.byType(CupertinoActivityIndicator).evaluate().isEmpty) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(calls.single.method, 'transcribeSegments');
      expect((calls.single.arguments as Map)['model'], 'qwen3-asr-0.6b');
      expect(
        find.text('说话人 1\nQwen 第一句\n\n说话人 2\nQwen 第二句'),
        findsOneWidget,
      );
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'QuickRecordingSettingsScreen toggles and persists auto speaker identification on iOS',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final store = _FakeChatStore();
      final settings = RecordingSettings(store);

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingSettingsScreen(settings: settings),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('自动识别说话人'), findsOneWidget);
      final toggle = find.byType(CupertinoSwitch);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(await settings.autoIdentifySpeakers(), isFalse);
      expect(tester.widget<CupertinoSwitch>(toggle).value, isFalse);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'a Qwen-only transcript is eligible for summary and named in confirmation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _FakeChatStore()
        ..providerList.add(
          const ProviderConfig(
            id: 1,
            name: 'Test provider',
            baseUrl: 'https://example.invalid/v1',
            model: 'summary-model',
            protocol: ApiProtocol.openAi,
          ),
        )
        ..providerKeys[1] = 'test';
      final library = QuickRecordingLibrary()
        ..loading = false
        ..recordings = [
          QuickRecording(
            id: _id,
            createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
            phase: QuickRecordingPhase.finished,
            expectedCount: 1,
            parts: const [
              QuickRecordingPart(
                index: 0,
                offsetMs: 0,
                durationMs: 1000,
                path: '/tmp/speech.m4a',
                transcript: null,
                qwen: 'Qwen 正文',
              ),
            ],
          ),
        ];
      addTearDown(library.dispose);
      var accessChecks = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.5),
            ),
            child: child!,
          ),
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            recordingSettings: RecordingSettings(store),
            summaryAccess: () async {
              accessChecks++;
              return false;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Qwen 正文'), findsOneWidget);
      await _openSummary(tester);
      final generate = find.text(T('i18n.quick_recording_generate_summary'));
      await tester.tap(generate);
      await tester.pumpAndSettle();
      final dialog = find.byType(CupertinoAlertDialog);
      expect(find.textContaining('使用「Qwen 转写」'), findsOneWidget);
      expect(
        find.textContaining('Test provider · summary-model'),
        findsOneWidget,
      );
      await tester.tap(find.descendant(of: dialog, matching: generate));
      await tester.pumpAndSettle();
      expect(accessChecks, 1);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'shows a continuous transcript and an expandable summary, and handles silence',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final silenceLibrary = QuickRecordingLibrary()
        ..loading = false
        ..recordings = [
          QuickRecording(
            id: _id,
            createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
            phase: QuickRecordingPhase.finished,
            expectedCount: 1,
            parts: [
              QuickRecordingPart(
                index: 0,
                offsetMs: 0,
                durationMs: 1000,
                path: '/tmp/silence.m4a',
                transcript: '',
                audioBytes: 1024,
              ),
            ],
          ),
        ];

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: silenceLibrary,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _chooseSection(tester, 'i18n.quick_read_short');
      await tester.pumpAndSettle();
      // Silence-only recording must not show ungenerated Qwen/Corrected versions.
      expect(find.text('Qwen 转写'), findsNothing);
      expect(find.text('文字校正'), findsNothing);
      expect(find.text(T('i18n.quick_compare_versions')), findsNothing);
      expect(find.text(T('i18n.quick_recording_no_speech')), findsOneWidget);

      await _openDetailMenu(tester);
      for (final key in ['i18n.quick_copy_full_text', 'i18n.quick_copy_ai_summary']) {
        final action = tester.widget<CupertinoButton>(
          find.widgetWithText(CupertinoButton, T(key)),
        );
        expect(action.onPressed, isNull);
      }
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();

      await _openSummary(tester);
      expect(find.text(T('i18n.quick_summary_no_text')), findsOneWidget);

      // The reader only displays transcript text, in chronological order.
      final summaryLibrary = QuickRecordingLibrary()
        ..loading = false
        ..recordings = [
          QuickRecording(
            id: _id,
            createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
            phase: QuickRecordingPhase.finished,
            expectedCount: 4,
            summary: const QuickRecordingSummary(
              '这是总结正文',
              'gpt-4o',
              0,
              25000,
            ),
            parts: [
              QuickRecordingPart(
                index: 0,
                offsetMs: 0,
                durationMs: 25000,
                path: '/tmp/speech.m4a',
                transcript: '这是转写正文。',
                audioBytes: 2048,
              ),
              const QuickRecordingPart(
                index: 1,
                offsetMs: 25000,
                durationMs: 25000,
                path: '/tmp/quiet.m4a',
                transcript: '',
                activity: [RecordingActivity(0, 25000, 'silence')],
                audioBytes: 2048,
              ),
              const QuickRecordingPart(
                index: 2,
                offsetMs: 50000,
                durationMs: 25000,
                path: '/tmp/continued.m4a',
                transcript: '这是后续内容。',
                audioBytes: 2048,
              ),
              const QuickRecordingPart(
                index: 3,
                offsetMs: 75000,
                durationMs: 25000,
                path: '/tmp/incomplete.m4a',
                transcript: null,
                audioBytes: 2048,
              ),
            ],
          ),
        ];

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            key: const ValueKey('summary-case'),
            id: _id,
            library: summaryLibrary,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('这是转写正文。\n\n这是后续内容。'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.text('0:00 – 0:25'), findsNothing);
      expect(find.byIcon(CupertinoIcons.doc_on_doc), findsNothing);
      expect(find.byType(CupertinoSlider), findsNothing);

      await tester.tap(find.text('已转写 2/3 段 · 查看分段'));
      await tester.pumpAndSettle();
      expect(find.text('0:00 – 0:25'), findsOneWidget);
      await tester.tap(find.text(T('i18n.quick_segment_transcription')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.rec_summary')), findsNothing);
      await _chooseSection(tester, 'i18n.quick_read_short');
      await tester.pumpAndSettle();

      await _openDetailMenu(tester);
      await tester.tap(find.text(T('i18n.quick_copy_full_text')));
      await tester.pumpAndSettle();
      expect(copied, '这是转写正文。\n\n这是后续内容。');

      await _openDetailMenu(tester);
      await tester.tap(find.text(T('i18n.quick_copy_ai_summary')));
      await tester.pumpAndSettle();
      expect(copied, '这是总结正文');

      await _openSummary(tester);
      expect(find.text('这是总结正文'), findsOneWidget);
      expect(find.text('复制'), findsOneWidget);
      await tester.tap(find.text(T('i18n.copy')));
      await tester.pumpAndSettle();
      expect(copied, '这是总结正文');

      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'segment transcription card ignores non-ASR active jobs like AI summary',
    (tester) async {
      final store = _FakeChatStore()
        ..providerList.add(
          const ProviderConfig(
            id: 1,
            name: 'LocalAI',
            baseUrl: 'https://api.example.com/v1',
            model: 'summary-model',
            protocol: ApiProtocol.openAi,
          ),
        )
        ..providerKeys[1] = 'test-key'
        ..chatSelection = const ChatSelection(1, 'summary-model');

      final root = Directory.systemTemp.createTempSync('qr_summary_isolation_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final library = QuickRecordingLibrary(root)
        ..recordings = [
          QuickRecording(
            id: _id,
            createdAt: DateTime.fromMillisecondsSinceEpoch(_start),
            phase: QuickRecordingPhase.finished,
            expectedCount: 1,
            parts: const [
              QuickRecordingPart(
                index: 0,
                offsetMs: 0,
                durationMs: 25000,
                path: '/tmp/clip-0.m4a',
                transcript: '这是需要总结的转写内容。',
                audioBytes: 512,
              ),
            ],
          ),
        ];
      addTearDown(library.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        QuickRecordingLibrary.channel,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          QuickRecordingLibrary.channel,
          null,
        ),
      );

      final clients = <_PendingSummaryHttpClient>[];
      await HttpOverrides.runZoned(() async {
        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => AppTaskHeader(child: child!),
            home: QuickRecordingDetailScreen(
              id: _id,
              library: library,
              summaryAccess: () async => true,
              recordingSettings: RecordingSettings(store),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _openSummary(tester);
        await tester.tap(find.text(T('i18n.quick_recording_generate_summary')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(
            CupertinoDialogAction,
            T('i18n.quick_recording_generate_summary'),
          ),
        );
        await tester.pump();
        await tester.pump();

        await tester.pump(const Duration(milliseconds: 400));
        await _chooseSection(tester, 'i18n.quick_tab_asr_operations');
        await tester.pump();
        await tester.pump(const Duration(milliseconds:400));
        final asrSection = find.ancestor(
          of: find.text(T('i18n.quick_segment_transcription')),
          matching: find.byType(IosSection),
        );
        expect(asrSection, findsOneWidget);
        expect(
          find.descendant(of: asrSection, matching: find.text(T('i18n.cancel'))),
          findsNothing,
        );
        expect(
          find.descendant(
            of: asrSection,
            matching: find.text(T('i18n.quick_summary_generating')),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: asrSection,
            matching: find.text(T('i18n.quick_start_asr')),
          ),
          findsNothing,
        );
        await _chooseSection(tester, 'i18n.rec_summary');
        await tester.pump();
        await tester.pump(const Duration(milliseconds:400));
        expect(find.text(T('i18n.quick_summary_generating')), findsOneWidget);
        expect(
          find.text(T('i18n.quick_recording_cancel_summary')),
          findsOneWidget,
        );

        await tester.tap(find.text(T('i18n.quick_recording_cancel_summary')));
        await tester.pumpAndSettle();
        for (final client in clients) {
          client.close(force: true);
        }
        await tester.pumpAndSettle();
      }, createHttpClient: (_) {
        final client = _PendingSummaryHttpClient();
        clients.add(client);
        return client;
      });
    },
  );

  testWidgets(
    'waveform caches peaks in memory and on disk and handles zero duration and retry',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('qr_waveform_cache_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final dir = Directory('${root.path}/$_id')..createSync(recursive: true);
      File('${dir.path}/state.json').writeAsStringSync(
        jsonEncode({
          'id': _id,
          'createdAt': _start,
          'revision': 1,
          'phase': 'finished',
          'partCount': 1,
          'recordedMs': 25000,
        }),
      );
      File('${dir.path}/part-0.json').writeAsStringSync(
        jsonEncode({
          'id': _id,
          'index': 0,
          'createdAt': _start,
          'startedAt': _start,
          'durationMs': 25000,
        }),
      );
      final audioFile = File('${dir.path}/part-0.m4a')
        ..writeAsBytesSync(List<int>.filled(10, 1));

      final messenger = tester.binding.defaultBinaryMessenger;
      var waveformCalls = 0;
      var failNextWaveform = false;
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'waveform') {
          waveformCalls++;
          if (failNextWaveform) {
            failNextWaveform = false;
            throw PlatformException(code: 'busy');
          }
          return Uint8List.fromList([32, 192]);
        }
        if (call.method == 'deleteAudio') {
          if (await audioFile.exists()) await audioFile.delete();
          return null;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          QuickRecordingLibrary.channel,
          null,
        ),
      );

      final lib1 = QuickRecordingLibrary(root);
      addTearDown(lib1.dispose);
      await tester.runAsync(() => lib1.refresh());

      // First render loads waveform once and writes disk cache.
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: lib1,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.chevron_up));
      await tester.pumpAndSettle();
      expect(waveformCalls, 1);
      final cacheFile = File('${dir.path}/waveform-0.json');
      expect(cacheFile.existsSync(), isTrue);

      // Reopening detail screen reuses memory cache without another channel call.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: lib1,
            summaryAccess: () async => true,
            recordingSettings: RecordingSettings(_FakeChatStore()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.chevron_up));
      await tester.pumpAndSettle();
      expect(waveformCalls, 1);

      // A new library instance reads the disk cache with zero channel calls.
      final lib2 = QuickRecordingLibrary(root);
      addTearDown(lib2.dispose);
      await tester.runAsync(() => lib2.refresh());
      final diskPeaks = await tester.runAsync(() => lib2.audioWaveform(_id, 0));
      expect(diskPeaks, Uint8List.fromList([32, 192]));
      expect(waveformCalls, 1);

      // Changing audioBytes invalidates both memory and disk cache.
      audioFile.writeAsBytesSync(List<int>.filled(12, 2));
      await tester.runAsync(() => lib2.refresh());
      final updatedPeaks = await tester.runAsync(
        () => lib2.audioWaveform(_id, 0),
      );
      expect(updatedPeaks, Uint8List.fromList([32, 192]));
      expect(waveformCalls, 2);

      // deleteAudio clears memory and disk waveform caches.
      await tester.runAsync(() => lib2.deleteAudio(_id));
      expect(lib2.cachedWaveform(_id, 0, audioBytes: 12), isNull);
      expect(cacheFile.existsSync(), isFalse);

      // Zero duration does not throw and transient error retries on update.
      final retryLib = QuickRecordingLibrary();
      addTearDown(retryLib.dispose);
      QuickRecording makeRec(int tag, {int audioBytes = 64}) => QuickRecording(
        id: _id,
        createdAt: DateTime.fromMillisecondsSinceEpoch(_start + tag),
        phase: QuickRecordingPhase.finished,
        expectedCount: 1,
        parts: [
          QuickRecordingPart(
            index: 0,
            offsetMs: 0,
            durationMs: 25000,
            path: '/part-0.m4a',
            transcript: null,
            audioBytes: audioBytes,
          ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingWaveform(
            library: retryLib,
            recording: makeRec(0, audioBytes: 65),
            totalMs: 0,
            positionMs: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(waveformCalls, 3);

      failNextWaveform = true;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingWaveform(
            library: retryLib,
            recording: makeRec(1, audioBytes: 64),
            totalMs: 25000,
            positionMs: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(waveformCalls, 4);
      expect(retryLib.cachedWaveform(_id, 0, audioBytes: 64), isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingWaveform(
            library: retryLib,
            recording: makeRec(2, audioBytes: 64),
            totalMs: 25000,
            positionMs: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(waveformCalls, 5);
      expect(
        retryLib.cachedWaveform(_id, 0, audioBytes: 64),
        Uint8List.fromList([32, 192]),
      );
    },
  );
}
