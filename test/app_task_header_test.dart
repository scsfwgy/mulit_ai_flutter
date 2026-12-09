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
    'previews two tasks and keeps overlapping instances independent',
    (tester) async {
      final tasks = AppTasks();
      addTearDown(tasks.dispose);
      var cancels = 0;
      final local = tasks.start(AppTaskKind.localTranscription)
        ..updateClips(1, 3);
      final cloud = tasks.start(
        AppTaskKind.cloudTranscription,
        onCancel: () => cancels++,
      )..updateClips(0, 4);
      final otherCloud = tasks.start(
        AppTaskKind.cloudTranscription,
        label: () => 'Cloud B',
      )..updateClips(2, 5);

      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => AppTaskHeader(tasks: tasks, child: child!),
          home: const Scaffold(body: Text('Page content')),
        ),
      );
      expect(find.text('Page content'), findsOneWidget);
      expect(find.text('本机转写'), findsOneWidget);
      expect(find.text('1/3 段'), findsOneWidget);
      expect(find.text('云端转写'), findsOneWidget);
      expect(find.text('0/4 段'), findsOneWidget);
      expect(find.text('Cloud B'), findsNothing);

      await tester.tap(find.text('另有 1 项任务'));
      await tester.pump();
      expect(find.text('2/5 段'), findsOneWidget);
      await tester.tap(find.text('收起任务'));
      await tester.pump();
      expect(find.text('Cloud B'), findsNothing);

      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(cancels, 1);
      expect(find.text('正在取消'), findsOneWidget);
      cloud.finish();
      cloud.updateClips(4, 4);
      await tester.pump();
      expect(find.text('Cloud B'), findsOneWidget);
      expect(find.text('4/4 段'), findsNothing);
      expect(find.text('另有 1 项任务'), findsNothing);

      local.finish();
      otherCloud.finish();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );
}
