import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';

String recordingTitleWithNumber(QuickRecording? recording, String title) =>
    switch (recording?.numberLabel) {
      final number? => '$number · $title',
      null => title,
    };

String recordingVersionLabel(RecordingTextVersion version) => version.label;

Color quickSpeakerColor(int speakerId) {
  const palette = [
    CupertinoColors.systemBlue,
    CupertinoColors.systemGreen,
    CupertinoColors.systemOrange,
    CupertinoColors.systemPurple,
    CupertinoColors.systemTeal,
    CupertinoColors.systemPink,
  ];
  return palette[(speakerId - 1).abs() % palette.length];
}

/// Character offsets and audio timestamps share one document, so users can
/// still select across speakers and clips without picking up UI labels.
class _Passage {
  _Passage(
    this.start,
    this.end,
    this.time,
    this.until,
    this.label,
    this.ids,
    this.body,
    this.key,
    this.raw,
  );
  final int start, end, time, until;
  final String label, body, key, raw;
  final List<int> ids;
  String get text => label + body;
}

List<_Passage> _passages(QuickRecording item, RecordingTextVersion version) {
  final rows = <_Passage>[];
  var cursor = 0;
  for (final p in item.parts) {
    final turns = p.turns(version);
    void add(int time, int until, List<int> ids, String raw) {
      final key = p.editKey(version, time, raw);
      final body = item.notes.edited(key, raw).trim();
      if (body.isEmpty) return;
      final same =
          ids.isNotEmpty && rows.isNotEmpty && listEquals(rows.last.ids, ids);
      final label = ids.isEmpty || same ? '' : '${item.notes.speakers(ids)}\n';
      if (rows.isNotEmpty) cursor += same ? 1 : 2;
      final end = cursor + label.length + body.length;
      rows.add(_Passage(cursor, end, time, until, label, ids, body, key, raw));
      cursor = end;
    }

    if (turns.isEmpty) {
      add(
        p.offsetMs,
        p.endMs,
        [],
        p.original(version, useLocalFallback: false) ?? '',
      );
    } else {
      for (var i = 0; i < turns.length; i++) {
        final t = turns[i];
        add(
          t.startMs,
          i + 1 < turns.length ? turns[i + 1].startMs : p.endMs,
          t.speakers,
          t.text,
        );
      }
    }
  }
  return rows;
}

TextSpan _document(
  List<_Passage> rows, {
  BuildContext? context,
  _Passage? active,
}) {
  final spans = <TextSpan>[];
  int end = 0;
  for (final row in rows) {
    if (row.start > end) {
      spans.add(TextSpan(text: row.start - end == 2 ? '\n\n' : '\n'));
    }
    if (row.label.isNotEmpty) {
      spans.add(
        TextSpan(
          text: row.label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: context == null
                ? null
                : CupertinoDynamicColor.resolve(
                    quickSpeakerColor(row.ids.first),
                    context,
                  ),
          ),
        ),
      );
    }
    spans.add(
      TextSpan(
        text: row.body,
        style: active == row
            ? TextStyle(
                backgroundColor: IosColors.blue.withValues(alpha: .14),
                color: IosColors.blue,
              )
            : null,
      ),
    );
    end = row.end;
  }
  return TextSpan(children: spans);
}

String quickRecordingFullText(
  QuickRecording recording,
  RecordingTextVersion version,
) => _document(_passages(recording, version)).toPlainText();

class QuickRecordingTranscript extends StatefulWidget {
  const QuickRecordingTranscript({
    super.key,
    required this.recording,
    required this.version,
    required this.position,
    required this.playing,
    required this.onSeek,
    required this.onEdit,
    required this.onSpeaker,
    required this.onVersion,
  });
  final QuickRecording recording;
  final RecordingTextVersion version;
  final int position;
  final bool playing;
  final ValueChanged<int> onSeek, onSpeaker;
  final VoidCallback onVersion;
  final void Function(String key, String body, String raw) onEdit;
  @override
  State<QuickRecordingTranscript> createState() =>
      _QuickRecordingTranscriptState();
}

