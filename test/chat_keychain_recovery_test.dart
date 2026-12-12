import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mulit_ai_flutter/chat/chat_home.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_composer.dart';
import 'package:mulit_ai_flutter/chat/widgets/chat_feature_hints.dart';
import 'package:mulit_ai_flutter/core/app_preferences.dart';
import 'package:mulit_ai_flutter/core/apple_purchases.dart';
import 'package:mulit_ai_flutter/core/chat_draft.dart';
import 'package:mulit_ai_flutter/core/data.dart';

import 'sqflite_stub.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(useSqflitePluginFactory);

  testWidgets('only iOS interaction-not-allowed errors defer key reads', (
    tester,
  ) async {
    expect(
      ChatStore.isKeychainLocked(PlatformException(code: '-25308')),
      isTrue,
    );
    expect(
      ChatStore.isKeychainLocked(
        PlatformException(code: 'other', details: -25293, message: '-25308'),
      ),
      isFalse,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'locked voice key keeps drafts usable and recovers on unlock and resume',
    (tester) async {
      final root = await tester.runAsync(
        () => Directory.systemTemp.createTemp('keychain-chat-'),
      );
      addTearDown(() => root!.delete(recursive: true));
      const service = VoiceProviderConfig(
        id: 'test',
        name: 'Voice',
        protocol: VoiceProtocol.openAi,
        baseUrl: 'https://example.com/v1',
        asrModel: '',
        ttsModel: 'test',
        voice: 'voice',
      );
      installEmptyDatabaseStub(
        settings: {
          'voice_providers': jsonEncode([service.toJson()]),
          'voice_tts_id': service.id,
          chatDraftKey(): const ChatDraft(text: 'saved draft').encode(),
        },
      );
      final preferences = AppPreferences.instance;
      final previous = preferences.autoReadReplies;
      preferences.autoReadReplies = true;
      addTearDown(() => preferences.autoReadReplies = previous);
      final messenger = tester.binding.defaultBinaryMessenger;
      const secure = 'plugins.it_nomads.com/flutter_secure_storage';
      const events = '$secure/events';
      void mock(String name, Future<Object?> Function(MethodCall) handler) {
        messenger.setMockMethodCallHandler(MethodChannel(name), handler);
      }

      for (final channel in [
        'xyz.luan/audioplayers.global',
        'xyz.luan/audioplayers.global/events',
        'com.llfbandit.record/messages',
        'between_models/companion_install',
        'between_models/watch_updates',
        'between_models/incoming_share',
        events,
      ]) {
        mock(channel, (_) async => null);
      }
      mock('xyz.luan/audioplayers', (call) async {
        if (call.method == 'create') {
          mock(
            "xyz.luan/audioplayers/events/${(call.arguments as Map)['playerId']}",
            (_) async => null,
          );
        }
        return null;
      });
      mock('plugins.flutter.io/path_provider', (_) async => root!.path);
      var locked = true;
      var reads = 0;
      mock(secure, (call) async {
        expectSync(call.method, 'read');
        reads++;
        if (locked) {
          throw PlatformException(
            code: 'Unexpected security result code',
            details: -25308,
            message: 'User interaction is not allowed.',
          );
        }
        return 'test-only';
      });
      var ready = 0;
      await tester.pumpWidget(
        MaterialApp(home: ChatHome(onReady: () => ready++)),
      );
      for (var i = 0; i < 40 && ready == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(ready, 1);
      expect(reads, greaterThan(0));
      expect(find.textContaining('PlatformException'), findsNothing);
      expect(find.textContaining('-25308'), findsNothing);
      expect(
        tester
            .widget<ChatFeatureHints>(find.byType(ChatFeatureHints))
            .readAloud,
        isFalse,
      );
      final field = find.descendant(
        of: find.byType(ChatComposer),
        matching: find.byType(CupertinoTextField),
      );
      expect(
        tester.widget<CupertinoTextField>(field).controller!.text,
        'saved draft',
      );
      await tester.enterText(field, 'still editing');
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      Future<void> drainStorage() async {
        // sqflite dispatches plugin operations outside the fake clock.
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
      }

      await drainStorage();
      final attempts = reads;
      await tester.pump(const Duration(seconds: 5));
      await drainStorage();
      expect(reads, attempts);
      locked = false;

      await messenger.handlePlatformMessage(
        events,
        const StandardMethodCodec().encodeSuccessEnvelope(true),
        (_) {},
      );
      await tester.pump();
      await drainStorage();
      expect(
        tester
            .widget<ChatFeatureHints>(find.byType(ChatFeatureHints))
            .readAloud,
        isTrue,
      );

      // A watch update can reload the page while the phone is locked.
      locked = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await messenger.handlePlatformMessage(
        'between_models/watch_updates',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('changed'),
        ),
        (_) {},
      );
      await drainStorage();
      expect(
        tester
            .widget<ChatFeatureHints>(find.byType(ChatFeatureHints))
            .readAloud,
        isFalse,
      );
      locked = false;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await drainStorage();
      expect(
        tester
            .widget<ChatFeatureHints>(find.byType(ChatFeatureHints))
            .readAloud,
        isTrue,
      );
      expect(
        tester.widget<CupertinoTextField>(field).controller!.text,
        'still editing',
      );
      expect(ready, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      ApplePurchases.instance.dispose();
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
