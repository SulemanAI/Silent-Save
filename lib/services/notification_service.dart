import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'dart:io';
import 'database_helper.dart';
import 'encryption_service.dart';
import 'keyword_alert_service.dart';
import '../call_recorder/repositories/call_recording_repository.dart';
import '../models/message_model.dart';
import '../utils/text_sanitizer.dart';
import '../utils/timestamp_matcher.dart';
import '../widgets/video_thumbnail_widget.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';

/// Regex to strip WhatsApp's dynamic unread count suffix from group titles.
/// Matches patterns like: " (5 messages)", " (2 new messages)", " (12 messages)"
/// This is the Dart-side fallback to ensure clean group names even if the
/// native side somehow passes a dirty title.
final RegExp _groupNameCountSuffix = RegExp(
  r'\s*\(\d+\s+(?:new\s+)?messages?\)\s*$',
  caseSensitive: false,
);

/// Clean the group/conversation name by stripping WhatsApp's dynamic
/// " (X messages)" suffix. Prevents fragmented conversations.
String cleanGroupName(String rawTitle) {
  final cleaned = rawTitle.replaceAll(_groupNameCountSuffix, '').trim();
  return cleaned.isNotEmpty ? cleaned : rawTitle.trim();
}

/// NotificationService — the Flutter-side bridge to the native NotificationListener.
/// 
/// HYBRID ARCHITECTURE:
/// - Native NLS writes to a file queue
/// - Native side can also push via MethodChannel when Flutter is in foreground
/// - Flutter polls every 30 seconds as a safety net (only while app is visible)
/// - Also polls on app resume and manual refresh
/// 
/// This hybrid approach prevents missed messages from any single path failing.
class NotificationService with WidgetsBindingObserver {
  static final NotificationService instance = NotificationService._init();
  static const platform = MethodChannel('com.silentsave/notifications');
  
  int _totalProcessed = 0;
  
  // In-memory dedup: LinkedHashSet preserves insertion order for FIFO eviction.
  // This is a fast path — the database has its own dedup as the final safety net.
  final LinkedHashSet<String> _processedNotificationIds = LinkedHashSet<String>();
  static const int _maxProcessedIds = 1000;
  
  // Track whether we're currently checking notifications, to prevent overlapping calls
  bool _isChecking = false;
  
  // Track whether we're currently processing the media queue, to prevent overlapping calls.
  // Media processing involves SQLite reads + file I/O which must never run concurrently.
  bool _isCheckingMedia = false;
  bool _isRefreshing = false;

  // Periodic safety-net poll timer (only while app is in foreground)
  Timer? _pollTimer;
  bool _appInForeground = true;

  /// Notifier that increments whenever new messages are saved to the database.
  /// UI widgets can listen to this to auto-refresh.
  final ValueNotifier<int> newMessageNotifier = ValueNotifier<int>(0);
  
  // Debounce timer for UI notifications.
  // During message bursts (32 notifications at once), calling newMessageNotifier.value++
  // for each item floods the Flutter rendering pipeline (BLASTBufferQueue overflow).
  // Instead we coalesce all updates within 300ms into a single UI refresh.
  Timer? _notifyDebounceTimer;
  