class _QuickRecordingTranscriptState extends State<QuickRecordingTranscript> {
  final _scroll = ScrollController();
  final _text = GlobalKey();
  late List<_Passage> rows;
  _Passage? active;
  TextSpan? document;
  bool follow = true, search = false, edit = false;
  String query = '';
  Offset? point;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    document = null;
  }

  void _load() {
    rows = _passages(widget.recording, widget.version);
    document = null;
    _sync();
  }

  void _sync() {
    final next = widget.playing
        ? rows
              .where(
                (p) => p.time <= widget.position && p.until > widget.position,
              )
              .firstOrNull
        : null;
    if (next == active) return;
    active = next;
    document = null;
    if (next != null && follow) _reveal();
  }

  @override
  void didUpdateWidget(QuickRecordingTranscript oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recording != widget.recording ||
        oldWidget.version != widget.version) {
      _load();
    } else {
      _sync();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  RenderEditable? get _editable {
    RenderEditable? result;
    void visit(RenderObject node) {
      if (node is RenderEditable) {
        result = node;
      } else if (result == null) {
        node.visitChildren(visit);
      }
    }

    final render = _text.currentContext?.findRenderObject();
    if (render != null) visit(render);
    return result;
  }

  void _tap() {
    final box = _editable;
    if (box == null || point == null) return;
    final offset = box.getPositionForPoint(point!).offset;
    final row = rows
        .where((p) => p.start <= offset && offset <= p.end)
        .firstOrNull;
    if (row == null) return;
    if (offset < row.start + row.label.length && row.ids.isNotEmpty) {
      var cursor = row.start;
      for (final id in row.ids) {
        cursor += widget.recording.notes.speaker(id).length;
        if (offset <= cursor) {
          widget.onSpeaker(id);
          return;
        }
        cursor += 3;
      }
      return;
    }
    if (widget.recording.hasAudio) widget.onSeek(row.time);
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || active == null || !_scroll.hasClients || !follow) return;
      final box = _editable;
      if (box == null) return;
      final y = box
          .getLocalRectForCaret(TextPosition(offset: active!.start))
          .top;
      final view = _scroll.position;
      _scroll.animateTo(
        (y - view.viewportDimension * .25).clamp(0, view.maxScrollExtent),
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final filtered = search || edit;
    final hits = filtered
        ? rows
              .where((p) => p.text.toLowerCase().contains(query.toLowerCase()))
              .toList()
        : const <_Passage>[];
    return ColoredBox(
      color: IosColors.surface,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              children: [
                Expanded(
                  child: CupertinoButton(
                    padding: EdgeInsets.zero,
                    alignment: AlignmentDirectional.centerStart,
                    onPressed: widget.onVersion,
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            recordingVersionLabel(widget.version),
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 14),
                          ),
                        ),
                        const SizedBox(width: 4),
                        const Icon(CupertinoIcons.chevron_down, size: 12),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: T('i18n.rec_search'),
                  onPressed: () => setState(() {
                    search = !search;
                    edit = false;
                    query = '';
                  }),
                  icon: Icon(
                    search ? CupertinoIcons.xmark : CupertinoIcons.search,
                    size: 20,
                    color: IosColors.blue,
                  ),
                ),
                IconButton(
                  tooltip: T('i18n.rec_edit'),
                  onPressed: () => setState(() {
                    edit = !edit;
                    search = false;
                    query = '';
                  }),
                  icon: Icon(
                    edit ? CupertinoIcons.check_mark : CupertinoIcons.pencil,
                    size: 21,
                    color: IosColors.blue,
                  ),
                ),
              ],
            ),
          ),
          if (search)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: CupertinoSearchTextField(
                autofocus: true,
                placeholder: T('i18n.rec_search'),
                onChanged: (v) => setState(() => query = v.trim()),
              ),
            ),
          Expanded(
            child: filtered
                ? hits.isEmpty
                      ? Center(child: Text(T('i18n.rec_none')))
                      : ListView.builder(
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          itemCount: hits.length,
                          itemBuilder: (_, i) {
                            final row = hits[i];
                            return IosRow(
                              title: row.body,
                              titleMaxLines: edit ? 100 : 4,
                              subtitle:
                                  '${formatRecordingDuration(row.time)}  ${row.label.trim()}',
                              chevron: false,
                              onTap: () => edit
                                  ? widget.onEdit(row.key, row.body, row.raw)
                                  : widget.onSeek(row.time),
                              trailing: Icon(
                                edit
                                    ? CupertinoIcons.pencil
                                    : CupertinoIcons.play_circle,
                                color: IosColors.blue,
                              ),
                            );
                          },
                        )
                : NotificationListener<ScrollUpdateNotification>(
                    onNotification: (event) {
                      if (event.dragDetails != null && follow) {
                        setState(() => follow = false);
                      }
                      return false;
                    },
                    child: ListView(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(20, 6, 20, 32),
                      children: [
                        Listener(
                          onPointerDown: (e) => point = e.position,
                          child: SelectableText.rich(
                            document ??= _document(
                              rows,
                              context: context,
                              active: active,
                            ),
                            key: _text,
                            onTap: _tap,
                            style: TextStyle(
                              fontSize: 16,
                              height: 1.6,
                              color: IosColors.label,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
          if (!follow && widget.playing && !filtered)
            CupertinoButton(
              onPressed: () {
                setState(() => follow = true);
                _reveal();
              },
              child: Text(T('i18n.rec_follow')),
            ),
        ],
      ),
    );
  }
}
