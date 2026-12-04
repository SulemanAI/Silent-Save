import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/screens/chat_info_screen.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'ChatInfoScreen renders narrow layout with 1.25x text scale without RenderFlex overflow',
    (tester) async {
      const group = 'Gossips 2.O';

      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        await db.delete('messages');
        await db.delete('media_attachments');

        final now = DateTime.now();
        final yesterday = DateTime(now.year, now.month, now.day, 15, 30)
            .subtract(const Duration(days: 1))
            .millisecondsSinceEpoch;
        final today = now.millisecondsSinceEpoch;

        final members = [
          ('You', 12, today),
          ('Pink Panther', 8, yesterday),
          ('Hammad (DSU-AI)', 6, yesterday),
          ('Abdul Basit (AI-DSU)', 4, yesterday),
          ('Maira', 3, yesterday),
          ('AMMAR (DSU-AI)', 2, yesterday),
          ('A Very Long Member Name That Would Overflow Tight Rows', 2, yesterday),
        ];

        int offset = 0;
        for (final (name, count, ts) in members) {
          for (int i = 0; i < count; i++) {
            offset += 1000;
            await db.insert('messages', {
              'sender': group,
              'message': 'Message $i from $name about assignment',
              'app': 'com.whatsapp',
              'timestamp': ts + offset,
              'isDeleted': 0,
              'isRead': 1,
              'senderName': name,
              'isGroupChat': 1,
              'avatarPath': null,
              'mediaPath': null,
              'isSaved': 0,
            });
          }
        }
      });

      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final capturedErrors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        capturedErrors.add(details);
        oldOnError?.call(details);
      };
      addTearDown(() {
        FlutterError.onError = oldOnError;
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          builder: (context, child) {
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.25),
              ),
              child: child!,
            );
          },
          home: const ChatInfoScreen(
            sender: group,
            app: 'com.whatsapp',
            isGroupChat: true,
          ),
        ),
      );

      // Wait for async SQLite queries in initState without hanging pumpAndSettle on spinner.
      for (int i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
        if (find.text('Members Breakdown').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.text('Members Breakdown'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('A Very Long Member Name That Would Overflow Tight Rows'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      // Tap the long-named member row (already scrolled into view) to verify
      // the active-sender banner and filtered headers with an ultra-long name.
      await tester.tap(
        find.text('A Very Long Member Name That Would Overflow Tight Rows').first,
      );
      for (int i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
        if (find.text('In Chat').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.text('In Chat'), findsOneWidget);
      final detailsSummary = capturedErrors
          .map((e) => '${e.exceptionAsString()}\n${e.context}\n${e.informationCollector?.call().map((n) => n.toDescription()).join('\n') ?? ''}')
          .join('\n===\n');
      expect(capturedErrors, isEmpty, reason: detailsSummary);
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
