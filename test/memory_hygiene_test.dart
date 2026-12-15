import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:silentsave/services/keyword_alert_service.dart';
import 'package:silentsave/widgets/video_thumbnail_widget.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Multi-process memory hygiene & keyword alert drain', () {
    const channel = MethodChannel('com.silentsave/notifications');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('VideoThumbnailWidget.clearCache clears without throwing', () {
      VideoThumbnailWidget.clearCache();
      expect(true, isTrue);
    });

    test(
      'KeywordAlertService.getHits merges and deduplicates drained native hits',
      () async {
        SharedPreferences.setMockInitialValues({
          KeywordAlertService.prefKeyHits: jsonEncode([
            {
              'ruleId': 'r1',
              'rulePattern': 'urgent',
              'matchType': 'keyword',
              'sender': 'Alice',
              'senderName': 'Alice',
              'message': 'Existing alert hit',
              'app': 'WhatsApp',
              'timestampMs': 1000,
            },
          ]),
        });

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              if (call.method == 'drainNativeKeywordAlertHits') {
                return jsonEncode([
                  {
                    'ruleId': 'r2',
                    'rulePattern': 'otp',
                    'matchType': 'keyword',
                    'sender': 'Bank',
                    'senderName': 'Bank',
                    'message': 'OTP is 1234',
                    'app': 'WhatsApp',
                    'timestampMs': 2000,
                  },
                  // Duplicate of existing entry should be deduplicated cleanly
                  {
                    'ruleId': 'r1',
                    'rulePattern': 'urgent',
                    'matchType': 'keyword',
                    'sender': 'Alice',
                    'senderName': 'Alice',
                    'message': 'Existing alert hit',
                    'app': 'WhatsApp',
                    'timestampMs': 1000,
                  },
                ]);
              }
              return null;
            });

        final hits = await KeywordAlertService.instance.getHits();
        expect(hits.length, 2);
        expect(hits.first.ruleId, 'r2');
        expect(hits.first.message, 'OTP is 1234');
        expect(hits.last.ruleId, 'r1');

        // Persisted into SharedPreferences so subsequent calls retain merged list
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (_) async => '[]');
        final persisted = await KeywordAlertService.instance.getHits();
        expect(persisted.length, 2);
      },
    );
  });
}
