import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';

const _id = '7BD5B0EB-587A-4485-B4BD-87D971B0F915';
const _start = 1796690000000;

Future<void> _part(
  Directory folder,
  int index, {
  String id = _id,
  String? text,
  String? corrected,
  String? cloud,
  List<Map<String, Object?>>? spans,
  int offsetMs = -1,
  int durationMs = 25000,
  bool createAudio = true,
}) async {
  if (createAudio) {
    await File('${folder.path}/part-$index.m4a').writeAsBytes([0, 1, 2, 3]);
  }
  await File('${folder.path}/part-$index.json').writeAsString(
    jsonEncode({
      'id': id,
      'index': index,
      'createdAt': _start,
      'startedAt': _start + (offsetMs >= 0 ? offsetMs : index * 25000),
      'durationMs': durationMs,
    }),
  );
  if (text != null) {
    await File('${folder.path}/text-$index.txt').writeAsString(text);
  }
  if (corrected != null) {
    await File('${folder.path}/corrected-$index.txt').writeAsString(corrected);
  }
  if (cloud != null) {
    await File('${folder.path}/cloud-$index.txt').writeAsString(cloud);
  }
  if (spans != null) {
    await File(
      '${folder.path}/activity-$index.json',
    ).writeAsString(jsonEncode({'spans': spans}));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory folder;
  late QuickRecordingLibrary library;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('quick-recording-test-');
    folder = await Directory('${root.path}/$_id').create();
    library = QuickRecordingLibrary(root);
  });
  tearDown(() async {
    library.dispose();
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
    await root.delete(recursive: true);
  });

  test('cloud editions stay separate and summaries remember their source', () async {
    await _part(folder, 0, text: '原始内容', cloud: '旧云端内容');
    final doubao = RecordingTextVersion.cloudModel(
      providerId: 'doubao', model: 'asr', label: '豆包',
    );
    final other = RecordingTextVersion.cloudModel(
      providerId: 'other', model: 'asr', label: '另一个服务',
    );
    final alternate = RecordingTextVersion.cloudModel(
      providerId: 'doubao', model: 'alternate', label: '豆包 · alternate',
    );
    await library.saveEdition(_id, doubao, {0: '豆包内容'});
    await library.saveEdition(_id, other, {0: '另一个云端内容'});
    await library.saveCloudFailure(_id, 0, version: alternate);
    await library.saveEdition(_id, doubao, {0: '豆包重跑内容'});
    await library.saveCloudFailure(_id, 0, version: doubao);
    await library.saveSummary(_id, QuickRecordingSummary('总结', 'test', 0, 25000, version: other));

    final reopened = QuickRecordingLibrary(root);
    addTearDown(reopened.dispose);
    await reopened.refresh();
    final recording = reopened.recordings.single;
    final part = recording.parts.single;
    expect(part.text(doubao), '豆包重跑内容');
    expect(part.text(other), '另一个云端内容');
    expect(part.text(RecordingTextVersion.cloud), '旧云端内容');
    expect(part.failedFor(alternate), isTrue);
    expect(part.failedFor(doubao), isFalse);
    expect(recording.summary?.version, other);
    expect(recording.transcriptVersions, containsAll([doubao, other, alternate]));
  });

  test('recording preference preserves the capture-time default and can be reset', () async {
    await _part(folder, 0);
    final doubao = RecordingTextVersion.cloudModel(
      providerId: 'doubao', model: 'asr', label: '豆包',
    );
    const qwen = RecordingTextVersion.qwen;
    final defaults = [
      const RecordingAsrDefault(_start - 1, qwen),
      RecordingAsrDefault(_start + 1, doubao),
    ];
    library.setAsrDefaults(defaults);
    await library.refresh();
    expect(library.recordings.single.preferredAsr, qwen);
    await library.setRecordingAsr(_id, doubao);
    expect(library.recordings.single.preferredAsr, doubao);
    expect(library.recordings.single.automaticAsr, qwen);
    await library.refresh();
    expect(library.recordings.single.preferredAsr, doubao);
    await library.setRecordingAsr(_id, null);
    expect(library.recordings.single.preferredAsr, qwen);
  });

  test('Qwen default decodes locally while a cloud default only analyzes audio', () async {
    await _part(folder, 0);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (call) async {
      calls.add(call);
      if (call.method == 'analyze') {
        return {'spans': [{'start': 0, 'end': 25000, 'kind': 'speech'}]};
      }
      if (call.method == 'transcribe') return 'Qwen 字稿';
      return null;
    });
    Future<void> waitForWork(bool Function() completed) async {
      for (var attempt = 0; attempt < 100 && !completed(); attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(completed(), isTrue);
    }

    final cloud = RecordingTextVersion.cloudModel(providerId: 'doubao', model: 'asr', label: '豆包');
    library.setAutoSpeakers(false);
    library.setAsrDefaults([RecordingAsrDefault(_start, cloud)]);
    await library.refresh();
    library.retry(_id);
    await waitForWork(() => library.recordings.single.parts.single.activity != null && library.transcribing == null);
    expect(calls.map((call) => call.method), ['analyze']);
    expect(calls.single.arguments['transcribe'], false);
    expect(library.recordings.single.parts.single.transcript, isNull);

    library.setAsrDefaults([const RecordingAsrDefault(_start, RecordingTextVersion.qwen)]);
    await library.refresh();
    library.retry(_id);
    await waitForWork(() => library.transcribing == null && library.recordings.single.parts.single.qwen != null);
    expect(calls.map((call) => call.method), ['analyze', 'transcribe']);
    expect(calls.last.arguments['model'], 'qwen3-asr-0.6b');
    expect(library.recordings.single.parts.single.qwen, 'Qwen 字稿');
  });

  test('recording numbers survive reload, deletion and late watch sync', () async {
    const later = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
    const delayed = '11111111-2222-3333-4444-555555555555';
    Future<void> saveRecording(String id, int createdAt) async {
      final directory = await Directory('${root.path}/$id').create();
      await _part(directory, 0, id: id, text: '测试录音');
      await File('${directory.path}/state.json').writeAsString(
        jsonEncode({'createdAt': createdAt, 'phase': 'finished', 'partCount': 1}),
      );
    }

    await saveRecording(later, _start + 60000);
    await saveRecording(_id, _start);
    await library.refresh();
    expect(library.recordings.map((recording) => recording.number), [2, 1]);

    final reloaded = QuickRecordingLibrary(root);
    addTearDown(reloaded.dispose);
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (call) async {
      expect(call.method, 'delete');
      final id = call.arguments['id'] as String;
      await Directory('${root.path}/$id').delete(recursive: true);
      return null;
    });
    await reloaded.refresh();
    expect(reloaded.byId(_id)?.number, 1);
    await reloaded.delete(later);
    await saveRecording(delayed, _start - 60000);
    await reloaded.refresh();
    expect(reloaded.recordings.map((recording) => recording.id), [_id, delayed]);
    expect(reloaded.recordings.map((recording) => recording.number), [1, 3]);
  });

  test(
    'deletes only complete, finished recordings shorter than five seconds',
    () async {
      final state = File('${folder.path}/state.json');
      Future<void> saveState(String phase, int partCount) =>
          state.writeAsString(
            jsonEncode({
              'createdAt': _start,
              'phase': phase,
              'partCount': partCount,
            }),
          );
      final deleted = <String>[];
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        expect(call.method, 'delete');
        deleted.add(call.arguments['id'] as String);
        await folder.delete(recursive: true);
        return null;
      });

      await _part(folder, 0, durationMs: 2499, text: '第一段');
      for (final phase in ['recording', 'paused', 'interrupted']) {
        await saveState(phase, 1);
        await library.refresh();
        expect(library.recordings.single.durationMs, 2499);
      }
      await saveState('finished', 2);
      await library.refresh();
      expect(library.recordings.single.waitingForWatch, isTrue);
      expect(deleted, isEmpty);

      // A gap between clips does not count towards the duration.
      await _part(folder, 1, durationMs: 2501, offsetMs: 30000);
      await library.refresh();
      expect(library.recordings.single.durationMs, 5000);
      expect(deleted, isEmpty);

      await _part(folder, 1, durationMs: 2500, offsetMs: 30000);
      await library.refresh();
      expect(deleted, [_id]);
      expect(library.recordings, isEmpty);
      expect(await folder.exists(), isFalse);
    },
  );

  test(
    'out-of-order clips preserve their offsets and show the missing clip',
    () async {
      await _part(folder, 2, text: '');
      await _part(folder, 0, text: '第一段');
      await File('${folder.path}/state.json').writeAsString(
        jsonEncode({'createdAt': _start, 'phase': 'paused', 'partCount': 3}),
      );
      await library.refresh();
      final incomplete = library.recordings.single;
      expect(incomplete.phase, QuickRecordingPhase.paused);
      expect(incomplete.waitingForWatch, true);
      expect(incomplete.missingIndices, [1]);
      expect(incomplete.parts.map((part) => part.index), [0, 2]);
      expect(incomplete.parts.map((part) => part.offsetMs), [0, 50000]);
      expect(incomplete.transcribedCount, 2);

      await _part(folder, 1);
      await library.refresh();
      expect(library.recordings.single.waitingForWatch, false);
      expect(library.recordings.single.parts[1].transcript, isNull);
    },
  );

  test(
    'transcription resumes with only unfinished clips and stores activity spans',
    () async {
      await _part(
        folder,
        0,
        text: '第一段',
        spans: [
          {'start': 0, 'end': 25000, 'kind': 'speech'},
        ],
      );
      await _part(folder, 1);
      await _part(folder, 2);
      final calls = <int>[];
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        expect(call.method, 'analyze');
        final args = call.arguments as Map;
        final index = args['index'] as int;
        expect(args['transcribe'], true);
        calls.add(index);
        if (index == 1) {
          return {
            'text': '',
            'spans': [
              {'start': 0, 'end': 25000, 'kind': 'silence'},
            ],
          };
        }
        return {
          'text': '第三段',
          'spans': [
            {'start': 0, 'end': 25000, 'kind': 'speech'},
          ],
        };
      });
      final complete = Completer<void>();
      library.addListener(() {
        if (!complete.isCompleted &&
            library.byId(_id)?.transcribedCount == 3 &&
            library.byId(_id)?.parts[2].activity != null) {
          complete.complete();
        }
      });
      library.open();
      await complete.future.timeout(const Duration(seconds: 5));
      expect(calls, [1, 2]);
      expect(await File('${folder.path}/text-1.txt').readAsString(), '');
      expect(await File('${folder.path}/text-2.txt').readAsString(), '第三段');
      expect(library.byId(_id)!.parts[1].isPureSilence, true);
    },
  );

  test('a delayed transcript cannot recreate a deleted recording', () async {
    await _part(folder, 0);
    final started = Completer<void>();
    final reply = Completer<Map<String, Object?>>();
    final drained = Completer<void>();
    library.addListener(() {
      if (reply.isCompleted &&
          library.transcribing == null &&
          !drained.isCompleted) {
        drained.complete();
      }
    });
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'analyze':
          started.complete();
          return reply.future;
        case 'delete':
          final deleted = await Directory('${root.path}/deleted').create();
          await File('${deleted.path}/$_id').create();
          await folder.delete(recursive: true);
          return null;
      }
      throw StateError(call.method);
    });

    library.open();
    await started.future.timeout(const Duration(seconds: 5));
    await library.delete(_id);
    reply.complete({
      'text': 'deleted transcript',
      'spans': [
        {'start': 0, 'end': 25000, 'kind': 'speech'},
      ],
    });
    await drained.future.timeout(const Duration(seconds: 5));
    expect(await folder.exists(), isFalse);
    expect(library.byId(_id), isNull);
  });

  test(
    'deleted audio preserves transcripts, corrections, cloud text and summary',
    () async {
      await _part(
        folder,
        0,
        text: '本地文字',
        corrected: '校正文字',
        cloud: '云端文字',
        createAudio: false,
      );
      await File('${folder.path}/audio-removed').writeAsString('');
      await File('${folder.path}/state.json').writeAsString(
        jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
      );
      await library.refresh();
      final item = library.recordings.single;
      expect(item.hasAudio, false);
      expect(item.audioBytes, 0);
      expect(item.parts.single.transcript, '本地文字');
      expect(item.parts.single.corrected, '校正文字');
      expect(item.parts.single.cloud, '云端文字');
    },
  );

  test(
    'saveEdition persists local, corrected and cloud editions and summary staleness detects edits',
    () async {
      await _part(folder, 0, text: '今天讨论方案');
      await library.refresh();
      final initial = library.recordings.single;
      final fp = quickRecordingSummaryFingerprint(
        initial,
        0,
        25000,
        RecordingTextVersion.corrected,
      );
      await library.saveSummary(
        _id,
        QuickRecordingSummary(
          '会议总结',
          'model',
          0,
          25000,
          version: RecordingTextVersion.corrected,
          fingerprint: fp,
        ),
      );
      expect(
        isQuickRecordingSummaryOutdated(
          library.recordings.single,
          library.recordings.single.summary!,
          RecordingTextVersion.corrected,
        ),
        false,
      );

      await library.saveEdition(_id, RecordingTextVersion.corrected, {
        0: '今天讨论了新方案。',
      });
      expect(
        library.recordings.single.parts.single.corrected,
        '今天讨论了新方案。',
      );
      expect(
        isQuickRecordingSummaryOutdated(
          library.recordings.single,
          library.recordings.single.summary!,
          RecordingTextVersion.corrected,
        ),
        true,
      );

      await library.saveEdition(_id, RecordingTextVersion.cloud, {
        0: '今天讨论了最终方案。',
      });
      expect(library.recordings.single.parts.single.cloud, '今天讨论了最终方案。');

      await library.saveEdition(_id, RecordingTextVersion.qwen, {
        0: 'Qwen识别文本',
      });
      final withQwen = library.recordings.single;
      expect(withQwen.hasQwen, isTrue);
      expect(withQwen.parts.single.qwen, 'Qwen识别文本');
      expect(
        withQwen.parts.single.textForSummary(RecordingTextVersion.qwen),
        'Qwen识别文本',
      );
      expect(await File('${folder.path}/qwen-0.txt').readAsString(), 'Qwen识别文本');

      await library.saveEdition(_id, RecordingTextVersion.local, {0: '原始更新'});
      expect(await File('${folder.path}/text-0.txt').readAsString(), '原始更新');
    },
  );

  test('long summary input is bounded without losing multilingual text', () {
    final input = List.filled(1501, '文🙂').join();
    final chunks = quickRecordingSummaryChunks(input);
    expect(chunks.map((chunk) => chunk.runes.length), [3000, 2]);
    expect(chunks.join(), input);
  });

  test('cloud failures persist beside older text and clear on successful retry', () async {
    await _part(folder, 0, text: 'original', cloud: 'previous');
    await library.saveCloudFailure(_id, 0);
    var part = library.byId(_id)!.parts.single;
    expect(part.cloudFailed, isTrue);
    expect(part.cloud, 'previous');
    expect(part.transcript, 'original');

    await library.saveEdition(_id, RecordingTextVersion.cloud, {0: 'retried'});
    part = library.byId(_id)!.parts.single;
    expect(part.cloudFailed, isFalse);
    expect(part.cloud, 'retried');
  });

  test('parseRecordingCorrections validates structure, order and ids', () {
    final parsed = parseRecordingCorrections(
      '```json\n{"parts":[{"id":0,"text":"第一句。"},{"id":2,"text":"第二句。"}]}\n```',
      [0, 2],
    );
    expect(parsed, {0: '第一句。', 2: '第二句。'});
    expect(
      () => parseRecordingCorrections('{"parts":[{"id":0,"text":"x"}]}', [
        0,
        1,
      ]),
      throwsFormatException,
    );
    expect(
      () => parseRecordingCorrections(
        '{"parts":[{"id":1,"text":"x"},{"id":0,"text":"y"}]}',
        [0, 1],
      ),
      throwsFormatException,
    );
  });

  test(
    'timeline groups consecutive silence, marks gaps and skips silence during seek',
    () async {
      await _part(
        folder,
        0,
        text: '你好',
        spans: [
          {'start': 0, 'end': 8000, 'kind': 'speech'},
          {'start': 8000, 'end': 25000, 'kind': 'silence'},
        ],
      );
      await _part(
        folder,
        1,
        text: '',
        spans: [
          {'start': 0, 'end': 25000, 'kind': 'silence'},
        ],
      );
      await _part(
        folder,
        2,
        text: '',
        spans: [
          {'start': 0, 'end': 25000, 'kind': 'silence'},
        ],
      );
      await _part(
        folder,
        4,
        text: '继续讨论',
        offsetMs: 100000,
        spans: [
          {'start': 0, 'end': 5000, 'kind': 'ambient'},
          {'start': 5000, 'end': 25000, 'kind': 'speech'},
        ],
      );
      await File('${folder.path}/state.json').writeAsString(
        jsonEncode({'createdAt': _start, 'phase': 'paused', 'partCount': 5}),
      );
      await library.refresh();
      final rec = library.recordings.single;
      final timeline = buildQuickRecordingTimeline(rec);

      expect(timeline.length, 4);
      expect(timeline[0], isA<TimelinePartItem>());
      expect(timeline[1], isA<TimelineSilenceGroup>());
      final silenceGroup = timeline[1] as TimelineSilenceGroup;
      expect(silenceGroup.parts.map((p) => p.index), [1, 2]);
      expect(silenceGroup.durationMs, 50000);
      expect(timeline[2], isA<TimelineGapItem>());
      expect((timeline[2] as TimelineGapItem).missingIndices, [3]);
      expect(timeline[3], isA<TimelinePartItem>());

      // Seeking into silence of part 0 with skipSilence=true jumps past parts 1-2 to part 4.
      final skipped = resolveRecordingPosition(rec, 12000, skipSilence: true);
      expect(skipped?.part.index, 4);
      expect(skipped?.localMs, 0);
      expect(skipped?.globalMs, 100000);

      // With skipSilence=false, stays inside part 0 at 12000ms.
      final exact = resolveRecordingPosition(rec, 12000, skipSilence: false);
      expect(exact?.part.index, 0);
      expect(exact?.localMs, 12000);
      expect(exact?.globalMs, 12000);
    },
  );

  test('RecordingSpeakerTurn.read validates speaker turns and rejects malformed rows', () {
    final valid = RecordingSpeakerTurn.read([
      {
        'start': 0,
        'speakers': [1, 2],
        'text': '大家好',
      },
      {
        'start': 3500,
        'speakers': [2],
        'text': '继续讨论',
      },
    ]);
    expect(valid, hasLength(2));
    expect(valid!.first.speakers, [1, 2]);
    expect(valid.last.startMs, 3500);

    expect(RecordingSpeakerTurn.read('not-a-list'), isNull);
    expect(
      RecordingSpeakerTurn.read([
        {
          'start': -1,
          'speakers': [1],
          'text': 'x',
        },
      ]),
      isNull,
    );
    expect(
      RecordingSpeakerTurn.read([
        {
          'start': 0,
          'speakers': [0],
          'text': 'x',
        },
      ]),
      isNull,
    );
    expect(
      RecordingSpeakerTurn.read([
        {
          'start': 0,
          'speakers': [1],
          'text': '   ',
        },
      ]),
      isNull,
    );
  });

  test('canTranscribeSpeakers requires finished recording with all audio intact', () async {
    await _part(folder, 0, text: '第一段');
    await File('${folder.path}/state.json').writeAsString(
      jsonEncode({'createdAt': _start, 'phase': 'paused', 'partCount': 1}),
    );
    await library.refresh();
    expect(library.recordings.single.canTranscribeSpeakers, isFalse);

    await File('${folder.path}/state.json').writeAsString(
      jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 2}),
    );
    await library.refresh();
    expect(library.recordings.single.canTranscribeSpeakers, isFalse);

    await _part(folder, 1, text: '第二段');
    await library.refresh();
    expect(library.recordings.single.canTranscribeSpeakers, isTrue);
  });

  test(
    'speakerTranscript does not trigger model downloads, caches turns across audio deletion, and deduplicates concurrent runs',
    () async {
      await _part(folder, 0, text: '第一段');
      await File('${folder.path}/state.json').writeAsString(
        jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 1}),
      );
      await library.refresh();

      final voiceCalls = <String>[];
      final nativeCompleter = Completer<List<Object?>>();
      var recordingChannelCalls = 0;

      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        voiceCalls.add(call.method);
        return null;
      });
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method == 'transcribeSpeakers') {
          recordingChannelCalls++;
          expect(call.arguments, {'id': _id, 'model': 'qwen3-asr-0.6b'});
          return nativeCompleter.future;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemVoice.channel, null),
      );

      final first = library.speakerTranscript(_id, RecordingSpeakerModel.qwen);
      final second = library.speakerTranscript(_id, RecordingSpeakerModel.qwen);
      nativeCompleter.complete([
        {
          'start': 0,
          'speakers': [1],
          'text': '说话人一的内容',
        },
        {
          'start': 15000,
          'speakers': [2],
          'text': '说话人二的内容',
        },
      ]);

      final results = await Future.wait([first, second]);
      expect(results[0], hasLength(2));
      expect(results[1], hasLength(2));
      expect(recordingChannelCalls, 1);
      expect(voiceCalls, isEmpty);
      expect(
        await File('${folder.path}/speakers-qwen3-asr-0.6b.json').exists(),
        isTrue,
      );

      // Even after audio is removed, cached speaker transcript returns without calling native channels.
      await File('${folder.path}/audio-removed').writeAsString('');
      await File('${folder.path}/part-0.m4a').delete();
      await library.refresh();
      voiceCalls.clear();
      recordingChannelCalls = 0;

      final cached = await library.speakerTranscript(
        _id,
        RecordingSpeakerModel.qwen,
      );
      expect(cached?.last.text, '说话人二的内容');
      expect(voiceCalls, isEmpty);
      expect(recordingChannelCalls, 0);
    },
  );

  test(
    'RecordingSpeakerSegment.readList, mergeConsecutiveSpeakerTurns, and formatSpeakerTurnsText handle segments and consecutive turns',
    () {
      final segments = RecordingSpeakerSegment.readList([
        {
          'part': 0,
          'start': 0,
          'end': 8000,
          'globalStart': 0,
          'speakers': [1],
        },
        {
          'part': 0,
          'start': 8500,
          'end': 15000,
          'globalStart': 8500,
          'speakers': [1, 2],
        },
      ]);
      expect(segments, hasLength(2));
      expect(segments!.first.part, 0);
      expect(segments.last.speakers, [1, 2]);
      expect(
        RecordingSpeakerSegment.readList([
          {
            'part': 0,
            'start': 1000,
            'end': 1000,
            'globalStart': 1000,
            'speakers': [1],
          },
        ]),
        isNull,
      );

      final merged = mergeConsecutiveSpeakerTurns(const [
        RecordingSpeakerTurn(0, [1], '第一句'),
        RecordingSpeakerTurn(4000, [1], '第二句'),
        RecordingSpeakerTurn(9000, [2], '第三句'),
      ]);
      expect(merged, hasLength(2));
      expect(merged.first.startMs, 0);
      expect(merged.first.text, '第一句\n第二句');
      expect(
        formatSpeakerTurnsText(const [
          RecordingSpeakerTurn(0, [1], '第一句'),
          RecordingSpeakerTurn(4000, [1], '第二句'),
          RecordingSpeakerTurn(9000, [2], '第三句'),
        ]),
        '说话人 1：第一句\n第二句\n说话人 2：第三句',
      );
    },
  );

  test(
    'automatic speaker diarization runs on iOS when installed, persists across audio removal, and skips when speaker model is missing',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      await _part(
        folder,
        0,
        text: '原始零',
        spans: [
          {'start': 0, 'end': 25000, 'kind': 'speech'},
        ],
      );
      await _part(
        folder,
        1,
        text: '原始一',
        spans: [
          {'start': 0, 'end': 25000, 'kind': 'speech'},
        ],
      );
      await File('${folder.path}/state.json').writeAsString(
        jsonEncode({'createdAt': _start, 'phase': 'finished', 'partCount': 2}),
      );

      var speakersInstalled = false;
      final calls = <String>[];
      final voiceCalls = <String>[];
      messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
        voiceCalls.add(call.method);
        if (call.method == 'offlineModelStatuses') {
          return {
            'sensevoice': {
              'installed': true,
              'bytes': 228 * 1024 * 1024,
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
        calls.add(call.method);
        if (call.method == 'diarizeSpeakers') {
          return [
            {
              'part': 0,
              'start': 0,
              'end': 10000,
              'globalStart': 0,
              'speakers': [1],
            },
            {
              'part': 1,
              'start': 0,
              'end': 12000,
              'globalStart': 25000,
              'speakers': [2],
            },
          ];
        }
        if (call.method == 'transcribeSegments') {
          final args = call.arguments as Map;
          final index = args['index'] as int;
          expect(args['model'], 'sensevoice-small');
          return index == 0
              ? [
                  {
                    'start': 0,
                    'speakers': [1],
                    'text': '你好',
                  },
                ]
              : [
                  {
                    'start': 25000,
                    'speakers': [2],
                    'text': '收到',
                  },
                ];
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemVoice.channel, null));

      library.open();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(calls, isEmpty);
      expect(voiceCalls, isNot(contains('prepareSpeakerModels')));

      speakersInstalled = true;
      final done = Completer<void>();
      library.addListener(() {
        final rec = library.byId(_id);
        if (!done.isCompleted &&
            rec != null &&
            rec.hasSpeakerSegments &&
            !rec.needsSpeakerLocalWork) {
          done.complete();
        }
      });
      library.refreshSpeakerAvailability();
      await done.future.timeout(const Duration(seconds: 5));

      expect(calls, ['diarizeSpeakers', 'transcribeSegments', 'transcribeSegments']);
      expect(await File('${folder.path}/speaker-segments.json').exists(), isTrue);
      expect(await File('${folder.path}/local-speakers-0.json').exists(), isTrue);
      expect(await File('${folder.path}/local-speakers-1.json').exists(), isTrue);

      // Delete original audio and reload in a fresh library instance: speaker text remains.
      await File('${folder.path}/audio-removed').writeAsString('');
      await File('${folder.path}/part-0.m4a').delete();
      await File('${folder.path}/part-1.m4a').delete();
      final reloaded = QuickRecordingLibrary(root);
      addTearDown(reloaded.dispose);
      await reloaded.refresh();
      final rec = reloaded.byId(_id)!;
      expect(rec.hasSpeakerSegments, isTrue);
      expect(rec.speakerCount, 2);
      expect(rec.parts[0].text(RecordingTextVersion.local), '说话人 1：你好');
      expect(rec.parts[0].correctionSource, '说话人 1：你好');
      expect(
        rec.parts[1].textForSummary(RecordingTextVersion.local),
        '说话人 2：收到',
      );
    },
  );
}
