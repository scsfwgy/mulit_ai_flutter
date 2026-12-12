import 'dart:async';

import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/app_language.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/search/search_service.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';
import 'package:mulit_ai_flutter/voice/voice_selection.dart';
import 'package:mulit_ai_flutter/watch/watch_chat.dart';
import 'package:mulit_ai_flutter/voice/voice_settings_screen.dart';

import 'sqflite_stub.dart';

class _Store extends Fake implements ChatStore {
  final values = <String, String>{};
  final voices = <VoiceProviderConfig>[];
  @override
  Future<String?> setting(String key) async => values[key];
  @override
  Future<void> saveSetting(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<List<VoiceProviderConfig>> voiceProviders() async => voices;
  @override
  Future<List<ProviderConfig>> providers() async => [];
  @override
  Future<SearchProviderConfig?> selectedSearchProvider() async => null;
}

const cloud = VoiceProviderConfig(
  id: 'cloud',
  name: 'Cloud',
  protocol: VoiceProtocol.openAi,
  baseUrl: 'https://example.com',
  asrModel: 'asr',
  ttsModel: 'tts',
  voice: 'voice',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(useSqflitePluginFactory);
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemVoice.channel, null);
  });

  test('fresh iPhone selects system voice but requires opting in to phone/watch playback', () async {
    final store = _Store();
    await initializeSystemVoiceDefaults(store);
    expect(store.values, {
      'voice_asr_id': systemVoiceId,
      'voice_tts_id': systemVoiceId,
      'voice_auto_read': '0',
      'watch_tts_enabled': '0',
    });
    store.values['voice_auto_read'] = '1';
    store.values['watch_tts_enabled'] = '1';
    store.values['voice_asr_id'] = '';
    await initializeSystemVoiceDefaults(store);
    expect(await selectedVoiceId(store, 'voice_asr_id'), '');
    expect(store.values['voice_auto_read'], '1');
    expect(store.values['watch_tts_enabled'], '1');
  });

  test('existing custom services and selected IDs survive system default initialization', () async {
    final store = _Store()..voices.add(cloud);
    expect(await selectedVoiceId(store, 'voice_asr_id'), cloud.id);
    store.values.addAll({'voice_asr_id': cloud.id, 'voice_tts_id': cloud.id});
    await initializeSystemVoiceDefaults(store);
    expect(store.values, {'voice_asr_id': cloud.id, 'voice_tts_id': cloud.id});
    store.values['voice_asr_id'] = systemVoiceId;
    expect(await usesSystemVoice(store, 'voice_asr_id'), true);
    expect(await usesSystemVoice(store, 'voice_tts_id'), false);
  });

  test(
    'Android retains cloud defaults and cannot select Apple system speech',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final store = _Store();
      await initializeSystemVoiceDefaults(store);
      expect(store.values, isEmpty);
      expect(await selectedVoiceId(store, 'voice_asr_id'), isNull);
      store.values['voice_asr_id'] = systemVoiceId;
      expect(await usesSystemVoice(store, 'voice_asr_id'), false);
    },
  );

  test('system Watch snapshot needs no ASR/TTS credentials and keeps legacy cloud readiness false', () async {
    final store = _Store();
    await initializeSystemVoiceDefaults(store);
    final config = await WatchChatProcessor(store: store).configuration();
    expect(config['systemAsr'], true);
    expect(config['systemTts'], true);
    expect(config['asrReady'], false);
    expect(config['asr'], isNull);
    expect(config['tts'], isNull);
    store.values[systemSpeechVoiceSetting] = 'system-test-voice';
    expect(
      (await WatchChatProcessor(store: store)
          .configuration())['systemVoiceIdentifier'],
      'system-test-voice',
    );
    expect(config['speak'], false);
    store.values['watch_tts_enabled'] = '1';
    expect(
      (await WatchChatProcessor(store: store).configuration())['speak'],
      true,
    );
  });

  test('SenseVoice selection applies only to phone transcription', () async {
    final store = _Store();
    await initializeSystemVoiceDefaults(store);
    store.values[phoneLocalAsrSetting] = '1';
    expect(await selectedPhoneAsrId(store), senseVoiceId);
    expect(await selectedVoiceId(store, 'voice_tts_id'), systemVoiceId);
    expect(
      (await WatchChatProcessor(store: store).configuration())['systemAsr'],
      true,
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    store.values['voice_asr_id'] = cloud.id;
    expect(await selectedPhoneAsrId(store), senseVoiceId);

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(await selectedPhoneAsrId(store), senseVoiceId);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(await selectedPhoneAsrId(store), cloud.id);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await selectedPhoneAsrId(store), cloud.id);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  test('Qwen selection stays on phone ASR and maps Qwen/download errors safely', () async {
    final store = _Store();
    await initializeSystemVoiceDefaults(store);
    store.values[phoneLocalAsrSetting] = qwenVoiceId;
    expect(await selectedPhoneAsrId(store), qwenVoiceId);
    expect(isPhoneLocalAsr(qwenVoiceId), isTrue);
    expect(isPhoneLocalAsr(senseVoiceId), isTrue);
    expect(isPhoneLocalAsr(systemVoiceId), isFalse);
    expect(
      (await WatchChatProcessor(store: store).configuration())['systemAsr'],
      true,
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    store.values['voice_asr_id'] = cloud.id;
    expect(await selectedPhoneAsrId(store), qwenVoiceId);

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(await selectedPhoneAsrId(store), qwenVoiceId);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(await selectedPhoneAsrId(store), cloud.id);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await selectedPhoneAsrId(store), cloud.id);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

    final audio = Uint8List.fromList([1, 2]);
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemVoice.channel, (call) async {
          calls.add(call.method);
          switch (call.method) {
            case 'isQwenInstalled':
              return true;
            case 'prepareQwen':
            case 'prepareSpeakerModels':
              return null;
            case 'transcribeWithQwen':
              return calls.where((m) => m == 'transcribeWithQwen').length == 1
                  ? '  你好 Qwen  '
                  : '';
          }
          return null;
        });

    expect(await SystemVoice.isQwenInstalled(), isTrue);
    await SystemVoice.downloadOfflineModel(OfflineModelPack.qwen);
    await SystemVoice.downloadOfflineModel(OfflineModelPack.speakers);
    expect(await SystemVoice.transcribeWithQwen(audio), '你好 Qwen');
    await expectLater(
      SystemVoice.transcribeWithQwen(audio),
      throwsA(isA<VoiceException>()),
    );
    expect(calls, [
      'isQwenInstalled',
      'prepareQwen',
      'prepareSpeakerModels',
      'transcribeWithQwen',
      'transcribeWithQwen',
    ]);

    for (final (code, expected) in [
      ('qwen_unavailable', T('i18n.qwen_local_unavailable')),
      ('offline_model_download', T('i18n.offline_model_download_failed')),
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (_) async {
            throw PlatformException(code: code, message: 'internal');
          });
      await expectLater(
        SystemVoice.downloadOfflineModel(OfflineModelPack.qwen),
        throwsA(isA<VoiceException>().having((e) => e.message, 'msg', expected)),
      );
    }
  });

  testWidgets(
    'queued local dictation times out and cancels its native request',
    (tester) async {
      debugDefaultTargetPlatformOverride = null;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final pending = Completer<String>();
      Object? cancelledRequest;
      String? requestId;
      var started = false;
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        if (call.method == 'transcribeWithQwen') {
          requestId = (call.arguments as Map)['requestId'] as String;
          return pending.future;
        }
        if (call.method == 'cancelLocalTranscription') {
          cancelledRequest = call.arguments;
          pending.complete('迟到的结果');
        }
        return null;
      });
      final result = expectLater(
        SystemVoice.transcribeLocally(
          Uint8List.fromList([1, 2]),
          qwen: true,
          cancelled: Completer<void>().future,
          onStarted: () => started = true,
        ),
        throwsA(
          isA<VoiceException>().having(
            (e) => e.message,
            'message',
            T('i18n.local_dictation_timeout'),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 45));
      await result;
      expect(requestId, isNotNull);
      expect(cancelledRequest, requestId);
      expect(started, isFalse);
    },
  );

  test(
    'local dictation reports native start and ignores text after cancellation',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final pending = Completer<String>();
      final requestId = Completer<String>();
      final cancelled = Completer<void>();
      final nativeCancellation = Completer<Object?>();
      var starts = 0;
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        if (call.method == 'transcribeWithSenseVoice') {
          requestId.complete((call.arguments as Map)['requestId'] as String);
          return pending.future;
        }
        if (call.method == 'cancelLocalTranscription') {
          nativeCancellation.complete(call.arguments);
          pending.complete('迟到的结果');
        }
        return null;
      });
      final result = SystemVoice.transcribeLocally(
        Uint8List.fromList([1, 2]),
        qwen: false,
        cancelled: cancelled.future,
        onStarted: () => starts++,
      );
      final id = await requestId.future;
      await messenger.handlePlatformMessage(
        SystemVoice.channel.name,
        SystemVoice.channel.codec.encodeMethodCall(
          MethodCall('localTranscriptionStarted', id),
        ),
        (_) {},
      );
      cancelled.complete();
      expect(await result, isNull);
      expect(await nativeCancellation.future, id);
      expect(starts, 1);
    },
  );

  testWidgets(
    'Qwen selection in voice settings prompts download confirmation when not installed',
    (tester) async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (call) async {
            calls.add(call.method);
            if (call.method == 'isQwenInstalled') return false;
            return null;
          });
      installEmptyDatabaseStub(
        settings: {
          'voice_asr_id': systemVoiceId,
          'voice_tts_id': systemVoiceId,
        },
      );
      await tester.pumpWidget(const MaterialApp(home: VoiceSettingsScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text(T('i18n.transcription_service')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.qwen_local')), findsOneWidget);
      await tester.tap(find.text(T('i18n.qwen_local')));
      await tester.pumpAndSettle();

      expect(find.text(T('i18n.qwen_download_confirm_title')), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();
      expect(calls, isNot(contains('prepareQwen')));

      await tester.tap(find.text(T('i18n.transcription_service')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.qwen_local')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.qwen_download_confirm_action')));
      await tester.pumpAndSettle();
      expect(calls, contains('prepareQwen'));

      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  test('SenseVoice sends only PCM to the native recognizer and validates text', () async {
    final audio = Uint8List.fromList([1, 2]);
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemVoice.channel, (call) async {
          calls.add(call.method);
          expect(call.arguments, {'audio': audio});
          return calls.length == 1 ? '  hello\u0000  ' : '';
        });
    expect(await SystemVoice.transcribeWithSenseVoice(audio), 'hello');
    await expectLater(
      SystemVoice.transcribeWithSenseVoice(audio),
      throwsA(isA<VoiceException>()),
    );
    expect(calls, ['transcribeWithSenseVoice', 'transcribeWithSenseVoice']);
  });

  test('native system transcription validates returned text and passes audio without credentials', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemVoice.channel, (call) async {
          calls.add(call);
          return call.method == 'transcribe' ? '  hello\u0000  ' : null;
        });
    await SystemVoice.prepareRecognition('en-US');
    expect(
      await SystemVoice.transcribe(Uint8List.fromList([1, 2]), 'en-US'),
      'hello',
    );
    await SystemVoice.speak('answer', 'en-US', voiceIdentifier: 'voice-test');
    await SystemVoice.stop();
    expect((calls[2].arguments as Map)['voiceIdentifier'], 'voice-test');
    expect(calls.map((call) => call.method), [
      'prepareRecognition',
      'transcribe',
      'speak',
      'stop',
    ]);
    expect(
      (calls[1].arguments as Map).keys,
      unorderedEquals(['audio', 'locale']),
    );
  });

  test(
    'system failures show localized safe messages without native error text',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (_) async {
            throw PlatformException(
              code: 'speech_permission',
              message: 'sensitive-native-details',
            );
          });
      await expectLater(
        SystemVoice.prepareRecognition('zh-CN'),
        throwsA(
          isA<VoiceException>().having(
            (e) => e.message,
            'safe message',
            allOf(
              isNot(contains('sensitive-native-details')),
              isNot(startsWith('i18n.')),
            ),
          ),
        ),
      );
    },
  );

  testWidgets(
    'iPhone settings show system sources and retain custom service entry',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemVoice.channel, (call) async => [
          {'identifier': 'voice-test', 'name': 'Test voice', 'language': 'zh-CN', 'quality': 2},
        ]);
      installEmptyDatabaseStub(
        settings: {
          'voice_asr_id': systemVoiceId,
          'voice_tts_id': systemVoiceId,
        },
      );
      await tester.pumpWidget(const MaterialApp(home: VoiceSettingsScreen()));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.apple_system_voice')), findsNWidgets(2));
      expect(find.text(T('i18n.system_speech_voice')), findsOneWidget);
      await tester.tap(find.text(T('i18n.system_speech_voice')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Test voice'), findsOneWidget);
      await tester.tap(find.textContaining('Test voice'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.transcription_service')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.apple_system_voice')), findsNWidgets(3));
      expect(find.text(T('i18n.sensevoice_local')), findsOneWidget);
      expect(find.text(T('i18n.none')), findsOneWidget);
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text(T('i18n.add_voice_provider')), 200);
      expect(find.text(T('i18n.add_voice_provider')), findsOneWidget);
      await tester.scrollUntilVisible(find.text(T('i18n.watch_system_dictation_recommendation')), 200);
      expect(find.text(T('i18n.watch_system_dictation_recommendation')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  test(
    'system voice catalog preserves native identifiers and voice quality',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            SystemVoice.channel,
            (call) async => [
              {
                'identifier': 'voice-test',
                'name': 'Test voice',
                'language': 'zh-CN',
                'quality': 2,
              },
            ],
          );
      final voices = await SystemVoice.availableVoices();
      expect(voices.single.identifier, 'voice-test');
      expect(voices.single.language, 'zh-CN');
      expect(voices.single.quality, 2);
      expect(voices.single.label, contains('Test voice'));
    },
  );

  test(
    'offline speech model helpers parse progress, format sizes, and route native progress events',
    () async {
      await I18n.load(AppLanguage.zh);
      expect(formatOfflineModelBytes(512000), '500 KB');
      expect(formatOfflineModelBytes(34 * 1024 * 1024), '34.0 MB');
      expect(formatOfflineModelBytes(250 * 1024 * 1024), '250 MB');
      expect(formatOfflineModelBytes(1073741824), '1.00 GB');

      final parsed = OfflineModelProgress.fromMap({
        'pack': 'qwen',
        'fileIndex': 2,
        'totalFiles': 6,
        'bytesWritten': 50 * 1024 * 1024,
        'bytesExpected': 100 * 1024 * 1024,
        'verifying': false,
      })!;
      expect(parsed.percent, 50);
      expect(parsed.fraction, closeTo((1 + 0.5) / 6, 0.0001));
      expect(formatOfflineModelProgress(parsed), contains('50%'));
      expect(
        formatOfflineModelProgress(
          const OfflineModelProgress(
            pack: OfflineModelPack.qwen,
            fileIndex: 2,
            totalFiles: 6,
            bytesWritten: 1024 * 1024,
            bytesExpected: -1,
          ),
        ),
        contains('1.0 MB'),
      );
      expect(
        formatOfflineModelProgress(
          const OfflineModelProgress(
            pack: OfflineModelPack.speakers,
            fileIndex: 1,
            totalFiles: 2,
            bytesWritten: 100,
            bytesExpected: 100,
            verifying: true,
          ),
        ),
        contains('正在校验'),
      );

      final gate = Completer<void>();
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (call) async {
            calls.add(call);
            if (call.method == 'offlineModelStatuses') {
              return {
                'qwen': {'installed': true, 'bytes': 1024 * 1024 * 1024},
                'speakers': {'installed': false, 'bytes': 0},
              };
            }
            if (call.method == 'prepareQwen') {
              await gate.future;
            }
            return null;
          });

      final statuses = await SystemVoice.offlineModelStatuses();
      expect(statuses[OfflineModelPack.qwen]?.installed, isTrue);
      expect(statuses[OfflineModelPack.qwen]?.bytes, 1024 * 1024 * 1024);
      expect(statuses[OfflineModelPack.speakers]?.installed, isFalse);

      final prepareFuture = SystemVoice.downloadOfflineModel(OfflineModelPack.qwen);
      expect(SystemVoice.downloadOfflineModel(OfflineModelPack.qwen), same(prepareFuture));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            SystemVoice.channel.name,
            SystemVoice.channel.codec.encodeMethodCall(
              const MethodCall('offlineModelProgress', {
                'pack': 'qwen',
                'fileIndex': 2,
                'totalFiles': 6,
                'bytesWritten': 256 * 1024 * 1024,
                'bytesExpected': 512 * 1024 * 1024,
                'verifying': false,
              }),
            ),
            (_) {},
          );
      final active = SystemVoice.offlineDownloads.value[OfflineModelPack.qwen];
      expect(active?.progress?.percent, 50);
      gate.complete();
      await prepareFuture;
      expect(SystemVoice.offlineDownloads.value, isEmpty);

      await SystemVoice.deleteOfflineModel(OfflineModelPack.qwen);
      expect(calls.last.method, 'deleteOfflineModel');
      expect(calls.last.arguments, {'pack': 'qwen'});

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (call) async {
            if (call.method == 'prepareQwen') {
              throw PlatformException(code: 'offline_model_cancelled');
            }
            if (call.method == 'offlineModelStatuses') {
              return {
                'qwen': {
                  'installed': false,
                  'bytes': 0,
                  'partialBytes': 128 * 1024 * 1024,
                },
                'speakers': {'installed': false, 'bytes': 0, 'partialBytes': 0},
              };
            }
            return null;
          });
      await expectLater(
        SystemVoice.downloadOfflineModel(OfflineModelPack.qwen),
        throwsA(isA<VoiceDownloadCancelledException>()),
      );
      final partial = await SystemVoice.offlineModelStatuses();
      expect(partial[OfflineModelPack.qwen]?.partialBytes, 128 * 1024 * 1024);
      await SystemVoice.cancelOfflineModelDownload(OfflineModelPack.qwen);
    },
  );

  testWidgets(
    'Offline downloads show progress and speed across routes and support pause, resume, and deletion',
    (tester) async {
      await I18n.load(AppLanguage.zh);
      var senseVoiceInstalled = true;
      var qwenInstalled = false;
      var speakerInstalled = false;
      var speakerPartialBytes = 0;
      Completer<void>? speakerGate;
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemVoice.channel, (call) async {
            calls.add(call);
            switch (call.method) {
              case 'offlineModelStatuses':
                return {
                  'sensevoice': {
                    'installed': senseVoiceInstalled,
                    'bytes': senseVoiceInstalled ? 228 * 1024 * 1024 : 0,
                    'partialBytes': 0,
                  },
                  'qwen': {
                    'installed': qwenInstalled,
                    'bytes': qwenInstalled ? 1024 * 1024 * 1024 : 0,
                    'partialBytes': 0,
                  },
                  'speakers': {
                    'installed': speakerInstalled,
                    'bytes': speakerInstalled ? 34 * 1024 * 1024 : 0,
                    'partialBytes': speakerPartialBytes,
                  },
                };
              case 'prepareSenseVoice':
                senseVoiceInstalled = true;
                return null;
              case 'prepareSpeakerModels':
                speakerGate = Completer<void>();
                await speakerGate!.future;
                speakerInstalled = true;
                speakerPartialBytes = 0;
                return null;
              case 'cancelOfflineModelDownload':
                speakerPartialBytes = 10 * 1024 * 1024;
                speakerGate?.completeError(
                  PlatformException(code: 'offline_model_cancelled'),
                );
                return null;
              case 'deleteOfflineModel':
                final pack = (call.arguments as Map?)?['pack'];
                if (pack == 'sensevoice') senseVoiceInstalled = false;
                if (pack == 'qwen') qwenInstalled = false;
                if (pack == 'speakers') speakerPartialBytes = 0;
                return null;
            }
            return null;
          });
      qwenInstalled = true;
      final settings = <String, String>{
        phoneLocalAsrSetting: qwenVoiceId,
        'voice_asr_id': cloud.id,
        'voice_tts_id': systemVoiceId,
      };
      const dbChannel = MethodChannel('com.tekartik.sqflite');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(dbChannel, (call) async {
        final args = call.arguments is Map
            ? Map<String, Object?>.from(call.arguments as Map)
            : <String, Object?>{};
        switch (call.method) {
          case 'getDatabasesPath':
            return '/test';
          case 'openDatabase':
            return 1;
          case 'query':
            final sql = args['sql'] as String? ?? '';
            if (sql.contains('user_version')) {
              return [
                {'user_version': 7},
              ];
            }
            if (sql.contains('settings')) {
              final arguments = args['arguments'] as List? ?? const <Object?>[];
              for (final argument in arguments) {
                if (argument is String && settings.containsKey(argument)) {
                  return [
                    {'value': settings[argument]},
                  ];
                }
              }
            }
            return <Map<String, Object?>>[];
          case 'insert':
            final arguments = args['arguments'] as List? ?? const [];
            if ((args['sql'] as String? ?? '').contains('settings') &&
                arguments.length >= 2 &&
                arguments[0] is String &&
                arguments[1] is String) {
              settings[arguments[0] as String] = arguments[1] as String;
            }
            return 1;
          case 'update':
          case 'delete':
            return 0;
          case 'execute':
          case 'close':
            return null;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(dbChannel, null));

      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(child: child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const VoiceSettingsScreen(),
                  ),
                ),
                child: const Text('Open voice settings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open voice settings'));
      await tester.pumpAndSettle();

      expect(find.text(T('i18n.qwen_local')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text(T('i18n.offline_speech_models')),
        200,
      );
      expect(
        find.text(T('i18n.offline_model_sensevoice_title')),
        findsOneWidget,
      );
      expect(find.text(T('i18n.offline_model_qwen_title')), findsOneWidget);
      expect(find.text(T('i18n.offline_model_speakers_title')), findsOneWidget);
      expect(
        find.textContaining(F('i18n.offline_model_installed_size', ['228 MB'])),
        findsOneWidget,
      );
      expect(
        find.textContaining(F('i18n.offline_model_installed_size', ['1.00 GB'])),
        findsOneWidget,
      );
      expect(
        find.textContaining(F('i18n.offline_model_not_downloaded', ['34 MB'])),
        findsOneWidget,
      );

      const urlLauncher = MethodChannel('plugins.flutter.io/url_launcher');
      final opened = <String>[];
      messenger.setMockMethodCallHandler(urlLauncher, (call) async {
        opened.add((call.arguments as Map)['url'] as String);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(urlLauncher, null));
      final guide = find.text(T('i18n.offline_model_guide'));
      for (final label in [
        'SenseVoiceSmall · GitHub',
        'Qwen3-ASR 0.6B · Hugging Face',
        'pyannote Segmentation 3.0 · Hugging Face',
        'CAM++ · ModelScope',
      ]) {
        await tester.ensureVisible(guide);
        await tester.pumpAndSettle();
        await tester.tap(guide);
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(opened, [
        'https://github.com/QwenAudio/SenseVoice',
        'https://huggingface.co/Qwen/Qwen3-ASR-0.6B',
        'https://huggingface.co/pyannote/segmentation-3.0',
        'https://www.modelscope.cn/models/iic/speech_campplus_sv_zh-cn_16k-common',
      ]);
      Future<void> tapModel(String titleKey) async {
        final title = find.text(T(titleKey));
        await tester.ensureVisible(title);
        await tester.pump();
        await tester.tap(title);
      }

      await tapModel('i18n.offline_model_speakers_title');
      await tester.pumpAndSettle();
      expect(
        find.text(T('i18n.offline_model_speakers_download_title')),
        findsOneWidget,
      );
      await tester.tap(find.text(T('i18n.qwen_download_confirm_action')));
      await tester.pump();
      await tester.pump();

      Future<void> reportSpeakerProgress(int written, int received) =>
          messenger.handlePlatformMessage(
            SystemVoice.channel.name,
            SystemVoice.channel.codec.encodeMethodCall(
              MethodCall('offlineModelProgress', {
                'pack': 'speakers',
                'fileIndex': 2,
                'totalFiles': 2,
                'bytesWritten': written * 1024 * 1024,
                'bytesExpected': 20 * 1024 * 1024,
                'packBytesWritten': written * 1024 * 1024,
                'packBytesExpected': 40 * 1024 * 1024,
                'receivedBytes': received * 1024 * 1024,
                'verifying': false,
              }),
            ),
            (_) {},
          );
      await reportSpeakerProgress(8, 0);
      await reportSpeakerProgress(10, 2);
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
      expect(find.text('25% · 2.0 MB/秒'), findsOneWidget);
      expect(find.textContaining('50%'), findsOneWidget);
      expect(find.textContaining('2.0 MB/秒 · 正在下载'), findsOneWidget);

      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      expect(find.byType(VoiceSettingsScreen), findsNothing);
      expect(find.text('Open voice settings'), findsOneWidget);
      await reportSpeakerProgress(12, 2);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('30% · 2.0 MB/秒'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('30% · 0 KB/秒'), findsOneWidget);
      await tester.tap(find.text('Open voice settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(T('i18n.offline_model_speakers_title')),
        120,
        scrollable: find.descendant(
          of: find.byType(VoiceSettingsScreen),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.textContaining('60%'), findsOneWidget);

      // Tap while downloading to pause and keep partial cache on disk.
      await tapModel('i18n.offline_model_speakers_title');
      await tester.pumpAndSettle();
      expect(
        calls
            .where((c) => c.method == 'cancelOfflineModelDownload')
            .single
            .arguments,
        {'pack': 'speakers'},
      );
      expect(
        find.textContaining(F('i18n.offline_model_partial_size', ['10.0 MB'])),
        findsOneWidget,
      );
      expect(find.text(T('i18n.offline_model_download_failed')), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      // Resume from partial cache without re-confirming first-time prompt.
      await tapModel('i18n.offline_model_speakers_title');
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.offline_model_resume_action')), findsOneWidget);
      expect(
        find.text(T('i18n.offline_model_clear_partial_action')),
        findsOneWidget,
      );
      await tester.tap(find.text(T('i18n.offline_model_resume_action')));
      await tester.pump();
      await tester.pump();

      speakerGate!.complete();
      await tester.pumpAndSettle();
      expect(
        find.textContaining(F('i18n.offline_model_installed_size', ['34.0 MB'])),
        findsOneWidget,
      );

      await tapModel('i18n.offline_model_qwen_title');
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.offline_model_delete_title')), findsOneWidget);
      await tester.tap(find.text(T('i18n.delete')));
      await tester.pumpAndSettle();

      expect(
        calls.where((c) => c.method == 'deleteOfflineModel').single.arguments,
        {'pack': 'qwen'},
      );
      expect(
        find.textContaining(F('i18n.offline_model_not_downloaded', ['1 GB'])),
        findsOneWidget,
      );
      expect(await selectedPhoneAsrId(ChatStore.instance), senseVoiceId);

      // Removing the last local model restores the shared ASR selection.
      await tester.scrollUntilVisible(
        find.text(T('i18n.offline_model_sensevoice_title')),
        200,
      );
      await tapModel('i18n.offline_model_sensevoice_title');
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.delete')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(F('i18n.offline_model_not_downloaded', ['228 MB'])),
        findsOneWidget,
      );
      expect(await selectedPhoneAsrId(ChatStore.instance), cloud.id);
      expect(await ChatStore.instance.setting('voice_asr_id'), cloud.id);

      // Selecting SenseVoiceSmall when not downloaded prompts download confirmation.
      await tester.scrollUntilVisible(
        find.text(T('i18n.transcription_service')),
        -120,
        scrollable: find.descendant(
          of: find.byType(VoiceSettingsScreen),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.transcription_service')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(T('i18n.sensevoice_local')));
      await tester.pumpAndSettle();
      expect(
        find.text(T('i18n.sensevoice_download_confirm_title')),
        findsOneWidget,
      );
      await tester.tap(find.text(T('i18n.qwen_download_confirm_action')));
      await tester.pumpAndSettle();
      expect(calls.any((c) => c.method == 'prepareSenseVoice'), isTrue);
      expect(await selectedPhoneAsrId(ChatStore.instance), senseVoiceId);

      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
