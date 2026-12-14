import '../utils/text_sanitizer.dart';

class MessageModel {
  final int? id;  final String sender; // Chat/Group name for grouping
  final String message;
  final String app;
  final DateTime timestamp;
  final bool? isDeleted; // Track if message was deleted/recalled
  final bool? isRead; // Track if message has been read
  final bool? isSaved; // Keep message in the user's saved messages
  final String?
  senderName; // Individual sender name (for group chats, shows who sent the message)
  final bool? isGroupChat; // Whether this message is from a group chat
  final String? avatarPath; // Path to sender's profile picture
  final String?
  mediaPath; // Path to saved media image (photo/sticker/video thumb)
  final bool? isOutgoing; // True when sent via Ghost Reply from SilentSave

  MessageModel({
    this.id,
    required this.sender,
    required this.message,
    required this.app,
    required this.timestamp,
    this.isDeleted = false,
    this.isRead = false,
    this.isSaved = false,
    this.senderName,
    this.isGroupChat = false,
    this.avatarPath,
    this.mediaPath,
    this.isOutgoing = false,
  });

  Map<String, dynamic> toMap() {
    final map = <String, dynamic>{
      'id': id,
      'sender': sender,
      'message': message,
      'app': app,
      'timestamp': timestamp.millisecondsSinceEpoch,
      'isDeleted': isDeleted == true ? 1 : 0,
      'isRead': isRead == true ? 1 : 0,
      'isSaved': isSaved == true ? 1 : 0,
      'senderName': senderName ?? sender,
      'isGroupChat': isGroupChat == true ? 1 : 0,
      'isOutgoing': isOutgoing == true ? 1 : 0,
    };
    // Only include avatarPath if it has a value, to avoid errors
    // when the column doesn't exist yet in older databases
    if (avatarPath != null) {
      map['avatarPath'] = avatarPath;
    }
    if (mediaPath != null) {
      map['mediaPath'] = mediaPath;
    }
    return map;
  }

  factory MessageModel.fromMap(Map<String, dynamic> map) {
    // Null-safe timestamp parsing with fallback to current time
    final timestampValue = map['timestamp'];
    final timestamp = timestampValue != null
        ? DateTime.fromMillisecondsSinceEpoch(timestampValue as int)
        : DateTime.now();

    final rawSender = (map['sender']?.toString() ?? 'Unknown').toWellFormed();
    final rawMessage = (map['message']?.toString() ?? '').toWellFormed();
    final rawSenderName = (map['senderName']?.toString() ?? map['sender']?.toString() ?? 'Unknown').toWellFormed();

    return MessageModel(
      id: map['id'],
      sender: rawSender,
      message: rawMessage,
      app: map['app'] ?? '',
      timestamp: timestamp,
      isDeleted: map['isDeleted'] == 1,
      isRead: map['isRead'] == 1,
      isSaved: map['isSaved'] == 1,
      senderName: rawSenderName,
      isGroupChat: map['isGroupChat'] == 1,
      avatarPath: map['avatarPath'],
      mediaPath: map['mediaPath'],
      isOutgoing: map['isOutgoing'] == 1,
    );
  }
}
