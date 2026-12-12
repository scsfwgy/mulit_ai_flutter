import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/core/data.dart';
import 'package:mulit_ai_flutter/recording/quick_recording_summary.dart';

void main() {
  test(
    'summary accepts complete responses and retries truncated output',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <Map<String, dynamic>>[];
      server.listen((request) async {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        requests.add(body);
        final truncated = requests.length == 1;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'finish_reason': truncated ? 'length' : 'stop',
                'message': {
                  'role': 'assistant',
                  'content': truncated ? 'Partial' : 'Complete summary',
                },
              },
            ],
          }),
        );
        await request.response.close();
      });
      final provider = ProviderConfig(
        id: 1,
        name: 'Fixture',
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        model: 'test',
        protocol: ApiProtocol.openAi,
      );

      await expectLater(
        summarizeQuickRecording(
          transcript: 'Recording text',
          instructions: 'Meeting minutes, by topic.',
          provider: provider,
          model: provider.model,
          apiKey: 'local-fixture',
          canceled: () => false,
          clientChanged: (_) {},
        ),
        completion('Complete summary'),
      );
      for (final request in requests) {
        final messages = request['messages'] as List;
        expect(messages.first['role'], 'system');
        expect(messages.first['content'], contains('Meeting minutes, by topic.'));
        expect(messages.last['content'], 'Recording text');
      }
      expect(requests.map((body) => body['max_tokens']), [4096, 8192]);
      expect(requests.every((body) => body['stream'] == false), isTrue);
    },
  );
}
