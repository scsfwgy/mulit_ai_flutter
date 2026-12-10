import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/app_language.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_phone_recorder.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_settings.dart';
import 'package:mulit_ai_flutter/recording/quick_recordings_screen.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';

class _FakeChatStore extends Fake implements ChatStore {
  final values = <String, String>{};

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
}

class _FakeClipBackend implements QuickRecordingClipBackend {
  bool permissionGranted = true;
  int startCount = 0;
  int stopCount = 0;
  String? currentPath;
  bool disposed = false;
  VoidCallback? onStop;
  Object? stopError;

  @override
  Future<bool> hasPermission() async => permissionGranted;

  @override
  Future<void> start(String path) async {
    startCount++;
    currentPath = path;
  }

  @override
  Future<String?> stop() async {
    stopCount++;
    onStop?.call();
    if (stopError != null) {
      throw stopError!;
    }
    final path = currentPath;
    currentPath = null;
    if (path != null) {
      await File(path).writeAsBytes([1, 2, 3, stopCount & 0xff]);
    }
    return path;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await I18n.load(AppLanguage.zh);
  });

  setUp(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemVoice.channel, (call) async {
      if (call.method == 'offlineModelStatuses') {
        return <String, Object?>{};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
      QuickRecordingLibrary.channel,
      (call) async => null,
    );
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemVoice.channel, null);
    messenger.setMockMethodCallHandler(QuickRecordingLibrary.channel, null);
  });

  test(
    'records rotating clips, pauses, resumes, and finishes into QuickRecordingLibrary',
    () async {
      final root = await Directory.systemTemp.createTemp('qr_phone_rec_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      var nowMs = 1796690000000;
      final backend = _FakeClipBackend();
      final library = QuickRecordingLibrary(root);
      final recorder = QuickRecordingPhoneRecorder(
        backend: backend,
        clipDuration: const Duration(milliseconds: 35),
        now: () {
          nowMs += 2500;
          return DateTime.fromMillisecondsSinceEpoch(nowMs);
        },
      );
      addTearDown(() async {
        await recorder.finish(library);
        recorder.dispose();
        library.dispose();
      });

      final started = await recorder.start(library);
      expect(started, isTrue);
      expect(recorder.phase, PhoneQuickRecordingPhase.recording);
      final id = recorder.activeId!;
      expect(id, isNotEmpty);

      // Wait for at least one automatic 35ms rotation.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await recorder.pause(library);
      expect(recorder.phase, PhoneQuickRecordingPhase.paused);

      final dir = Directory('${root.path}/$id');
      final part0Audio = File('${dir.path}/part-0.m4a');
      final part0Meta = File('${dir.path}/part-0.json');
      final stateFile = File('${dir.path}/state.json');
      expect(await part0Audio.exists(), isTrue);
      expect(await part0Meta.exists(), isTrue);
      expect(await stateFile.exists(), isTrue);

      final meta0 = jsonDecode(await part0Meta.readAsString()) as Map;
      expect(meta0['index'], 0);
      expect(
        meta0['checksum'],
        sha256.convert(await part0Audio.readAsBytes()).toString(),
      );
      final pausedState = jsonDecode(await stateFile.readAsString()) as Map;
      expect(pausedState['source'], 'phone');
      expect(pausedState['phase'], 'paused');

      await recorder.resume(library);
      expect(recorder.phase, PhoneQuickRecordingPhase.recording);
      final finishedId = await recorder.finish(library);
      expect(finishedId, id);
      expect(recorder.phase, PhoneQuickRecordingPhase.idle);

      final finalState = jsonDecode(await stateFile.readAsString()) as Map;
      expect(finalState['phase'], 'finished');
      expect(library.recordings.length, 1);
      expect(library.recordings.first.id, id);
      expect(library.recordings.first.parts.length, greaterThanOrEqualTo(2));
    },
  );

  test(
    'finishing discards 4999 ms and keeps 5000 ms of captured audio',
    () async {
      final root = await Directory.systemTemp.createTemp('qr_phone_minimum_');
      final library = QuickRecordingLibrary(root);
      var now = DateTime(2026, 12, 9);
      final backend = _FakeClipBackend()
        ..onStop = () => now = now.add(const Duration(seconds: 1));
      final recorder = QuickRecordingPhoneRecorder(
        backend: backend,
        now: () => now,
      );
      addTearDown(() async {
        recorder.dispose();
        library.dispose();
        await root.delete(recursive: true);
      });

      for (final duration in [4999, 5000]) {
        expect(await recorder.start(library), isTrue);
        final id = recorder.activeId!;
        now = now.add(const Duration(seconds: 2));
        await recorder.pause(library);
        now = now.add(const Duration(minutes: 1));
        await recorder.resume(library);
        now = now.add(Duration(milliseconds: duration - 2000));

        final savedId = await recorder.finish(library);
        expect(recorder.isActive, isFalse);
        final saved = duration == 5000;
        expect(savedId, saved ? id : null);
        expect(await Directory('${root.path}/$id').exists(), saved);
        expect(library.byId(id)?.durationMs, saved ? duration : null);
        expect(library.byId(id)?.number, saved ? 1 : null);
      }
    },
  );

  test('reports microphone permission denial without creating clips', () async {
    final root = await Directory.systemTemp.createTemp('qr_phone_denied_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    final backend = _FakeClipBackend()..permissionGranted = false;
    final library = QuickRecordingLibrary(root);
    final recorder = QuickRecordingPhoneRecorder(backend: backend);
    addTearDown(() {
      recorder.dispose();
      library.dispose();
    });

    final started = await recorder.start(library);
    expect(started, isFalse);
    expect(recorder.phase, PhoneQuickRecordingPhase.idle);
    expect(recorder.error, T('i18n.quick_phone_record_mic_denied'));
    expect(await root.list().toList(), isEmpty);
  });

  test(
    'recoverInterrupted finalizes orphaned phone recordings and deletes empty dirs',
    () async {
      final root = await Directory.systemTemp.createTemp('qr_phone_recover_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      const phoneWithClipId = '11111111-2222-3333-4444-555555555555';
      const phoneEmptyId = '66666666-7777-8888-9999-AAAAAAAAAAAA';
      const watchId = 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF';

      final phoneWithClipDir = Directory('${root.path}/$phoneWithClipId')
        ..createSync(recursive: true);
      File('${phoneWithClipDir.path}/state.json').writeAsStringSync(
        jsonEncode({
          'id': phoneWithClipId,
          'createdAt': 1796690000000,
          'revision': 1,
          'phase': 'recording',
          'partCount': 0,
          'recordedMs': 0,
          'source': 'phone',
        }),
      );
      File('${phoneWithClipDir.path}/capturing.m4a').writeAsBytesSync([9, 9]);
      File('${phoneWithClipDir.path}/part-0.m4a').writeAsBytesSync([1, 2, 3]);
      File('${phoneWithClipDir.path}/part-0.json').writeAsStringSync(
        jsonEncode({
          'id': phoneWithClipId,
          'index': 0,
          'createdAt': 1796690000000,
          'startedAt': 1796690000000,
          'durationMs': 12345,
        }),
      );

      final phoneEmptyDir = Directory('${root.path}/$phoneEmptyId')
        ..createSync(recursive: true);
      File('${phoneEmptyDir.path}/state.json').writeAsStringSync(
        jsonEncode({
          'id': phoneEmptyId,
          'createdAt': 1796690000000,
          'revision': 1,
          'phase': 'recording',
          'partCount': 0,
          'recordedMs': 0,
          'source': 'phone',
        }),
      );
      File('${phoneEmptyDir.path}/capturing.m4a').writeAsBytesSync([9, 9]);

      final watchDir = Directory('${root.path}/$watchId')
        ..createSync(recursive: true);
      File('${watchDir.path}/state.json').writeAsStringSync(
        jsonEncode({
          'id': watchId,
          'createdAt': 1796690000000,
          'revision': 1,
          'phase': 'recording',
          'partCount': 1,
          'recordedMs': 25000,
        }),
      );

      final library = QuickRecordingLibrary(root);
      final recorder = QuickRecordingPhoneRecorder(
        backend: _FakeClipBackend(),
      );
      addTearDown(() {
        recorder.dispose();
        library.dispose();
      });

      await recorder.recoverInterrupted(library);

      expect(await File('${phoneWithClipDir.path}/capturing.m4a').exists(), isFalse);
      final recovered =
          jsonDecode(
                await File('${phoneWithClipDir.path}/state.json').readAsString(),
              )
              as Map;
      expect(recovered['phase'], 'finished');
      expect(recovered['partCount'], 1);
      expect(recovered['recordedMs'], 12345);
      expect(recovered['revision'], 2);

      expect(await phoneEmptyDir.exists(), isFalse);

      final watchState =
          jsonDecode(await File('${watchDir.path}/state.json').readAsString())
              as Map;
      expect(watchState['phase'], 'recording');
    },
  );

  testWidgets(
    'recording controls follow navigation and a discarded detail closes',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('qr_phone_ui_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final settings = RecordingSettings(_FakeChatStore());
      final backend = _FakeClipBackend();
      final library = QuickRecordingLibrary(root);
      final recorder = QuickRecordingPhoneRecorder(
        backend: backend,
        clipDuration: const Duration(seconds: 25),
        now: () => DateTime(2026, 12, 9),
      );
      addTearDown(() {
        recorder.dispose();
        library.dispose();
        debugDefaultTargetPlatformOverride = null;
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.runAsync(() => library.refresh());

      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(child: child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => QuickRecordingsScreen(
                      summaryAccess: () async => true,
                      library: library,
                      recordingSettings: settings,
                      phoneRecorder: recorder,
                    ),
                  ),
                ),
                child: const Text('Open recordings'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();

      await tester.tap(find.text('Open recordings'));
      await tester.pumpAndSettle();
      expect(find.byIcon(CupertinoIcons.mic_fill), findsOneWidget);
      expect(find.text(T('i18n.quick_phone_record_start')), findsOneWidget);

      await tester.tap(find.text(T('i18n.quick_phone_record_start')));
      for (var i = 0; i < 40 && (!recorder.isActive || library.recordings.isEmpty); i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      expect(recorder.error, isNull);
      expect(recorder.isActive, isTrue);
      expect(
        find.textContaining(T('i18n.quick_phone_recording_active')),
        findsOneWidget,
      );
      expect(find.text(T('i18n.quick_phone_record_pause')), findsOneWidget);
      expect(find.text(T('i18n.quick_phone_record_finish')), findsOneWidget);

      final download = AppTasks.instance.start(AppTaskKind.modelDownload);
      final analysis = AppTasks.instance.start(AppTaskKind.audioAnalysis);
      addTearDown(() {
        download.finish();
        analysis.finish();
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('正在处理 2 项任务'), findsOneWidget);
      expect(find.text(T('i18n.quick_phone_record_pause')), findsOneWidget);
      expect(find.byType(QuickRecordingDetailScreen), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingsScreen), findsNothing);
      expect(find.text('Open recordings'), findsOneWidget);
      expect(
        find.textContaining(T('i18n.quick_phone_recording_active')),
        findsOneWidget,
      );
      await tester.tap(find.textContaining(T('i18n.quick_phone_recording_active')));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingDetailScreen), findsOneWidget);
      await tester.tap(find.textContaining(T('i18n.quick_phone_recording_active')));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.back));
      await tester.pumpAndSettle();
      expect(find.text('Open recordings'), findsOneWidget);

      Future<void> tapRecordingAction(String key) async {
        final button = find.widgetWithText(CupertinoButton, T(key));
        for (var attempt = 0;
            attempt < 40 && tester.widget<CupertinoButton>(button).onPressed == null;
            attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(tester.widget<CupertinoButton>(button).onPressed, isNotNull);
        await tester.tap(button);
      }

      await tapRecordingAction('i18n.quick_phone_record_pause');
      for (var i = 0; i < 40 && !recorder.isPaused; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pump();
      expect(recorder.isPaused, isTrue);
      expect(
        find.textContaining(T('i18n.quick_phone_recording_paused')),
        findsOneWidget,
      );
      expect(find.text(T('i18n.quick_phone_record_resume')), findsOneWidget);

      await tapRecordingAction('i18n.quick_phone_record_resume');
      for (var i = 0; i < 40 && !recorder.isRecording; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pump();
      expect(recorder.isRecording, isTrue);
      await tester.tap(find.text('Open recordings'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.waveform));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingDetailScreen), findsOneWidget);

      await tapRecordingAction('i18n.quick_phone_record_finish');
      for (var i = 0; i < 40 && (recorder.isActive || library.recordings.isNotEmpty); i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pumpAndSettle();
      expect(recorder.isActive, isFalse);
      expect(library.recordings, isEmpty);
      expect(find.byType(QuickRecordingDetailScreen), findsNothing);
      expect(find.text(T('i18n.quick_phone_record_finish')), findsNothing);

      debugDefaultTargetPlatformOverride = null;
    },
  );

  test(
    'pause and finish recover cleanly when stopping the recorder throws',
    () async {
      final root = await Directory.systemTemp.createTemp('qr_phone_stop_err_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      var now = DateTime(2026, 12, 10);
      final backend = _FakeClipBackend();
      final library = QuickRecordingLibrary(root);
      final recorder = QuickRecordingPhoneRecorder(
        backend: backend,
        now: () => now,
      );
      addTearDown(() {
        recorder.dispose();
        library.dispose();
      });

      // Case 1: pause failure transitions to paused and records an error.
      expect(await recorder.start(library), isTrue);
      final shortId = recorder.activeId!;
      backend.stopError = PlatformException(code: 'stop_failed');
      await recorder.pause(library);
      expect(recorder.phase, PhoneQuickRecordingPhase.paused);
      expect(recorder.error, T('i18n.audio_capture_failed_try_again'));
      expect(
        AppTasks.instance.active
            .where((task) => task.kind == AppTaskKind.phoneRecording)
            .length,
        1,
      );

      // Case 2: finish failure on a short recording clears state and header task.
      final shortFinished = await recorder.finish(library);
      expect(shortFinished, isNull);
      expect(recorder.isActive, isFalse);
      expect(
        AppTasks.instance.active
            .where((task) => task.kind == AppTaskKind.phoneRecording),
        isEmpty,
      );
      expect(await Directory('${root.path}/$shortId').exists(), isFalse);

      // Case 3: finish failure after a sealed >=5s clip finalizes cleanly.
      backend.stopError = null;
      expect(await recorder.start(library), isTrue);
      final longId = recorder.activeId!;
      now = now.add(const Duration(seconds: 6));
      await recorder.pause(library);
      await recorder.resume(library);
      backend.stopError = PlatformException(code: 'stop_failed');
      final longFinished = await recorder.finish(library);
      expect(longFinished, longId);
      expect(recorder.isActive, isFalse);
      expect(recorder.error, T('i18n.audio_capture_failed_try_again'));
      expect(
        AppTasks.instance.active
            .where((task) => task.kind == AppTaskKind.phoneRecording),
        isEmpty,
      );
      expect(
        await File('${root.path}/$longId/capturing.m4a').exists(),
        isFalse,
      );
      final state =
          jsonDecode(
                await File('${root.path}/$longId/state.json').readAsString(),
              )
              as Map;
      expect(state['phase'], 'finished');
      expect(library.byId(longId), isNotNull);
    },
  );

  testWidgets(
    'header navigation pops back to detail and discarding under a popup closes detail',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('qr_phone_nav_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final settings = RecordingSettings(_FakeChatStore());
      final backend = _FakeClipBackend();
      final library = QuickRecordingLibrary(root);
      final recorder = QuickRecordingPhoneRecorder(
        backend: backend,
        clipDuration: const Duration(seconds: 25),
        now: () => DateTime(2026, 12, 10),
      );
      addTearDown(() {
        recorder.dispose();
        library.dispose();
        debugDefaultTargetPlatformOverride = null;
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.runAsync(() => library.refresh());

      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(child: child!),
          home: QuickRecordingsScreen(
            summaryAccess: () async => true,
            library: library,
            recordingSettings: settings,
            phoneRecorder: recorder,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text(T('i18n.quick_phone_record_start')));
      for (var i = 0; i < 40 && (!recorder.isActive || library.recordings.isEmpty); i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingDetailScreen), findsOneWidget);

      // Open action sheet above detail, then tap the header bar to pop back.
      await tester.tap(find.byTooltip(T('i18n.quick_more_actions')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.quick_recording_delete')), findsOneWidget);
      await tester.tap(find.textContaining(T('i18n.quick_phone_recording_active')));
      await tester.pumpAndSettle();
      expect(find.text(T('i18n.quick_recording_delete')), findsNothing);
      expect(find.byType(QuickRecordingDetailScreen), findsOneWidget);

      // Open action sheet above detail, then finish (<5s discard) via header bar.
      await tester.tap(find.byTooltip(T('i18n.quick_more_actions')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoButton, T('i18n.quick_phone_record_finish')));
      for (var i = 0; i < 40 && (recorder.isActive || library.recordings.isNotEmpty); i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pumpAndSettle();
      // Dismiss the action sheet; detail route behind it was already removed.
      await tester.tap(find.text(T('i18n.cancel')));
      await tester.pumpAndSettle();
      expect(find.byType(QuickRecordingDetailScreen), findsNothing);
      expect(find.byType(QuickRecordingsScreen), findsOneWidget);

      debugDefaultTargetPlatformOverride = null;
    },
  );
}
