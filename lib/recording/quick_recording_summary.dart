import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/api/tool_call.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_timeline.dart';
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
  String instructions = "",
  required ProviderConfig provider,
  required String model,
  required String apiKey,
  required bool Function() canceled,
  required void Function(ModelApiClient? client) clientChanged,
}) async {
  Future<String> request(String content, {required bool intermediate}) async {
    final prompt = intermediate
        ? 'i18n.quick_recording_intermediate_prompt'
        : 'i18n.quick_recording_summary_prompt';
    Future<String> send(int budget) => _requestRecordingText(
      content: content,
      prompt: [T(prompt), if (instructions.isNotEmpty) instructions].join("\n"),
      maxTokens: budget,
      provider: provider,
      model: model,
      apiKey: apiKey,
      canceled: canceled,
      clientChanged: clientChanged,
    );
    try {
      try {
        return await send(4096);
      } on ModelTurnException catch (error) {
        if (error.code != 'output_limit' || canceled()) rethrow;
        return await send(8192);
      }
    } on ModelTurnException catch (error) {
      throw ApiException(
        T(switch (error.code) {
          'empty_response' => 'i18n.the_service_returned_no_text',
          'output_limit' => 'i18n.quick_summary_output_limit',
          'refused' => 'i18n.quick_summary_refused',
          'provider_interrupted' => 'i18n.the_model_reply_did',
          _ => 'i18n.the_service_returned_invalid_data',
        }),
        kind: ApiErrorKind.model,
      );
    }
  }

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
  try {
    final turn = await client.toolTurn(
      model: model,
      systemPrompt: T(prompt),
      messages: [
        {'role': 'user', 'content': content},
      ],
      tools: const [],
      allowTools: false,
      outputTokens: maxTokens,
    );
    if (canceled()) throw ApiException(T('i18n.reply_stopped'));
    if (turn.calls.isNotEmpty) {
      throw const ModelTurnException('invalid_response');
    }
    return turn.text;
  } finally {
    client.cancel();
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
  void Function(int completed, int total)? onProgress,
}) async {
  final eligible = [
    for (final part in parts)
      if (part.correctionSource case final String source) (part, source),
  ];
  final pending = eligible
      .where((entry) => entry.$1.corrected == null)
      .toList();
  final targets = pending.isEmpty ? eligible : pending;
  final batch = <(QuickRecordingPart, String)>[];
  var completed = 0;
  var length = 0;
  onProgress?.call(completed, targets.length);

  Future<String> request(String content, int maxTokens) =>
      _requestRecordingText(
        content: content,
        prompt: 'i18n.quick_correction_prompt',
        maxTokens: maxTokens,
        provider: provider,
        model: model,
        apiKey: apiKey,
        canceled: canceled,
        clientChanged: clientChanged,
      );

  Future<void> flush() async {
    if (batch.isEmpty || canceled()) return;
    final input = jsonEncode([
      for (final (part, source) in batch)
        {
          'id': part.index,
          'start_ms': part.offsetMs,
          'end_ms': part.endMs,
          'text': source,
        },
    ]);
    ApiException failure(String reason) => ApiException(
      F('i18n.quick_correction_batch_error', [
        model,
        formatRecordingDuration(batch.first.$1.offsetMs),
        formatRecordingDuration(batch.last.$1.endMs),
        reason,
      ]),
    );
    late Map<int, String> corrected;
    try {
      String response;
      try {
        response = await request(input, 4096);
      } on ModelTurnException catch (error) {
        if (error.code != 'output_limit' || canceled()) rethrow;
        response = await request(input, 8192);
      }
      corrected = parseRecordingCorrections(response, [
        for (final (part, _) in batch) part.index,
      ]);
    } on ModelTurnException catch (error) {
      throw failure(
        T(switch (error.code) {
          'empty_response' => 'i18n.quick_correction_no_output',
          'output_limit' => 'i18n.quick_correction_output_limit',
          'refused' => 'i18n.quick_correction_refused',
          'provider_interrupted' => 'i18n.the_model_reply_did',
          _ => 'i18n.quick_correction_invalid_output',
        }),
      );
    } on FormatException {
      throw failure(T('i18n.quick_correction_invalid_output'));
    } on ApiException catch (error) {
      throw failure(error.message);
    }
    if (canceled()) return;
    await save(corrected);
    completed += corrected.length;
    onProgress?.call(completed, targets.length);
    batch.clear();
    length = 0;
  }

  for (final target in targets) {
    final next = target.$2.runes.length;
    if (batch.isNotEmpty && length + next > 1300) await flush();
    if (canceled()) return;
    batch.add(target);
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

Future<void> transcribeLocalQuickRecording({
  required List<QuickRecordingPart> parts,
  required Future<String?> Function(int index) transcribe,
  required bool Function() canceled,
  required void Function(int completed, int total) onProgress,
  required Future<void> Function(Map<int, String>) save,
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
    final text = (await transcribe(part.index) ?? '').trim();
    if (canceled()) throw ApiException(T('i18n.reply_stopped'));
    await save({part.index: text});
    done++;
    onProgress(done, targets.length);
  }
}
