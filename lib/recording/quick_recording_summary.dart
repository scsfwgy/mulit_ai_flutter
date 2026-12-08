import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/voice/voice_audio.dart';
import 'package:mulit_ai_flutter/voice/voice_client.dart';

String quickRecordingSummaryFingerprint(
  QuickRecording recording,
  int startMs,
  int endMs,
  RecordingTextVersion version,
) {
  final rows = [
    for (final part in recording.parts)
      if (part.offsetMs < endMs &&
          part.endMs > startMs &&
          (part.textForSummary(version)?.trim().isNotEmpty ?? false))
        [part.index, part.textForSummary(version)!.trim()],
  ];
  return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
}

bool isQuickRecordingSummaryOutdated(
  QuickRecording recording,
  QuickRecordingSummary summary,
  RecordingTextVersion activeVersion,
) {
  final fingerprint = summary.fingerprint;
  if (fingerprint == null || fingerprint.isEmpty) return false;
  if (quickRecordingSummaryFingerprint(
        recording,
        summary.startMs,
        summary.endMs,
        summary.version,
      ) !=
      fingerprint) {
    return true;
  }
  if (activeVersion != summary.version) {
    final hasActiveText = recording.parts.any(
      (part) =>
          part.offsetMs < summary.endMs &&
          part.endMs > summary.startMs &&
          (part.text(activeVersion)?.trim().isNotEmpty ?? false),
    );
    if (hasActiveText &&
        quickRecordingSummaryFingerprint(
              recording,
              summary.startMs,
              summary.endMs,
              activeVersion,
            ) !=
            fingerprint) {
      return true;
    }
  }
  return false;
}

List<String> quickRecordingSummaryChunks(String transcript) {
  const limit = 3000;
  final chunks = <String>[];
  final part = StringBuffer();
  var length = 0;
  for (final rune in transcript.runes) {
    part.writeCharCode(rune);
    length++;
    if (length == limit) {
      chunks.add(part.toString());
      part.clear();
      length = 0;
    }
  }
  if (part.isNotEmpty) chunks.add(part.toString());
  return chunks;
}

Future<String> summarizeQuickRecording({
  required String transcript,
  required ProviderConfig provider,
  required String model,
  required String apiKey,
  required bool Function() canceled,
  required void Function(ModelApiClient? client) clientChanged,
}) async {
  Future<String> request(String content, {required bool intermediate}) =>
      _requestRecordingText(
        content: content,
        prompt: intermediate
            ? 'i18n.quick_recording_intermediate_prompt'
            : 'i18n.quick_recording_summary_prompt',
        maxTokens: intermediate ? 640 : 1500,
        provider: provider,
        model: model,
        apiKey: apiKey,
        canceled: canceled,
        clientChanged: clientChanged,
      );

  var chunks = quickRecordingSummaryChunks(transcript);
  while (chunks.length > 1) {
    final distilled = <String>[];
    for (final chunk in chunks) {
      final extraction = await request(chunk, intermediate: true);
      // Keep each reduction round strictly smaller even if the provider ignores its length instruction.
      distilled.add(String.fromCharCodes(extraction.runes.take(950)));
    }
    chunks = quickRecordingSummaryChunks(distilled.join('\n\n'));
  }
  if (chunks.isEmpty) {
    throw ApiException(T('i18n.quick_recording_no_text_in_range'));
  }
  return request(chunks.single, intermediate: false);
}

Future<String> _requestRecordingText({
  required String content,
  required String prompt,
  required int maxTokens,
  required ProviderConfig provider,
  required String model,
  required String apiKey,
  required bool Function() canceled,
  required void Function(ModelApiClient? client) clientChanged,
}) async {
  if (canceled()) throw ApiException(T('i18n.reply_stopped'));
  final client = ModelApiClient(provider, apiKey);
  clientChanged(client);
  final answer = StringBuffer();
  try {
    final input = ChatMessage(
      id: 0,
      topicId: 0,
      role: 'user',
      content: content,
      createdAt: 0,
    );
    await for (final delta in client.streamReply(
      [input],
      model,
      systemPrompt: T(prompt),
      maxTokens: maxTokens,
      requireComplete: true,
    )) {
      answer.write(delta);
    }
    if (canceled()) throw ApiException(T('i18n.reply_stopped'));
    final text = answer.toString().trim();
    if (text.isEmpty) {
      throw ApiException(T('i18n.quick_recording_summary_failed'));
    }
    return text;
  } finally {
    clientChanged(null);
  }
}

