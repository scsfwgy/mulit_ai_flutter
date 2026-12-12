import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';

/// Stored alongside each recording. Edits never overwrite ASR output.
class RecordingNotes {
  const RecordingNotes([this._values = const {}]);
  final Map<String, Object?> _values;
  Map<String, Object?> toJson() => _values;
  String? get title => _values['title'] as String?;
  String speaker(int id) =>
      _values['speaker/$id'] as String? ?? F('i18n.quick_speaker_number', [id]);
  String speakers(List<int> ids) => ids.map(speaker).join(' / ');
  String edited(String key, String raw) => _values[key] as String? ?? raw;
  static String editKey(String version, int index, int start, String text) =>
      'edit/$version/$index/$start/${sha256.convert(utf8.encode(text))}';
  Map<int, String> get marks => {
    for (final e in _values.entries)
      if (e.key.startsWith('mark/') && int.tryParse(e.key.substring(5)) != null)
        int.parse(e.key.substring(5)): e.value as String,
  };
  factory RecordingNotes.read(Map<String, dynamic>? data) => RecordingNotes({
    if (data != null)
      for (final e in data.entries)
        if (e.value is String) e.key: e.value,
  });
}
