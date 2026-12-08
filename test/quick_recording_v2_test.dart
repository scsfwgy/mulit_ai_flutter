import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/recording/quick_recordings_screen.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';

const _id = '7BD5B0EB-587A-4485-B4BD-87D971B0F915';
const _start = 1796690000000;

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
            summary: rec.summary,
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
                    corrected: version == RecordingTextVersion.corrected
                        ? parts[part.index]
                        : part.corrected,
                    cloud: version == RecordingTextVersion.cloud
                        ? parts[part.index]
                        : part.cloud,
                    cloudFailed: version != RecordingTextVersion.cloud && part.cloudFailed,
                    audioBytes: part.audioBytes,
                    activity: part.activity,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

      expect(find.textContaining('2.0 KB'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.gear), findsOneWidget);

      await tester.tap(find.byIcon(CupertinoIcons.waveform));
      await tester.pumpAndSettle();

      expect(find.text('跳过静音'), findsOneWidget);
      expect(find.text('云端大模型重新转写'), findsOneWidget);
      expect(find.text('文字校正'), findsOneWidget);

      // Missing key stops before upload and shows guidance.
      await tester.tap(find.text('云端大模型重新转写'));
      await tester.pumpAndSettle();
      expect(find.text('前往录音设置'), findsOneWidget);

      // Verify delete original audio dialog displays freed size.
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis_circle));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除原始音频'));
      await tester.pumpAndSettle();
      expect(find.textContaining('2.0 KB'), findsWidgets);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Verify navigating back and opening Recording Settings works.
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.gear));
      await tester.pumpAndSettle();
      expect(find.text('AI 总结模型'), findsOneWidget);
      expect(find.text('文字校正模型'), findsOneWidget);
      expect(find.text('云端转写语音服务'), findsOneWidget);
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
    'Cloud confirmation lists whole clips and sends only the confirmed selection',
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
          await File('${folder.path}/text-$index.txt')
              .writeAsString(index == 1 ? '' : '本地转写');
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
        ..voiceKeys['cloud-1'] = 'fake-api-key'
        ..values[RecordingSettings.cloudKey] = 'cloud-1';
      final settings = RecordingSettings(store);

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final loaded = <int>[];
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'pcm') {
          loaded.add((call.arguments as Map)['index'] as int);
          return Uint8List(3200);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          QuickRecordingLibrary.channel,
          null,
        ),
      );

      var uploads = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: QuickRecordingDetailScreen(
            id: _id,
            library: library,
            summaryAccess: () async => true,
            recordingSettings: settings,
            cloudClientFactory: (cfg, key) => VoiceClient(
              cfg,
              key,
              client: MockClient((_) async {
                uploads++;
                return http.Response.bytes(
                  utf8.encode(jsonEncode({'text': '云端新结果'})),
                  200,
                  headers: {'content-type': 'application/json; charset=utf-8'},
                );
              }),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('云端大模型重新转写'));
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
      await tester.tap(find.text('云端大模型重新转写'));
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
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();

      expect(uploads, 1);
      expect(loaded, [2]);
      await tester.scrollUntilVisible(
        find.text('云端新结果'),
        150,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ).first,
      );
      expect(find.text('云端新结果'), findsOneWidget);
      expect(formatRecordingBytes(1024), '1.0 KB');
    },
  );

  testWidgets('filters daily totals and compares independently visible versions', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    QuickRecording recording(String id, int day, int hour, int duration) => QuickRecording(
      id: id,
      createdAt: DateTime(2026, 12, day, hour),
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
          audioBytes: 1,
        ),
      ],
    );
    final library = QuickRecordingLibrary()
      ..loading = false
      ..recordings = [
        recording('today-2', 8, 12, 45000),
        recording('today-1', 8, 9, 35000),
        recording('yesterday', 7, 9, 25000),
      ];
    addTearDown(library.dispose);
    final store = _FakeChatStore();
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(MaterialApp(
      home: QuickRecordingsScreen(
        library: library,
        recordingSettings: RecordingSettings(store),
        summaryAccess: () async => true,
      ),
    ));
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);
    expect(find.textContaining('1 次 · 共 0:25'), findsOneWidget);
    expect(find.text('筛选日期'), findsNothing);
    await tester.tap(find.text('全部日期'));
    await tester.pumpAndSettle();
    final picker = find.byType(CupertinoDatePicker);
    expect(picker, findsOneWidget);
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);

    await tester.tap(find.text('全部日期'));
    await tester.pumpAndSettle();
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsNothing);
    expect(find.textContaining('1 次 · 共 0:25'), findsOneWidget);

    await tester.tap(find.byIcon(CupertinoIcons.calendar));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部日期'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 次 · 共 1:20'), findsOneWidget);
    await tester.tap(find.text('全部日期'));
    await tester.pumpAndSettle();
    tester.widget<CupertinoDatePicker>(picker).onDateTimeChanged(DateTime(2026, 12, 7));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(CupertinoIcons.waveform));
    await tester.pumpAndSettle();
    expect(find.text('原始内容'), findsOneWidget);
    expect(find.text('校验内容'), findsOneWidget);
    expect(find.text('云端转写失败'), findsOneWidget);
    final original = tester.widget<DecoratedBox>(find.byKey(
      const ValueKey((0, RecordingTextVersion.local)),
    ));
    final corrected = tester.widget<DecoratedBox>(find.byKey(
      const ValueKey((0, RecordingTextVersion.corrected)),
    ));
    expect(corrected.decoration, isNot(original.decoration));
    await tester.tap(find.widgetWithText(CupertinoButton, '云端转写'));
    await tester.pumpAndSettle();
    expect(find.text('云端转写失败'), findsNothing);
    expect(await RecordingSettings(store).visibleTranscriptVersions(), {
      RecordingTextVersion.local, RecordingTextVersion.corrected,
    });
    await tester.tap(find.text('查看全文'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原始识别'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('复制全文'));
    await tester.pumpAndSettle();
    expect(copied, '原始内容');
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
}
