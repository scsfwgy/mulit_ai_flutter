import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recordings_screen.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';
import 'package:mulit_ai_flutter/core/data.dart';

class _RecordingSettingsStore extends Fake implements ChatStore {
  @override
  Future<String?> setting(String key) async =>
      key == RecordingSettings.autoSpeakersKey ? '0' : null;
}

void main() {
  testWidgets(
    'the shared offline queue finishes remaining clips with the recording list closed',
    (tester) async {
      const id = '7BD5B0EB-587A-4485-B4BD-87D971B0F915';
      const created = 1796690000000;
      late Directory root;
      late Directory recording;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('recording-lifecycle-');
        recording = await Directory('${root.path}/quick_recordings/$id')
            .create(recursive: true);
        await File('${recording.path}/state.json').writeAsString(
          jsonEncode({
            'createdAt': created,
            'phase': 'finished',
            'partCount': 2,
          }),
        );
        for (var index = 0; index < 2; index++) {
          await File('${recording.path}/part-$index.m4a').writeAsBytes([1]);
          await File('${recording.path}/part-$index.json').writeAsString(
            jsonEncode({
              'id': id,
              'index': index,
              'createdAt': created,
              'startedAt': created + index * 25000,
              'durationMs': 25000,
            }),
          );
        }
      });
      addTearDown(() => root.delete(recursive: true));
      final messenger = tester.binding.defaultBinaryMessenger;
      const directories = MethodChannel('plugins.flutter.io/path_provider');
      const voiceRecorder = MethodChannel('com.llfbandit.record/messages');
      messenger.setMockMethodCallHandler(directories, (_) async => root.path);
      messenger.setMockMethodCallHandler(voiceRecorder, (_) async => null);
      final requests = <int>[];
      final responses = List.generate(
        2,
        (_) => Completer<Map<String, Object?>>(),
      );
      messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, (
        call,
      ) async {
        if (call.method != 'analyze') return null;
        final index = (call.arguments as Map)['index'] as int;
        requests.add(index);
        return responses[index].future;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(directories, null);
        messenger.setMockMethodCallHandler(voiceRecorder, null);
        messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
      });

      Future<void> waitFor(bool Function() ready) async {
        for (var attempt = 0; attempt < 150; attempt++) {
          if (ready()) return;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
        fail('The offline queue did not reach the expected state. Requests $requests');
      }

      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(child: child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => QuickRecordingsScreen(
                      summaryAccess: () async => true,
                      recordingSettings: RecordingSettings(
                        _RecordingSettingsStore(),
                      ),
                    ),
                  ),
                ),
                child: const Text('Open recordings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open recordings'));
      await waitFor(() => requests.isNotEmpty);
      await tester.pumpAndSettle();
      expect(requests, [0]);
      expect(find.text('0/2 段'), findsOneWidget);

      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingsScreen), findsNothing);
      expect(find.text('#1 · 本机转写 · SenseVoiceSmall'), findsOneWidget);
      expect(find.text('0/2 段'), findsOneWidget);

      for (var index = 0; index < 2; index++) {
        responses[index].complete({
          'text': '录音段落 $index',
          'spans': [
            {'start': 0, 'end': 25000, 'kind': 'speech'},
          ],
        });
        if (index == 0) {
          await waitFor(() => requests.length == 2);
          expect(find.text('1/2 段'), findsOneWidget);
        }
      }
      await waitFor(
        () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      expect(requests, [0, 1]);
      await tester.runAsync(() async {
        for (var index = 0; index < 2; index++) {
          expect(
            await File('${recording.path}/text-$index.txt').readAsString(),
            '录音段落 $index',
          );
        }
      });

      await tester.tap(find.text('Open recordings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text("录音段落 0"));
      await tester.pumpAndSettle();
      expect(find.text('录音段落 0\n\n录音段落 1'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
