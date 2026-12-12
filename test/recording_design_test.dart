import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_transcript_screen.dart';

const id = '7BD5B0EB-587A-4485-B4BD-87D971B0F915';
const local = RecordingTextVersion.local;

void main() {
  test(
    'concurrent edits survive reload without overwriting the ASR source',
    () async {
      final root = await Directory.systemTemp.createTemp('ailink-edits');
      final library = QuickRecordingLibrary(root);
      final reopened = QuickRecordingLibrary(root);
      addTearDown(() async {
        library.dispose();
        reopened.dispose();
        await root.delete(recursive: true);
      });
      final dir = await Directory('${root.path}/$id').create();
      final metadata = {'id': id, 'createdAt': 1796690000000};
      await File('${dir.path}/state.json').writeAsString(
        jsonEncode({
          ...metadata,
          'phase': 'finished',
          'partCount': 1,
          'source': 'phone',
        }),
      );
      await File('${dir.path}/part-0.json').writeAsString(
        jsonEncode({
          ...metadata,
          'startedAt': metadata['createdAt'],
          'durationMs': 18000,
          'index': 0,
        }),
      );
      await File('${dir.path}/text-0.txt').writeAsString('Original');
      await library.refresh();
      final part = library.recordings.single.parts.single;
      final key = part.editKey(local, 0, 'Original');
      await Future.wait([
        library.updateNote(id, 'title', 'Briefing'),
        library.updateNote(id, 'mark/1245', 'Schedule'),
        library.updateNote(id, 'speaker/1', 'Kat'),
        library.updateNote(id, key, 'Corrected'),
        library.savePosition(id, 4200),
      ]);
      await reopened.refresh();
      final item = reopened.recordings.single;
      expect(item.fromPhone, isTrue);
      expect(item.resumeMs, 4200);
      expect(item.displayTitle, 'Briefing');
      expect(item.notes.marks, {1245: 'Schedule'});
      expect(item.matches('schedule'), isTrue);
      expect(item.matches('corrected'), isTrue);
      expect(item.notes.speaker(1), 'Kat');
      expect(quickRecordingFullText(item, local), 'Corrected');
      expect(item.parts.single.textForSummary(local), 'Corrected');
      expect(item.parts.single.transcript, 'Original');
      expect(
        item.withAnalysis(0, 'Updated', []).parts.single.text(local),
        'Updated',
      );
      await reopened.updateNote(id, key, null);
      expect(
        quickRecordingFullText(reopened.recordings.single, local),
        'Original',
      );
      await reopened.updateNote(id, 'mark/1245', null);
      expect(reopened.recordings.single.notes.marks, isEmpty);
    },
  );

  testWidgets(
    'tap speaker, jump to a timed turn, filter and edit speech on a narrow screen',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const notes = RecordingNotes({'speaker/1': 'Kat'});
      final item = QuickRecording(
        id: id,
        createdAt: DateTime(2026),
        phase: QuickRecordingPhase.finished,
        expectedCount: 1,
        notes: notes,
        parts: const [
          QuickRecordingPart(
            index: 0,
            offsetMs: 0,
            durationMs: 12000,
            path: '',
            audioBytes: 400,
            transcript: 'Original',
            notes: notes,
            localSpeakers: [
              RecordingSpeakerTurn(0, [1], 'Hello'),
              RecordingSpeakerTurn(5200, [2], 'Second'),
            ],
          ),
        ],
      );
      int? speaker, seek;
      String? edited;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: QuickRecordingTranscript(
              recording: item,
              version: local,
              position: 5300,
              playing: true,
              onSeek: (ms) => seek = ms,
              onEdit: (_, body, raw) => edited = body,
              onSpeaker: (id) => speaker = id,
              onVersion: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final origin = tester.getTopLeft(find.byType(SelectableText));
      await tester.tapAt(origin + const Offset(8, 8));
      await tester.pumpAndSettle();
      expect(speaker, 1);
      final editable = tester
          .state<EditableTextState>(find.byType(EditableText))
          .renderEditable;
      final second = editable.text!.toPlainText().indexOf("Second");
      final target = editable.getLocalRectForCaret(
        TextPosition(offset: second + 2),
      );
      await tester.tapAt(editable.localToGlobal(target.center));
      await tester.pumpAndSettle();
      expect(seek, 5200);
      await tester.tap(find.byTooltip(T('i18n.rec_search')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'second');
      await tester.pumpAndSettle();
      expect(find.text('Hello'), findsNothing);
      await tester.tap(find.text('Second'));
      expect(seek, 5200);
      await tester.tap(find.byTooltip(T('i18n.rec_edit')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hello'));
      expect(edited, 'Hello');
      expect(tester.takeException(), isNull);
    },
  );
}
