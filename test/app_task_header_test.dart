import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';

void main() {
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