Map<int, String> parseRecordingCorrections(
  String response,
  List<int> expected,
) {
  final text = response
      .trim()
      .replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '')
      .replaceFirst(RegExp(r'\s*```$'), '');
  final decoded = jsonDecode(text);
  if (decoded is! Map || decoded['parts'] is! List) {
    throw const FormatException('correction output is not a list');
  }
  final rows = decoded['parts'] as List;
  if (rows.length != expected.length) {
    throw const FormatException('correction changed clip count');
  }
  final corrected = <int, String>{};
  for (final (index, row) in rows.indexed) {
    if (row is! Map ||
        row['id'] != expected[index] ||
        row['text'] is! String ||
        (row['text'] as String).trim().isEmpty) {
      throw const FormatException('correction changed clip identity');
    }
    corrected[expected[index]] = (row['text'] as String).trim();
  }
  return corrected;
}

Future<void> correctQuickRecording({
  required List<QuickRecordingPart> parts,
  required ProviderConfig provider,
  required String model,
  required String apiKey,
  required bool Function() canceled,
  required void Function(ModelApiClient? client) clientChanged,
  required Future<void> Function(Map<int, String>) save,
}) async {
  final batch = <QuickRecordingPart>[];
  var length = 0;
  Future<void> flush() async {
    if (batch.isEmpty || canceled()) return;
    final input = [
      for (final part in batch)
        {
          'id': part.index,
          'start_ms': part.offsetMs,
          'end_ms': part.endMs,
          'text': part.transcript,
        },
    ];
    final response = await _requestRecordingText(
      content: jsonEncode(input),
      prompt: 'i18n.quick_correction_prompt',
      maxTokens: 2800,
      provider: provider,
      model: model,
      apiKey: apiKey,
      canceled: canceled,
      clientChanged: clientChanged,
    );
    if (canceled()) return;
    await save(
      parseRecordingCorrections(
        response,
        batch.map((part) => part.index).toList(),
      ),
    );
    batch.clear();
    length = 0;
  }

  for (final part in parts) {
    final next = part.transcript?.runes.length ?? 0;
    if (next == 0) continue;
    if (batch.isNotEmpty && length + next > 1300) await flush();
    if (canceled()) return;
    batch.add(part);
    length += next;
  }
  await flush();
}

Future<void> cloudTranscribeQuickRecording({
  required List<QuickRecordingPart> parts,
  required VoiceProviderConfig voice,
  required String apiKey,
  required Future<Uint8List?> Function(int index) loadPcm,
  required bool Function() canceled,
  required void Function(VoiceClient? client) clientChanged,
  required void Function(int completed, int total) onProgress,
  required Future<void> Function(Map<int, String>) save,
  Future<void> Function(int index)? saveFailure,
  VoiceClient Function(VoiceProviderConfig voice, String apiKey)? clientFactory,
}) async {
  final targets = parts
      .where((part) => part.hasAudio && !part.isPureSilence)
      .toList();
  if (targets.isEmpty) {
    throw VoiceException(T('i18n.quick_cloud_no_audio'));
  }
  var done = 0;
  onProgress(0, targets.length);
  for (final part in targets) {
    if (canceled()) throw ApiException(T('i18n.reply_stopped'));
    late String text;
    try {
      final pcm = await loadPcm(part.index);
      if (canceled()) throw ApiException(T('i18n.reply_stopped'));
      if (pcm == null || pcm.isEmpty) {
        throw VoiceException(T('i18n.no_audio_captured_check'));
      }
      final client = (clientFactory ?? VoiceClient.new)(voice, apiKey);
      clientChanged(client);
      try {
        text = await client.transcribe(pcm16VoiceWav(pcm));
      } on VoiceException catch (error) {
        if (error.message != T('i18n.no_usable_speech_was_detected')) rethrow;
        text = '';
      } finally {
        clientChanged(null);
        client.close();
      }
    } on Exception {
      if (!canceled()) await saveFailure?.call(part.index);
      rethrow;
    }
    if (canceled()) throw ApiException(T('i18n.reply_stopped'));
    await save({part.index: text});
    done++;
    onProgress(done, targets.length);
  }
}
