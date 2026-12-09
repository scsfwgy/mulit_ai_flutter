import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';

void main() {
  testWidgets(
    'the app keeps the screen awake until the last global task actually finishes',
    (tester) async {
      const channel = MethodChannel('between_models/app_tasks');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Iterable<Object?> states() => calls.map((call) => call.arguments);

      await tester.pumpWidget(const SizedBox.shrink());
      final tasks = AppTasks.instance;
      final download = tasks.start(AppTaskKind.modelDownload);
      final local = tasks.start(AppTaskKind.localTranscription);
      var canceled = false;
      final cloud = tasks.start(
        AppTaskKind.cloudTranscription,
        onCancel: () => canceled = true,
      );
      addTearDown(() {
        download.finish();
        local.finish();
        cloud.finish();
      });
      await tester.pump();
      expect(states(), [true]);

      download.finish();
      local.updateClips(1, 2);
      await tester.pump();
      expect(states(), [true]);
      local.finish();
      cloud.cancel();
      await tester.pump();
      expect(canceled, isTrue);
      expect(states(), [true]);
      cloud.finish();
      await tester.pump();
      expect(states(), [true, false]);

      final summary = tasks.start(AppTaskKind.recordingSummary);
      addTearDown(summary.finish);
      await tester.pump();
      expect(states(), [true, false, true]);
      summary.finish();
      await tester.pump();
      expect(states(), [true, false, true, false]);
      expect(calls.map((call) => call.method), everyElement('setScreenAwake'));
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'collapses two or more tasks into one row and keeps each task independent',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tasks = AppTasks();
      addTearDown(tasks.dispose);
      var cancels = 0;
      final local = tasks.start(
        AppTaskKind.localTranscription,
        subjectLabel: '#12',
      )..updateClips(1, 3);
      final cloud = tasks.start(
        AppTaskKind.cloudTranscription,
        subjectLabel: '#23',
        onCancel: () => cancels++,
      )..updateClips(0, 4);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(tasks: tasks, child: child!),
          home: const Scaffold(body: Text('Page content')),
        ),
      );
      final page = find.text('Page content');
      final collapsedTop = tester.getTopLeft(page).dy;
      expect(collapsedTop, 44);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('正在处理 2 项任务 · #12 / #23'), findsOneWidget);
      await tester.tap(find.text('正在处理 2 项任务 · #12 / #23'));
      await tester.pump();
      expect(tester.getTopLeft(page).dy, greaterThan(collapsedTop));
      expect(find.text('#12 · 本机转写'), findsOneWidget);
      expect(find.text('1/3 段'), findsOneWidget);
      expect(find.text('#23 · 云端转写'), findsOneWidget);
      expect(find.text('0/4 段'), findsOneWidget);
      expect(find.text('Cloud B'), findsNothing);

      await tester.tap(find.text('正在处理 2 项任务'));
      await tester.pump();
      expect(tester.getTopLeft(page).dy, collapsedTop);
      expect(find.text('#12 · 本机转写'), findsNothing);

      final otherCloud = tasks.start(
        AppTaskKind.cloudTranscription,
        label: () => 'Cloud B',
      )..updateClips(2, 5);
      await tester.pump();
      expect(find.text('正在处理 3 项任务 · #12 / #23'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('正在处理 3 项任务 · #12 / #23'));
      await tester.pump();
      expect(find.text('2/5 段'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(cancels, 1);
      expect(find.text('正在取消'), findsOneWidget);
      cloud.finish();
      cloud.updateClips(4, 4);
      await tester.pump();
      expect(find.text('Cloud B'), findsOneWidget);
      expect(find.text('4/4 段'), findsNothing);
      expect(find.text('正在处理 2 项任务'), findsOneWidget);

      local.finish();
      await tester.pump();
      expect(find.text('正在处理 2 项任务'), findsNothing);
      expect(find.text('Cloud B'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      otherCloud.finish();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );
}