  void _scheduleNotify() {
    _notifyDebounceTimer?.cancel();
    _notifyDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      newMessageNotifier.value++;
    });
  }

  NotificationService._init() {
    debugPrint('[NotificationService] Initializing (hybrid mode)...');
    
    // Register lifecycle observer to check for pending notifications when app resumes
    WidgetsBinding.instance.addObserver(this);
    
    // Listen for direct MethodChannel callbacks from native side
    // This allows native to push notifications directly when Flutter is in foreground
    platform.setMethodCallHandler((call) async {
      try {
        if (call.method == 'onTrimMemory') {
          debugPrint('[NotificationService] onTrimMemory received -> clearing volatile image caches');
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          VideoThumbnailWidget.clearCache();
          return;
        } else if (call.method == 'onNotificationReceived') {
          if (call.arguments is Map && call.arguments['event'] == 'db_updated') {
            if (!_appInForeground) {
              return;
            }
            debugPrint('[NotificationService] db_updated received -> instant UI refresh');
            newMessageNotifier.value++;
            _checkForNewMedia();
            return;
          }
          await _handleNotificationReceived(call.arguments);
        } else if (call.method == 'onNotificationRemoved') {
          await _handleNotificationRemoved(call.arguments);
        }
      } catch (e) {
        debugPrint('[NotificationService] MethodChannel handler error: $e');
      }
    });
    
    // Initial check for any pending notifications accumulated while app was closed
    _checkForNewNotifications();
    
    // Start periodic safety-net poll (every 30 seconds while app is in foreground)
    _startPollTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      debugPrint('[NotificationService] App resumed — checking for pending notifications');
      _appInForeground = true;
      // Trigger UI refresh unconditionally on resume to show any messages
      // that were inserted natively into SQLite while app was backgrounded
      newMessageNotifier.value++;
      // Request NLS rebind in case it was killed by OEM battery optimization
      _requestNlsRebind();
      // Check for any notifications that arrived while app was in background
      _checkForNewNotifications();
      _checkForNewMedia(); // reconcileNoSenderMedia() is called inside _checkForNewMedia
      _checkForCleanup();
      // Restart poll timer
      _startPollTimer();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      _appInForeground = false;
      // Drop image and video thumbnail caches when backgrounded to prevent memory pressure kills
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      VideoThumbnailWidget.clearCache();
      // Stop the poll timer when app is in background — native side handles capture
      _stopPollTimer();
    }
  }

  /// Start periodic safety-net poll timer.
  /// Only active while app is in foreground.
  ///
  /// The native side captures messages and inserts them into SQLite **immediately**
  /// via NativeDatabaseHelper — so this poll is NOT the capture pipeline.
  /// It is only a UI refresh fallback for edge cases where the push event
  /// (notifyFlutterMessageOrMediaUpdated) was missed.
  ///
  /// 5-second interval is sufficient because:
  /// - Instant capture: handled by native NativeDatabaseHelper (no delay)
  /// - Instant UI update: handled by the db_updated MethodChannel push
  /// - This timer: safety net only — a 5s delay in the fallback is acceptable
  ///   and prevents SQLite lock exhaustion that caused the crash.
  void _startPollTimer() {
    _stopPollTimer();
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_appInForeground) {
        _checkForNewNotifications();
        _checkForNewMedia();
      }
    });
  }

  void _stopPollTimer() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// Request the native NotificationListenerService to rebind.
  /// This is called automatically on app resume to handle OEM battery kill scenarios.
  Future<void> _requestNlsRebind() async {
    try {
      await platform.invokeMethod('requestNlsRebind');
    } catch (e) {
      debugPrint('[NotificationService] NLS rebind request failed: $e');
    }
  }

  Future<void> _checkForNewNotifications() async {
    // Prevent overlapping calls (e.g. manual refresh while already checking)
    if (_isChecking) return;
    _isChecking = true;
    
    try {
      final List<dynamic>? results = await platform
          .invokeListMethod('getPendingNotifications')
          .timeout(const Duration(seconds: 8), onTimeout: () {
        debugPrint('[NotificationService] getPendingNotifications timed out');
        return null;
      });
      
      if (results == null || results.isEmpty) return;
      
      debugPrint('[NotificationService] Received ${results.length} pending notifications');
      
      // Collect all valid messages first, then batch-insert into DB
      final messagesToInsert = <MessageModel>[];
      
      for (final result in results) {
        try {
          if (result is! Map) continue;
          
          final String method = (result['method'] as String?) ?? '';
          final String? rawTitle = result['title'] as String?;
          String? text = result['text'] as String?;
          final String? packageName = result['packageName'] as String?;

          // Validate required fields
          if (method.isEmpty || rawTitle == null || rawTitle.trim().isEmpty) continue;

          // Clean and sanitize group name: strip dynamic " (X messages)" suffix
          final String title = sanitizeText(cleanGroupName(rawTitle));

          // Normalize and sanitize text
          if (text != null) {
            text = sanitizeText(text.trim());
            if (text.isEmpty) continue;
          } else {
            continue;
          }
          
          // Skip WhatsApp system, security, and login notifications
          final lowerTitle = title.toLowerCase();
          final lowerText = text.toLowerCase();
          if (lowerTitle.contains('whatsapp login') ||
              lowerTitle.contains('recent login') ||
              lowerTitle.contains('recent whatsapp login') ||
              lowerTitle == 'whatsapp' ||
              lowerTitle == 'whatsapp web' ||
              lowerTitle == 'whatsapp desktop' ||
              lowerText.contains('logged in to whatsapp') ||
              lowerText.contains('log in to whatsapp') ||
              lowerText.contains('checking for new messages') ||
              lowerText.contains('whatsapp web is currently active') ||
              lowerText.contains('backup in progress')) {
            continue;
          }
          
          // Truncate extremely long messages to prevent memory issues safely
          if (text.length > 10000) {
            text = '${truncateText(text, 10000)} [truncated]';
          }
          
          // Parse timestamp robustly
          int timestamp;
          final rawTs = result['timestamp'];
          if (rawTs is int) {
            timestamp = rawTs;
          } else if (rawTs is String) {
            timestamp = int.tryParse(rawTs) ?? DateTime.now().millisecondsSinceEpoch;
          } else {
            timestamp = DateTime.now().millisecondsSinceEpoch;
          }
          
          final String? mediaPath = (result['mediaPath'] as String?);
          final validMediaPath = (mediaPath != null && mediaPath.isNotEmpty) ? mediaPath : null;
          
          final String senderName = sanitizeText((result['senderName'] as String?) ?? title);
          final bool isGroupChat = result['isGroupChat'] == true;
          final String? avatarPath = (result['avatarPath'] as String?);
          final validAvatarPath = (avatarPath != null && avatarPath.isNotEmpty) ? avatarPath : null;

          // Dedup fast path — uses same key format as the native side
          final notificationId = '$title|$text|$timestamp';
          if (method == 'onNotificationReceived') {
            final isDuplicate = _processedNotificationIds.contains(notificationId);
            final hasMedia = validMediaPath != null || validAvatarPath != null;
            
            // Only skip if it's a duplicate AND brings no new media.
            // If it brings media, let it pass so DatabaseHelper can update the existing row.
            if (isDuplicate && !hasMedia) {
              continue;
            }
            _processedNotificationIds.add(notificationId);
            if (_processedNotificationIds.length > _maxProcessedIds) {
              _processedNotificationIds.remove(_processedNotificationIds.first);
            }
          }
          
          if (method == 'onNotificationReceived') {
            unawaited(
              KeywordAlertService.instance.evaluateMessage(
                sender: title,
                senderName: senderName,
                message: text,
                app: packageName ?? '',
                timestampMs: timestamp,
                triggerNativeNotification: result['keywordAlertNotified'] != true,
              ),
            );

            final rawMsgId = result['messageId'];
            final int? nativeMsgId = rawMsgId is int
                ? rawMsgId
                : (rawMsgId is num ? rawMsgId.toInt() : null);

            // If Kotlin's NativeDatabaseHelper already inserted this exact message into SQLite
            // (messageId > 0), encrypt it in-place when needed instead of inserting a second row.
            final isEncrypted = await EncryptionService.instance.isEncryptionEnabled();
            if (nativeMsgId != null && nativeMsgId > 0) {
              if (isEncrypted) {
                await DatabaseHelper.instance.encryptNativeMessageInPlace(
                  nativeMsgId,
                  text,
                  mediaPath: validMediaPath,
                  avatarPath: validAvatarPath,
                );
              }
              _processedNotificationIds.add(notificationId);
              while (_processedNotificationIds.length > _maxProcessedIds) {
                _processedNotificationIds.remove(_processedNotificationIds.first);
              }
              _scheduleNotify();
              continue;
            }

            final messageTimestamp = DateTime.fromMillisecondsSinceEpoch(timestamp);
            
            messagesToInsert.add(MessageModel(
              sender: title,
              message: text,
              app: packageName ?? '',
              timestamp: messageTimestamp,
              isRead: false,
              senderName: senderName,
              isGroupChat: isGroupChat,
              avatarPath: validAvatarPath,
              mediaPath: validMediaPath,
            ));
            
            // Track as processed (FIFO eviction)
            _processedNotificationIds.add(notificationId);
            while (_processedNotificationIds.length > _maxProcessedIds) {
              _processedNotificationIds.remove(_processedNotificationIds.first);
            }
          }
          // onNotificationRemoved events are intentionally ignored here.
          // Read state is only updated when the user explicitly opens a
          // conversation inside SilentSave (see ConversationScreen._loadMessages).
          // Acting on OS-level dismissals was causing all unread chats to be
          // marked as read whenever Android cleared the notification shade.
        } catch (e, stackTrace) {
          debugPrint('[NotificationService] Error processing notification: $e');
          debugPrint('[NotificationService] $stackTrace');
        }
      }
      
      // Chunk batch inserts (50 at a time) with a yield between chunks so the
      // Flutter main thread can render frames during large backlogs (200+ messages).
      if (messagesToInsert.isNotEmpty) {
        int totalInserted = 0;
        const chunkSize = 50;
        for (int i = 0; i < messagesToInsert.length; i += chunkSize) {
          final end = (i + chunkSize < messagesToInsert.length)
              ? i + chunkSize
              : messagesToInsert.length;
          totalInserted +=
              await DatabaseHelper.instance.insertMessages(messagesToInsert.sublist(i, end));
          if (end < messagesToInsert.length) {
            await Future.delayed(Duration.zero); // yield to UI thread between chunks
          }
        }
        _totalProcessed += totalInserted;
        if (totalInserted > 0) {
          debugPrint('[NotificationService] ✓ Batch: $totalInserted/${messagesToInsert.length} new messages saved');
          // Debounced: burst of messages becomes one UI refresh
          _scheduleNotify();
        }
      }
      
    } catch (e) {
      debugPrint('[NotificationService] Error checking notifications: $e');
    } finally {
      _isChecking = false;
    }
  }

  Future<void> _checkForNewMedia() async {
    // Prevent overlapping calls — media processing is heavy (SQLite + File I/O)
    // and must never run concurrently. Without this guard, the 5s timer can
    // trigger a second run before the first one finishes, causing DB lock errors.
    if (_isCheckingMedia) return;
    _isCheckingMedia = true;
    try {
      final List<dynamic>? results = await platform
          .invokeListMethod('getMediaQueue')
          .timeout(const Duration(seconds: 8), onTimeout: () => null);
      
      if (results == null || results.isEmpty) return;
      
      debugPrint('[NotificationService] Received ${results.length} media queue events');
      
      int processed = 0;
      for (final result in results) {
        if (result is! Map) continue;
        final mediaEvent = Map<String, dynamic>.from(result);

        // Fast-path dedup: if this filePath is already linked in the DB
        // (native matchAndLinkMedia already ran), skip the expensive TimestampMatcher
        // query. This eliminates the 'already used by msg #X' flood seen in logs.
        final filePath = mediaEvent['filePath'] as String? ?? '';
        if (filePath.isNotEmpty) {
          final alreadyLinked = await DatabaseHelper.instance.isMediaPathLinked(filePath);
          if (alreadyLinked) {
            processed++;
            continue; // Already handled natively — skip redundant Flutter-side linking
          }
        }
        
        // Sender-gated matching: the window and ambiguity rules differ based on
        // whether a confirmed sender is attached to this media event.
        //
        // • targetSender present → sender-confirmed path: 24 h window, pick closest.
        //   This covers all burst-scan events where the notification arrived first.
        //
        // • targetSender absent  → no-sender path (ContentObserver captured the file
        //   before its notification was processed). Use a tight 30 s window AND require
        //   an unambiguous single-candidate match (Option 2). If 2+ candidates exist
        //   in the window we cannot safely guess, so we fall through to matched=0 and
        //   let the 48 h TTL clean it up. Never wrong attribution.
        final hasSender = (mediaEvent['targetSender'] as String?)?.trim().isNotEmpty == true;
        final isAudio = mediaEvent['mediaType'] == 'audio';
        final window = isAudio ? 60000 : (hasSender ? 86400000 : 30000);
        final matchResult = hasSender
            ? await TimestampMatcher.matchMediaToNotification(mediaEvent, window)
            : await TimestampMatcher.matchMediaToNotification(mediaEvent, window, requireUnambiguous: true);
        
        final attachmentData = <String, dynamic>{
          'media_type': mediaEvent['mediaType'] ?? 'unknown',
          'file_path': filePath,
          'original_uri': mediaEvent['originalUri'] ?? '',
          'captured_at': mediaEvent['fileTimestampMs'] ?? 0,
        };
        
        if (matchResult.isMatched && matchResult.matchedMessage != null) {
          final msg = matchResult.matchedMessage!;
          attachmentData['notification_id'] = msg['id'];
          attachmentData['sender_name'] = msg['senderName'] ?? msg['sender'];
          attachmentData['matched'] = 1;
          
          // Insert attachment
          await DatabaseHelper.instance.insertMediaAttachment(attachmentData);
          
          // Update the message so ConversationScreen sees the media directly
          await DatabaseHelper.instance.updateMessageMediaPath(
            msg['id'] as int,
            attachmentData['file_path'] as String,
            attachmentData['sender_name'] as String?,
          );
          
          // Notify UI immediately so the conversation view refreshes without waiting
          _scheduleNotify();
        } else if (matchResult.isAmbiguous && matchResult.ambiguousCandidates != null) {
          final ids = matchResult.ambiguousCandidates!.map((c) => c['id']).toList();
          attachmentData['candidate_notification_ids'] = jsonEncode(ids);
          attachmentData['matched'] = 0;
          await DatabaseHelper.instance.insertMediaAttachment(attachmentData);
        } else {
          attachmentData['matched'] = 0;
          await DatabaseHelper.instance.insertMediaAttachment(attachmentData);
        }

        processed++;
        // Yield to UI thread on every item so UI frame rendering and gestures never freeze
        await Future.delayed(Duration.zero);
      }
      
      debugPrint('[NotificationService] Processed $processed media queue events');
      // Debounced notify: if many media items were processed in a burst,
      // only one UI refresh fires instead of one per item.
      _scheduleNotify();
      
    } catch (e) {
      debugPrint('[NotificationService] Error checking new media: $e');
    } finally {
      _isCheckingMedia = false;
      // Reconcile sender-confirmed unmatched media (known sender, matched=0)
      await reconcileUnmatchedMedia();
      // Reconcile sender-unknown media (ContentObserver files with no sender context)
      // using Option 2: auto-link only when exactly one candidate in ±30 s window.
      await reconcileNoSenderMedia();
    }
  }

  /// Reconciles sender-unknown media_attachments (sender_name = '', matched = 0)
  /// using Option 2: auto-link ONLY when exactly one candidate message exists in a
  /// ±30-second window across all chats. If two or more chats have eligible messages
  /// in that window the result is ambiguous — leave matched=0 for the 48 h TTL rather
  /// than guessing. This is the final safety net for files captured by ContentObserver
  /// before their notification was processed.
  Future<int> reconcileNoSenderMedia() async {
    try {
      final unmatched = await DatabaseHelper.instance.getUnmatchedNoSenderMedia();
      if (unmatched.isEmpty) return 0;
      int linked = 0;

      for (final item in unmatched) {
        final fPath = item['file_path'] as String? ?? '';
        if (fPath.isEmpty || !File(fPath).existsSync()) continue;
        final fName = fPath.split(Platform.pathSeparator).last;
        final mediaType = item['media_type'] as String? ?? 'unknown';

        // Voice notes contain no contact metadata and arrive concurrently.
        // We now allow them through because TimestampMatcher with requireUnambiguous=true
        // safely handles collisions by aborting if multiple candidates exist in the time window.

        final mediaEvent = <String, dynamic>{
          'originalUri': item['original_uri'] ?? '',
          'mediaType': mediaType,
          'filePath': fPath,
          'fileTimestampMs': item['captured_at'] ?? 0,
          'displayName': fName,
          // No targetSender — this is the no-sender path by definition
        };

        // Tight 30s window (30000 ms); requireUnambiguous=true → ambiguous if 2+ candidates exist.
        final matchResult = await TimestampMatcher.matchMediaToNotification(
            mediaEvent, 30000, requireUnambiguous: true);

        if (matchResult.isMatched && matchResult.matchedMessage != null) {
          final msg = matchResult.matchedMessage!;
          final msgId = msg['id'] as int;
          final updated = await DatabaseHelper.instance.updateMessageMediaPath(
            msgId,
            fPath,
            msg['sender'] as String?,
          );
          if (updated > 0) {
            await DatabaseHelper.instance.markMediaAttachmentMatchedByPath(fPath, msgId);
            linked++;
            debugPrint('[NotificationService] reconcileNoSender: linked $fName -> msg #$msgId (${msg['sender']})');
          } else {
            // mediaPath slot already taken — mark as matched so it leaves the queue
            await DatabaseHelper.instance.markMediaAttachmentMatchedByPath(fPath);
          }
        }
        // isAmbiguous or isUnmatched → leave matched=0, TTL will handle it
      }

      if (linked > 0) _scheduleNotify();
      return linked;
    } catch (e) {
      debugPrint('[NotificationService] reconcileNoSenderMedia error: $e');
      return 0;
    }
  }

  /// Reconciles unmatched media_attachments (matched = 0) where the file exists on disk
  /// against unlinked messages in the database.
  Future<int> reconcileUnmatchedMedia([String? targetSender]) async {
    try {
      final unmatched = await DatabaseHelper.instance.getUnmatchedMediaAttachments(targetSender);
      if (unmatched.isEmpty) return 0;
      int linked = 0;

      for (final item in unmatched) {
        final fPath = item['file_path'] as String? ?? '';
        if (fPath.isEmpty || !File(fPath).existsSync()) continue;
        final fName = fPath.split(Platform.pathSeparator).last;
        
        final rawSender = (item['sender_name'] as String? ?? '').trim();
        final effectiveSender = targetSender?.trim() ?? (
          (rawSender.isNotEmpty &&
           !rawSender.contains('.') &&
           !rawSender.startsWith('IMG-') &&
           !rawSender.startsWith('VID-') &&
           !rawSender.startsWith('AUD-') &&
           !rawSender.startsWith('PTT-') &&
           !rawSender.startsWith('DOC-') &&
           !rawSender.startsWith('STK-'))
              ? rawSender
              : null
        );
        // Only reconcile if we have a verified sender name.
        // Ambiguous media attachments without a verified sender must NEVER
        // be cross-linked into unrelated chats.
        if (effectiveSender == null || effectiveSender.isEmpty) continue;

        final isAudio = item['media_type'] == 'audio' || fName.endsWith('.opus') || fName.startsWith('PTT-');
        final window = isAudio ? 60000 : 86400000;

        final mediaEvent = <String, dynamic>{
          'originalUri': item['original_uri'] ?? '',
          'mediaType': item['media_type'] ?? 'unknown',
          'filePath': fPath,
          'fileTimestampMs': item['captured_at'] ?? 0,
          'displayName': fName,
          'targetSender': effectiveSender,
        };
        final matchResult = await TimestampMatcher.matchMediaToNotification(mediaEvent, window);
        if (matchResult.isMatched && matchResult.matchedMessage != null) {
          final msg = matchResult.matchedMessage!;
          final msgId = msg['id'] as int;
          final updated = await DatabaseHelper.instance.updateMessageMediaPath(
            msgId,
            fPath,
            effectiveSender,
          );
          if (updated > 0) {
            await DatabaseHelper.instance.markMediaAttachmentMatchedByPath(fPath, msgId);
            linked++;
            debugPrint('[NotificationService] Reconciled media $fName -> msg #$msgId (${msg['sender']})');
          } else {
            // Already assigned to another message - mark matched to unclog the queue
            await DatabaseHelper.instance.markMediaAttachmentMatchedByPath(fPath);
          }
        }
      }
      if (linked > 0) {
        _scheduleNotify();
      }
      return linked;
    } catch (e) {
      debugPrint('[NotificationService] reconcileUnmatchedMedia error: $e');
      return 0;
    }
  }

  Future<void> _checkForCleanup() async {
    try {
      final result = await platform.invokeMethod('checkCleanupRequested');
      if (result == true) {
        await performCleanup();
      }
    } catch (_) {}
  }

  // Direct MethodChannel handlers (used when native side pushes events)
  Future<void> _handleNotificationReceived(dynamic arguments) async {
    try {
      final Map<dynamic, dynamic> data = arguments as Map<dynamic, dynamic>;

      if (data['event'] == 'db_updated') {
        newMessageNotifier.value++;
        return;
      }

      final rawSender = data['title']?.toString() ?? 'Unknown';
      final sender = sanitizeText(cleanGroupName(rawSender));
      final messageText = sanitizeText(data['text']?.toString() ?? '');
      
      final lowerSender = sender.toLowerCase();
      final lowerMsg = messageText.toLowerCase();
      if (lowerSender.contains('whatsapp login') ||
          lowerSender.contains('recent login') ||
          lowerSender.contains('recent whatsapp login') ||
          lowerSender == 'whatsapp' ||
          lowerSender == 'whatsapp web' ||
          lowerSender == 'whatsapp desktop' ||
          lowerMsg.contains('logged in to whatsapp') ||
          lowerMsg.contains('log in to whatsapp') ||
          lowerMsg.contains('checking for new messages') ||
          lowerMsg.contains('whatsapp web is currently active') ||
          lowerMsg.contains('backup in progress')) {
        return;
      }
      final app = data['packageName']?.toString() ?? '';
      final timestampValue = data['timestamp'];
      final senderName = sanitizeText(data['senderName']?.toString() ?? sender);
      final isGroupChat = data['isGroupChat'] == true;
      final avatarPath = data['avatarPath']?.toString();
      final validAvatarPath = (avatarPath != null && avatarPath.isNotEmpty) ? avatarPath : null;
      final mediaPath = data['mediaPath']?.toString();
      final validMediaPath = (mediaPath != null && mediaPath.isNotEmpty) ? mediaPath : null;

      final rawMsgId = data['messageId'];
      final int? nativeMsgId = rawMsgId is int
          ? rawMsgId
          : (rawMsgId is num ? rawMsgId.toInt() : null);
      if (nativeMsgId != null && nativeMsgId > 0) {
        if (await EncryptionService.instance.isEncryptionEnabled()) {
          await DatabaseHelper.instance.encryptNativeMessageInPlace(
            nativeMsgId,
            messageText,
            mediaPath: validMediaPath,
            avatarPath: validAvatarPath,
          );
        }
        _scheduleNotify();
        return;
      }

      DateTime timestamp;
      if (timestampValue is int) {
        timestamp = DateTime.fromMillisecondsSinceEpoch(timestampValue);
      } else {
        timestamp = DateTime.now();
      }

      final message = MessageModel(
        sender: sender,
        message: messageText,
        app: app,
        timestamp: timestamp,
        isRead: false,
        senderName: senderName,
        isGroupChat: isGroupChat,
        avatarPath: validAvatarPath,
        mediaPath: validMediaPath,
      );

      final result = await DatabaseHelper.instance.insertMessage(message);
      if (result == -1) {
        debugPrint('[NotificationService] DB dedup: duplicate skipped');
      } else {
        debugPrint('[NotificationService] ✓ Saved message #$_totalProcessed from "$sender"');
        _scheduleNotify();
      }
    } catch (e, stackTrace) {
      debugPrint('[NotificationService] Error handling notification: $e');
      debugPrint('[NotificationService] $stackTrace');
    }
  }

  // _handleNotificationRemoved intentionally does NOT mark messages as read.
  // Read state is driven exclusively by the user opening a conversation in
  // ConversationScreen, not by OS-level notification dismissals.
  Future<void> _handleNotificationRemoved(dynamic arguments) async {}


  Future<bool> isNotificationPermissionGranted() async {
    try {
      return await platform.invokeMethod('isNotificationPermissionGranted') as bool;
    } catch (e) {
      debugPrint('[NotificationService] Permission check error: $e');
      return false;
    }
  }

  Future<bool> isNlsConnected() async {
    try {
      return await platform.invokeMethod('isNlsConnected') as bool;
    } catch (e) {
      debugPrint('[NotificationService] NLS connection check error: $e');
      return false;
    }
  }

  /// Forces an Android component toggle to recover NotificationListenerService
  /// if it was unbound or killed by OEM force-stop / One-Key Clean.
  Future<bool> forceRebindNls() async {
    try {
      final res = await platform.invokeMethod('forceRebindNls');
      return res as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] forceRebindNls error: $e');
      return false;
    }
  }

  Future<void> openNotificationSettings() async {
    try {
      await platform.invokeMethod('openNotificationSettings');
    } catch (e) {
      debugPrint('[NotificationService] Error opening settings: $e');
    }
  }

  Future<void> scheduleCleanupJob() async {
    try {
      await platform.invokeMethod('scheduleCleanupJob');
    } catch (e) {
      debugPrint('[NotificationService] Error scheduling cleanup: $e');
    }
  }

  Future<void> performCleanup() async {
    try {
      final deletedCount = await DatabaseHelper.instance.deleteOldMessages();
      debugPrint('[NotificationService] Cleaned up $deletedCount old messages');
      // TTL: remove matched=0 media_attachments older than 48 h (rows + physical files).
      // These are files that were never claimed by any notification — either the message
      // was deleted, the notification was missed, or the file was a false ContentObserver
      // trigger with no corresponding WhatsApp activity.
      final orphanCount = await DatabaseHelper.instance.cleanOrphanedUnmatchedAttachments();
      if (orphanCount > 0) {
        debugPrint('[NotificationService] TTL: removed $orphanCount orphaned media_attachments');
      }
      final purgedCalls = await CallRecordingRepository.instance.purgeExpiredRecordings();
      if (purgedCalls > 0) {
        debugPrint('[NotificationService] Auto-deleted $purgedCalls call recordings older than 15 days');
      }
    } catch (e) {
      debugPrint('[NotificationService] Cleanup error: $e');
    }
  }

  /// Manual refresh — call from pull-to-refresh or app resume.
  Future<void> refreshNotifications() async {
    if (_isRefreshing) {
      debugPrint('[NotificationService] Refresh already in progress — skipping duplicate');
      return;
    }
    _isRefreshing = true;
    debugPrint('[NotificationService] Manual refresh');
    try {
      await _checkForNewNotifications().timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          debugPrint('[NotificationService] Refresh notifications timed out');
        },
      );
      // Media processing can be slow when queue is large (155+ entries × DB query).
      // 60s gives enough headroom without blocking the user indefinitely.
      await _checkForNewMedia().timeout(
        const Duration(seconds: 60),
        onTimeout: () {
          debugPrint('[NotificationService] Refresh media timed out');
        },
      );
    } catch (e) {
      debugPrint('[NotificationService] Refresh error: $e');
    } finally {
      _isRefreshing = false;
    }
  }

  int get totalProcessed => _totalProcessed;

  /// Check whether the app is already exempt from battery optimization.
  Future<bool> isBatteryOptimizationExempt() async {
    try {
      return await platform.invokeMethod('isBatteryOptimizationExempt') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] Battery opt check failed: $e');
      return false;
    }
  }

  /// Request that Android exempt this app from battery optimization so the
  /// NotificationListenerService is not killed on Android 6+ / 12+.
  /// Shows the system dialog only when not already exempt.
  Future<void> requestBatteryOptimizationExemption() async {
    try {
      await platform.invokeMethod('requestBatteryOptimizationExemption');
    } catch (e) {
      debugPrint('[NotificationService] Battery opt exemption request failed: $e');
    }
  }

  Future<String> getManufacturer() async {
    try {
      return await platform.invokeMethod<String>('getManufacturer') ?? '';
    } catch (e) {
      debugPrint('[NotificationService] getManufacturer error: $e');
      return '';
    }
  }

  Future<void> openOemBatterySettings(String package) async {
    try {
      await platform.invokeMethod('openOemBatterySettings', {'package': package});
    } catch (e) {
      debugPrint('[NotificationService] openOemBatterySettings error: $e');
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // SAF PERMISSIONS
  // ══════════════════════════════════════════════════════════════════════

  Future<bool> getSafPermissionStatus() async {
    try {
      return await platform.invokeMethod('getSafPermissionStatus') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] getSafPermissionStatus error: $e');
      return false;
    }
  }

  Future<bool> requestWhatsAppSafPermission() async {
    try {
      return await platform.invokeMethod('requestWhatsAppSafPermission') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] requestWhatsAppSafPermission error: $e');
      return false;
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // SILENT CAPTURE
  // ══════════════════════════════════════════════════════════════════════

  /// Capture a photo silently from the background.
  Future<bool> capturePhoto({bool useFrontCamera = false}) async {
    try {
      return await platform.invokeMethod('capturePhoto', {
        'useFrontCamera': useFrontCamera,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] capturePhoto error: $e');
      return false;
    }
  }

  /// Start video recording silently from the background.
  Future<bool> startVideoRecording({
    bool useFrontCamera = false,
    int durationSec = 0,
    String quality = '720p',
  }) async {
    try {
      return await platform.invokeMethod('startVideoRecording', {
        'useFrontCamera': useFrontCamera,
        'durationSec': durationSec,
        'quality': quality,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] startVideoRecording error: $e');
      return false;
    }
  }

  /// Stop video recording.
  Future<bool> stopVideoRecording() async {
    try {
      return await platform.invokeMethod('stopVideoRecording') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] stopVideoRecording error: $e');
      return false;
    }
  }

  /// Start audio recording silently from the background.
  Future<bool> startAudioRecording({int durationSec = 0}) async {
    try {
      return await platform.invokeMethod('startAudioRecording', {
        'durationSec': durationSec,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] startAudioRecording error: $e');
      return false;
    }
  }

  /// Stop audio recording.
  Future<bool> stopAudioRecording() async {
    try {
      return await platform.invokeMethod('stopAudioRecording') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] stopAudioRecording error: $e');
      return false;
    }
  }

  /// Get list of all captured media files.
  Future<List<Map<String, dynamic>>> getCapturedMedia() async {
    try {
      final List<dynamic>? results = await platform.invokeListMethod('getCapturedMedia');
      if (results == null) return [];
      return results.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } catch (e) {
      debugPrint('[NotificationService] getCapturedMedia error: $e');
      return [];
    }
  }

  /// Delete a captured media file by path (moves to trash).
  Future<bool> deleteCapturedMedia(String path) async {
    try {
      return await platform.invokeMethod('deleteCapturedMedia', {
        'path': path,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] deleteCapturedMedia error: $e');
      return false;
    }
  }

  /// Get list of all trashed media files.
  Future<List<Map<String, dynamic>>> getTrashedMedia() async {
    try {
      final List<dynamic>? results = await platform.invokeListMethod('getTrashedMedia');
      if (results == null) return [];
      return results.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } catch (e) {
      debugPrint('[NotificationService] getTrashedMedia error: $e');
      return [];
    }
  }

  /// Restore a trashed media file to the main captures folder.
  Future<bool> restoreTrashedMedia(String path) async {
    try {
      return await platform.invokeMethod('restoreTrashedMedia', {'path': path}) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] restoreTrashedMedia error: $e');
      return false;
    }
  }

  /// Permanently delete a media file from the trash.
  Future<bool> permanentDeleteMedia(String path) async {
    try {
      return await platform.invokeMethod('permanentDeleteMedia', {'path': path}) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] permanentDeleteMedia error: $e');
      return false;
    }
  }

  /// Permanently delete all files in the trash.
  Future<bool> emptyTrash() async {
    try {
      return await platform.invokeMethod('emptyTrash') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] emptyTrash error: $e');
      return false;
    }
  }

  /// Get current capture status (is recording video/audio).
  Future<Map<String, dynamic>> getCaptureStatus() async {
    try {
      final result = await platform.invokeMapMethod<String, dynamic>('getCaptureStatus');
      return result ?? {'isRecordingVideo': false, 'isRecordingAudio': false};
    } catch (e) {
      debugPrint('[NotificationService] getCaptureStatus error: $e');
      return {'isRecordingVideo': false, 'isRecordingAudio': false};
    }
  }

  /// Check if camera permission is granted.
  Future<bool> hasCameraPermission() async {
    try {
      return await platform.invokeMethod('hasCameraPermission') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] hasCameraPermission error: $e');
      return false;
    }
  }

  /// Check if audio/microphone permission is granted.
  Future<bool> hasAudioPermission() async {
    try {
      return await platform.invokeMethod('hasAudioPermission') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] hasAudioPermission error: $e');
      return false;
    }
  }

  /// Requests Android 13+ one-tap addition of the Quick Capture tile to Quick Settings.
  /// Returns `'added'`, `'already_added'`, `'denied'`, `'manual_required'`, or `'error'`.
  Future<String> requestAddQuickSettingsTile() async {
    try {
      return await platform.invokeMethod('requestAddQuickSettingsTile') as String? ?? 'error';
    } catch (e) {
      debugPrint('[NotificationService] requestAddQuickSettingsTile error: $e');
      return 'error';
    }
  }

  /// Refreshes the Quick Settings Tile subtitle/state when preferences change.
  Future<bool> refreshQuickSettingsTile() async {
    try {
      return await platform.invokeMethod('refreshQuickSettingsTile') as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] refreshQuickSettingsTile error: $e');
      return false;
    }
  }

  /// Pins a discreet home-screen shortcut for the requested capture mode.
  Future<bool> pinStealthShortcut({
    required String mode,
    String? label,
  }) async {
    try {
      return await platform.invokeMethod('pinStealthShortcut', {
        'mode': mode,
        'label': label,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] pinStealthShortcut error: $e');
      return false;
    }
  }

  /// Returns device capabilities & live accessibility status for Stealth Triggers.
  Future<Map<String, dynamic>> getStealthTriggerCapabilities() async {
    try {
      final result = await platform.invokeMapMethod<String, dynamic>(
        'getStealthTriggerCapabilities',
      );
      return result ??
          const {
            'supportsOneTapTileAdd': false,
            'supportsPinShortcut': false,
            'accessibilityEnabled': false,
          };
    } catch (e) {
      debugPrint('[NotificationService] getStealthTriggerCapabilities error: $e');
      return const {
        'supportsOneTapTileAdd': false,
        'supportsPinShortcut': false,
        'accessibilityEnabled': false,
      };
    }
  }

  /// Executes a test stealth trigger from the foreground app.
  Future<bool> triggerStealthTest(String mode) async {
    try {
      return await platform.invokeMethod('triggerStealthTest', {
        'mode': mode,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] triggerStealthTest error: $e');
      return false;
    }
  }

  /// Checks whether a live notification `RemoteInput` reply token is cached
  /// for ([app], [sender]).
  Future<Map<String, dynamic>> canGhostReply({
    required String app,
    required String sender,
  }) async {
    try {
      final result = await platform.invokeMapMethod<String, dynamic>(
        'canGhostReply',
        {'app': app, 'sender': sender},
      );
      return result ?? const {'available': false};
    } catch (e) {
      debugPrint('[NotificationService] canGhostReply error: $e');
      return const {'available': false};
    }
  }

  /// Sends a stealth quick reply through Android's cached notification
  /// `RemoteInput` without opening the source app.
  Future<Map<String, dynamic>> sendGhostReply({
    required String app,
    required String sender,
    required String message,
  }) async {
    try {
      final result = await platform.invokeMapMethod<String, dynamic>(
        'sendGhostReply',
        {'app': app, 'sender': sender, 'message': message},
      );
      return result ?? const {'success': false, 'status': 'error'};
    } catch (e) {
      debugPrint('[NotificationService] sendGhostReply error: $e');
      return const {'success': false, 'status': 'error'};
    }
  }

  /// Opens any document (PDF, Word, CSV, etc.) using default viewer app via Android FileProvider.
  Future<bool> openFile(String filePath) async {
    try {
      return await platform.invokeMethod('openFile', {'filePath': filePath}) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] openFile error: $e');
      return false;
    }
  }

  /// Opens an HTTP/HTTPS URL in the device's default browser.
  Future<bool> openUrl(String url) async {
    try {
      return await platform.invokeMethod('openUrl', {'url': url}) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] openUrl error: $e');
      return false;
    }
  }

  /// Copies one or more media files (images, audio, video, document) to the Android system clipboard.
  Future<bool> copyMediaToClipboard({
    String? filePath,
    List<String>? filePaths,
    String? text,
  }) async {
    try {
      final List<String> paths = filePaths ?? (filePath != null ? [filePath] : []);
      if (paths.isEmpty) return false;
      return await platform.invokeMethod('copyMediaToClipboard', {
        'filePaths': paths,
        'text': text,
      }) as bool? ?? false;
    } catch (e) {
      debugPrint('[NotificationService] copyMediaToClipboard error: $e');
      return false;
    }
  }

  void dispose() {
    debugPrint('[NotificationService] Disposing...');
    _stopPollTimer();
    WidgetsBinding.instance.removeObserver(this);
  }
}
