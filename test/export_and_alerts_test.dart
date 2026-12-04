import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:silentsave/models/message_model.dart';
import 'package:silentsave/services/chat_export_service.dart';
import 'package:silentsave/services/keyword_alert_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.silentsave/notifications');
  late List<MethodCall> methodCalls;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    methodCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          methodCalls.add(call);
          return true;
        });

    await KeywordAlertService.instance.setAlertsEnabled(true);
    final existing = await KeywordAlertService.instance.getRules(reload: true);
    for (final rule in List<KeywordAlertRule>.from(existing)) {
      await KeywordAlertService.instance.deleteRule(rule.id);
    }
    await KeywordAlertService.instance.clearHits();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('ChatExportService', () {
    test('generateTxtExport writes chronological transcript and media refs', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'silentsave_txt_export_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaFile = File('${tempDir.path}/photo_1.jpg');
      await mediaFile.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);

      final messages = [
        MessageModel(
          sender: 'Alice',
          senderName: 'Alice',
          message: 'Second message',
          app: 'WhatsApp',
          timestamp: DateTime(2026, 11, 22, 10, 5),
          mediaPath: mediaFile.path,
        ),
        MessageModel(
          sender: 'Alice',
          senderName: 'Alice',
          message: 'First message',
          app: 'WhatsApp',
          timestamp: DateTime(2026, 11, 22, 10, 0),
        ),
      ];

      final txtFile = await ChatExportService.instance.generateTxtExport(
        sender: 'Alice',
        app: 'WhatsApp',
        messages: messages,
        outputDir: tempDir,
      );

      expect(await txtFile.exists(), isTrue);
      final content = await txtFile.readAsString();
      final firstIdx = content.indexOf('First message');
      final secondIdx = content.indexOf('Second message');
      expect(firstIdx, greaterThan(-1));
      expect(secondIdx, greaterThan(firstIdx));
      expect(content, contains('photo_1.jpg'));
      expect(content, contains('Alice'));
      expect(content, contains('[22/Nov/26 10:00:00]'));
      expect(content, contains('[22/Nov/26 10:05:00]'));
      expect(content, isNot(contains('2026-11-22')));
    });

    test('generatePdfExport embeds valid JPEG XObject with dimensions', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'silentsave_pdf_export_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      // Minimal valid JPEG containing SOI + APP0 + 2x2 grayscale SOF0 + EOI.
      final jpegBytes = <int>[
        0xFF, 0xD8, // SOI
        0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00,
        0x00, 0x01, 0x00, 0x01, 0x00, 0x00, // APP0 JFIF
        0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x02, 0x00, 0x02, 0x01, 0x01, 0x11,
        0x00, // SOF0: 8-bit, height=2, width=2, 1 component
        0xFF, 0xD9, // EOI
      ];
      final imageFile = File('${tempDir.path}/sample.jpg');
      await imageFile.writeAsBytes(jpegBytes);

      final messages = [
        MessageModel(
          sender: 'Bob',
          senderName: 'Bob',
          message: 'Check out this photo',
          app: 'Instagram',
          timestamp: DateTime(2026, 11, 22, 14, 30),
          mediaPath: imageFile.path,
        ),
      ];

      final pdfFile = await ChatExportService.instance.generatePdfExport(
        sender: 'Bob',
        app: 'Instagram',
        messages: messages,
        embedImages: true,
        outputDir: tempDir,
      );

      expect(await pdfFile.exists(), isTrue);
      final bytes = await pdfFile.readAsBytes();
      final pdfText = latin1.decode(bytes);
      expect(pdfText.startsWith('%PDF-1.4'), isTrue);
      expect(pdfText.trimRight().endsWith('%%EOF'), isTrue);
      expect(pdfText, contains('/DCTDecode'));
      expect(pdfText, contains('/Width 2'));
      expect(pdfText, contains('/Height 2'));
      expect(pdfText, contains('[22/Nov/26 14:30]'));
      expect(pdfText, isNot(contains('2026-11-22')));
    });

    test(
      'deduplicates +-2s duplicate messages, merges mediaPath, and excludes deleted messages',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'silentsave_dedup_export_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final baseTime = DateTime(2026, 11, 22, 12, 0, 0);
        final mediaFile = File('${tempDir.path}/dedup_photo.jpg');
        await mediaFile.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);

        final messages = [
          MessageModel(
            sender: 'Alice',
            senderName: 'Alice',
            message: 'Photo caption',
            app: 'WhatsApp',
            timestamp: baseTime,
          ),
          MessageModel(
            sender: 'Alice',
            senderName: 'Alice',
            message: 'Photo caption',
            app: 'WhatsApp',
            timestamp: baseTime.add(const Duration(milliseconds: 1500)),
            mediaPath: mediaFile.path,
          ),
          MessageModel(
            sender: 'Alice',
            senderName: 'Alice',
            message: 'Deleted secret',
            app: 'WhatsApp',
            timestamp: baseTime.add(const Duration(seconds: 5)),
            isDeleted: true,
          ),
        ];

        final deduped = ChatExportService.instance.deduplicateMessages(messages);
        expect(deduped.length, 1);
        expect(deduped.first.mediaPath, mediaFile.path);

        final txtFile = await ChatExportService.instance.generateTxtExport(
          sender: 'Alice',
          app: 'WhatsApp',
          messages: messages,
          outputDir: tempDir,
        );
        final txtContent = await txtFile.readAsString();
        expect('Photo caption'.allMatches(txtContent).length, 1);
        expect(txtContent, isNot(contains('Deleted secret')));
        expect(txtContent, contains('dedup_photo.jpg'));

        final pdfFile = await ChatExportService.instance.generatePdfExport(
          sender: 'Alice',
          app: 'WhatsApp',
          messages: messages,
          embedImages: false,
          outputDir: tempDir,
        );
        final pdfText = latin1.decode(await pdfFile.readAsBytes());
        expect('Photo caption'.allMatches(pdfText).length, 1);
        expect(pdfText, isNot(contains('Deleted secret')));
      },
    );
  });

  group('KeywordAlertService', () {
    test('rule CRUD supports add, toggle, and delete', () async {
      final rule = await KeywordAlertService.instance.addRule(
        pattern: 'urgent',
        matchType: 'keyword',
        appFilter: 'all',
      );

      var rules = await KeywordAlertService.instance.getRules(reload: true);
      expect(rules.length, 1);
      expect(rules.first.enabled, isTrue);
      expect(rules.first.pattern, 'urgent');

      await KeywordAlertService.instance.toggleRule(rule.id, false);
      rules = await KeywordAlertService.instance.getRules(reload: true);
      expect(rules.first.enabled, isFalse);

      await KeywordAlertService.instance.deleteRule(rule.id);
      rules = await KeywordAlertService.instance.getRules(reload: true);
      expect(rules, isEmpty);
    });

    test('matches keyword, contact, respects appFilter, and records hits', () async {
      await KeywordAlertService.instance.addRule(
        pattern: 'invoice',
        matchType: 'keyword',
        appFilter: 'whatsapp',
      );
      await KeywordAlertService.instance.addRule(
        pattern: 'Boss',
        matchType: 'contact',
        appFilter: 'all',
      );

      // Should NOT match keyword rule on Instagram (appFilter = whatsapp).
      final igNonContact = await KeywordAlertService.instance.evaluateMessage(
        sender: 'Vendor',
        senderName: 'Vendor',
        message: 'Here is the invoice',
        app: 'Instagram',
        timestampMs: 1700000001000,
      );
      expect(igNonContact, isEmpty);

      // SHOULD match keyword rule on WhatsApp and trigger native notification.
      final waKeyword = await KeywordAlertService.instance.evaluateMessage(
        sender: 'Accountant',
        senderName: 'Accountant',
        message: 'Please check INVOICE #42',
        app: 'WhatsApp',
        timestampMs: 1700000002000,
      );
      expect(waKeyword.length, 1);
      expect(waKeyword.first.pattern, 'invoice');

      // SHOULD match contact rule on Instagram.
      final igContact = await KeywordAlertService.instance.evaluateMessage(
        sender: 'Big Boss',
        senderName: 'Big Boss',
        message: 'Call me later',
        app: 'Instagram',
        timestampMs: 1700000003000,
      );
      expect(igContact.length, 1);
      expect(igContact.first.pattern, 'Boss');

      // Identical duplicate timestamp+sender+message should still match rule
      // evaluation, while deduplication prevents extra hit history entries or notifications.
      final dup = await KeywordAlertService.instance.evaluateMessage(
        sender: 'Accountant',
        senderName: 'Accountant',
        message: 'Please check INVOICE #42',
        app: 'WhatsApp',
        timestampMs: 1700000002000,
      );
      expect(dup.length, 1);

      final hits = await KeywordAlertService.instance.getHits(reload: true);
      expect(hits.length, 2);

      final nativeNotifCalls = methodCalls
          .where((c) => c.method == 'showKeywordAlertNotification')
          .toList();
      expect(nativeNotifCalls.length, 2);

      await KeywordAlertService.instance.clearHits();
      expect(await KeywordAlertService.instance.getHits(reload: true), isEmpty);
    });
  });
}
