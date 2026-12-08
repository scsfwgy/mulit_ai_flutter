import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/api/api_client.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_library.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';

QuickRecordingPart _clip(
  int index,
  String text, {
  String? activity,
  String? corrected,
}) => QuickRecordingPart(
  index: index,
  offsetMs: index * 25000,
  durationMs: 25000,
  path: '/fixture.m4a',
  transcript: text,
  corrected: corrected,
  activity: activity == null ? null : [RecordingActivity(0, 25000, activity)],
);

Map<String, Object?> _reply(
  ApiProtocol protocol,
  String? text, {
  bool reachedLimit = false,
}) {
  if (protocol == ApiProtocol.anthropic) {
    return {
      'stop_reason': reachedLimit ? 'max_tokens' : 'end_turn',
      'content': [
        {'type': 'thinking', 'thinking': 'fixture'},
        if (text != null) {'type': 'text', 'text': text},
      ],
    };
  }
  return {
    'choices': [
      {
        'finish_reason': reachedLimit ? 'length' : 'stop',
        'message': {'content': text, 'reasoning_content': 'fixture'},
      },
    ],
  };
}

List<Map<String, dynamic>> _clipsIn(Map<String, dynamic> request) {
  final messages = request['messages'] as List;
  return (jsonDecode(messages.last['content'] as String) as List)
      .cast<Map<String, dynamic>>();
}

Future<void> _runCorrection(
  ApiProtocol protocol,
  List<QuickRecordingPart> clips,
  Map<String, Object?> Function(Map<String, dynamic>) reply,
  Map<int, String> saved,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    final body = jsonDecode(
      await utf8.decoder.bind(request).join(),
    ) as Map<String, dynamic>;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(reply(body)));
    await request.response.close();
  });
  final provider = ProviderConfig(
    id: 1,
    name: 'Fixture',
    baseUrl: 'http://127.0.0.1:${server.port}/v1',
    model: 'fixture-model',
    protocol: protocol,
  );
  await correctQuickRecording(
    parts: clips,
    provider: provider,
    model: provider.model,
    apiKey: 'fixture-only',
    canceled: () => false,
    clientChanged: (_) {},
    save: (batch) async => saved.addAll(batch),
  );
}

void main() {
  for (final protocol in ApiProtocol.values) {
    test(
      'correction reads a complete ${protocol.name} response and retries an explicit output limit',
      () async {
        final requests = <Map<String, dynamic>>[];
        final saved = <int, String>{};
        await _runCorrection(
          protocol,
          [
            _clip(0, 'I.', activity: 'ambient'),
            _clip(1, '.'),
            _clip(2, 'I.', activity: 'speech'),
            _clip(3, '下周三开会', activity: 'ambient'),
            _clip(4, '完成了', corrected: '完成了。'),
            _clip(5, '无声幻听', activity: 'silence'),
          ],
          (request) {
            requests.add(request);
            return requests.length == 1
                ? _reply(protocol, null, reachedLimit: true)
                : _reply(
                    protocol,
                    '{"parts":[{"id":2,"text":"I."},{"id":3,"text":"下周三开会。"}]}',
                  );
          },
          saved,
        );

        expect(requests.map((request) => request['max_tokens']), [4096, 8192]);
        for (final request in requests) {
          expect(request['stream'], false);
          expect(request.containsKey('tools'), false);
          expect(_clipsIn(request).map((clip) => clip['id']), [2, 3]);
        }
        expect(saved, {2: 'I.', 3: '下周三开会。'});
      },
    );
  }

  test('an empty final reply reports the failing range and preserves completed batches', () async {
    final saved = <int, String>{};
    final requests = <Map<String, dynamic>>[];
    await expectLater(
      _runCorrection(
        ApiProtocol.openAi,
        [_clip(0, '共享资料' * 300), _clip(1, '请确认排期' * 40)],
        (request) {
          requests.add(request);
          return requests.length == 1
              ? _reply(
                  ApiProtocol.openAi,
                  '{"parts":[{"id":0,"text":"共享资料。"}]}',
                )
              : _reply(ApiProtocol.openAi, null);
        },
        saved,
      ),
      throwsA(
        isA<ApiException>().having(
          (error) => error.message,
          'model, range and failure',
          allOf(
            contains('fixture-model'),
            contains('0:25–0:50'),
            contains('模型未返回校验正文'),
          ),
        ),
      ),
    );
    expect(saved, {0: '共享资料。'});
    expect(requests.length, 2);
  });
}
