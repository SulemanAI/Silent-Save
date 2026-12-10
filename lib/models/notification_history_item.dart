/// Immutable model representing a captured notification in the 24-hour
/// all-notifications history archive (`notification_history` table).
class NotificationHistoryItem {
  final int? id;
  final String packageName;
  final String appName;
  final String title;
  final String text;
  final DateTime timestamp;
  final String? notificationKey;
  final String? appIconPath;
  final String? avatarPath;
  final String? picturePath;

  const NotificationHistoryItem({
    this.id,
    required this.packageName,
    required this.appName,
    required this.title,
    required this.text,
    required this.timestamp,
    this.notificationKey,
    this.appIconPath,
    this.avatarPath,
    this.picturePath,
  });

  factory NotificationHistoryItem.fromMap(Map<String, dynamic> map) {
    return NotificationHistoryItem(
      id: (map['id'] as num?)?.toInt(),
      packageName: map['package_name'] as String? ?? '',
      appName: map['app_name'] as String? ?? '',
      title: map['title'] as String? ?? '',
      text: map['text'] as String? ?? '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        (map['timestamp'] as num?)?.toInt() ?? 0,
      ),
      notificationKey: map['notification_key'] as String?,
      appIconPath: map['app_icon_path'] as String?,
      avatarPath: map['avatar_path'] as String?,
      picturePath: map['picture_path'] as String?,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'package_name': packageName,
      'app_name': appName,
      'title': title,
      'text': text,
      'timestamp': timestamp.millisecondsSinceEpoch,
      'notification_key': notificationKey,
      'app_icon_path': appIconPath,
      'avatar_path': avatarPath,
      'picture_path': picturePath,
    };
  }
}
