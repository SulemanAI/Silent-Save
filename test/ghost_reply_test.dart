import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/models/message_model.dart';
import 'package:silentsave/screens/conversation_screen.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:silentsave/services/notification_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  const notifChannel = MethodChannel('com.silentsave/notifications');

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifChannel, (call) async {
      switch (call.method) {
        case 'getMediaQueue':
        case 'getPendingNotifications':
          return <dynamic>[];
        case 'requestNlsRebind':
          return true;
        default:
          return null;
      }
    });
    // Initialize singleton in root zone and stop its background poll timer
    // so FakeAsync widget tests do not inherit a pending periodic timer.
    NotificationService.instance.dispose();
  });

  tearDownAll(() {
    NotificationService.instance.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifChannel, null);
  });

  Future<void> waitForFinder(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      if (finder.evaluate().isNotEmpty) return;
    }
  }

  setUp(() async {
    final db = await DatabaseHelper.instance.database;
    await db.delete('messages');
  });

  group('Ghost Reply model and DatabaseHelper', () {
    test('MessageModel round-trips isOutgoing and defaults to false', () {
      final incoming = MessageModel.fromMap({
        'id': 1,
        'sender': 'Farhan',
        'message': 'Hi',
        'app': 'com.whatsapp',
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });
      expect(incoming.isOutgoing, isFalse);
      expect(incoming.toMap()['isOutgoing'], 0);

      final outgoing = MessageModel(
        id: 2,
        sender: 'Farhan',
        senderName: 'You',
        message: 'On my way!',
        app: 'com.whatsapp',
        timestamp: DateTime.now(),
        isRead: true,
        isOutgoing: true,
      );
      final mapped = outgoing.toMap();
      expect(mapped['isOutgoing'], 1);
      expect(MessageModel.fromMap(mapped).isOutgoing, isTrue);
    });

    test('DatabaseHelper persists isOutgoing and exposes lastIsOutgoing in conversations', () async {
      final t1 = DateTime.now().subtract(const Duration(minutes: 2));
      final t2 = DateTime.now().subtract(const Duration(minutes: 1));

      await DatabaseHelper.instance.insertMessage(
        MessageModel(
          sender: 'Farhan',
          senderName: 'Farhan',
          message: 'Sab kheryta?',
          app: 'com.whatsapp',
          timestamp: t1,
          isRead: true,
        ),
      );
      await DatabaseHelper.instance.insertMessage(
        MessageModel(
          sender: 'Farhan',
          senderName: 'You',
          message: 'Haan sab theek!',
          app: 'com.whatsapp',
          timestamp: t2,
          isRead: true,
          isOutgoing: true,
        ),
      );

      final msgs = await DatabaseHelper.instance.getMessagesBySender('Farhan');
      expect(msgs.length, 2);
      expect(msgs.first.isOutgoing, isTrue);
      expect(msgs.first.message, 'Haan sab theek!');
      expect(msgs.last.isOutgoing, isFalse);

      final conversations = await DatabaseHelper.instance.getConversations();
      expect(conversations.length, 1);
      expect(conversations.first['lastIsOutgoing'], 1);
      expect(conversations.first['unreadCount'], 0);
    });
  });

  group('ConversationScreen Ghost Reply UI', () {
    testWidgets('shows locked footer when no notification reply token exists', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await DatabaseHelper.instance.insertMessage(
          MessageModel(
            sender: 'Farhan',
            senderName: 'Farhan',
            message: 'Aslam walikum',
            app: 'com.whatsapp',
            timestamp: DateTime.now(),
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: ConversationScreen(
            sender: 'Farhan',
            app: 'com.whatsapp',
            canGhostReplyOverride: (app, sender) async => {'available': false},
          ),
        ),
      );
      await waitForFinder(tester, find.text('Aslam walikum'));

      expect(tester.takeException(), isNull);
      expect(
        find.text('Ghost Reply unlocks when a new notification arrives'),
        findsOneWidget,
      );
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('sends Ghost Reply, clears input, renders outgoing bubble, and handles expiry', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await DatabaseHelper.instance.insertMessage(
          MessageModel(
            sender: 'Farhan',
            senderName: 'Farhan',
            message: 'Or gar pay sab kheryta',
            app: 'com.whatsapp',
            timestamp: DateTime.now().subtract(const Duration(seconds: 30)),
          ),
        );
      });

      String? sentApp;
      String? sentSender;
      String? sentMsg;
      var nextSendStatus = 'sent';

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: ConversationScreen(
            sender: 'Farhan',
            app: 'com.whatsapp',
            canGhostReplyOverride: (app, sender) async => {'available': true},
            sendGhostReplyOverride: (app, sender, message) async {
              sentApp = app;
              sentSender = sender;
              sentMsg = message;
              if (nextSendStatus == 'sent') {
                return {'success': true, 'status': 'sent'};
              }
              return {'success': false, 'status': nextSendStatus};
            },
          ),
        ),
      );
      await waitForFinder(tester, find.text('Or gar pay sab kheryta'));
      await waitForFinder(tester, find.text('Ghost Reply ready • Stays offline'));

      expect(tester.takeException(), isNull);
      expect(find.text('Ghost Reply ready • Stays offline'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'On my way!');
      await tester.tap(find.byIcon(Icons.send_rounded));
      await waitForFinder(tester, find.text('On my way!'));

      expect(sentApp, 'com.whatsapp');
      expect(sentSender, 'Farhan');
      expect(sentMsg, 'On my way!');
      expect(find.text('On my way!'), findsOneWidget);
      expect(find.byIcon(Icons.visibility_off_rounded), findsOneWidget);

      // Simulate expired PendingIntent on next reply
      nextSendStatus = 'expired';
      await tester.enterText(find.byType(TextField), 'Second reply');
      await tester.tap(find.byIcon(Icons.send_rounded));
      await waitForFinder(
        tester,
        find.text('Ghost Reply unlocks when a new notification arrives'),
      );

      expect(
        find.text(
          'Reply session expired — waiting for next notification from this chat.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Ghost Reply unlocks when a new notification arrives'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
