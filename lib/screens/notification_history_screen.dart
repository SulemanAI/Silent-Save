import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/notification_history_item.dart';
import '../services/database_helper.dart';
import '../widgets/full_screen_media_viewer.dart';

/// Biometric-protected screen showing non-ongoing notifications captured
/// across all installed apps over the rolling last 24 hours.
class NotificationHistoryScreen extends StatefulWidget {
  final bool alreadyAuthenticated;
  final Future<bool> Function()? authenticateOverride;

  const NotificationHistoryScreen({
    super.key,
    this.alreadyAuthenticated = false,
    this.authenticateOverride,
  });

  @override
  State<NotificationHistoryScreen> createState() =>
      _NotificationHistoryScreenState();
}

class _NotificationHistoryScreenState extends State<NotificationHistoryScreen>
    with WidgetsBindingObserver {
  final LocalAuthentication _localAuth = LocalAuthentication();
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;

  late bool _isUnlocked;
  bool _isAuthenticating = false;
  bool _isLoading = true;
  bool _captureEnabled = true;

  String? _selectedPackage;
  List<NotificationHistoryItem> _items = [];
  List<Map<String, dynamic>> _apps = [];
  int _totalCount24h = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _isUnlocked = widget.alreadyAuthenticated;
    if (_isUnlocked) {
      _loadData();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_isUnlocked) {
          _authenticate();
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) &&
        !_isAuthenticating &&
        _isUnlocked) {
      setState(() => _isUnlocked = false);
    }
  }

  Future<void> _authenticate() async {
    if (_isAuthenticating) return;
    setState(() => _isAuthenticating = true);

    bool authenticated = false;
    try {
      if (widget.authenticateOverride != null) {
        authenticated = await widget.authenticateOverride!();
      } else {
        final isAvailable =
            await _localAuth.canCheckBiometrics ||
            await _localAuth.isDeviceSupported();
        if (isAvailable) {
          authenticated = await _localAuth.authenticate(
            localizedReason:
                'Authenticate to view 24-hour notification history',
            persistAcrossBackgrounding: true,
            biometricOnly: false,
          );
        } else {
          authenticated = true;
        }
      }
    } catch (e) {
      debugPrint('[NotificationHistory] Authentication error: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isAuthenticating = false;
          if (authenticated) {
            _isUnlocked = true;
          }
        });
        if (authenticated) {
          _loadData();
        }
      }
    }
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    if (_items.isEmpty && _apps.isEmpty) {
      setState(() => _isLoading = true);
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final captureEnabled =
          prefs.getBool('all_notifications_history_enabled') ?? true;

      final db = DatabaseHelper.instance;
      final items = await db.getNotificationHistory24h(
        packageName: _selectedPackage,
        searchQuery: _searchController.text,
      );
      final apps = await db.getNotificationHistoryApps24h();
      final totalCount = await db.getNotificationHistoryCount24h();

      // Clear selected package filter if all items for that app expired/deleted
      String? nextSelected = _selectedPackage;
      if (nextSelected != null &&
          !apps.any((a) => a['packageName'] == nextSelected)) {
        nextSelected = null;
      }

      if (!mounted) return;
      setState(() {
        _captureEnabled = captureEnabled;
        _items = items;
        _apps = apps;
        _totalCount24h = totalCount;
        _selectedPackage = nextSelected;
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('[NotificationHistory] Load error: $e');
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _enableCapture() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('all_notifications_history_enabled', true);
    if (!mounted) return;
    setState(() => _captureEnabled = true);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('24h notification capture enabled'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _confirmClearAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey.shade900,
        title: const Text(
          'Clear 24h Notification History?',
          style: TextStyle(color: Colors.white),
        ),
        content: const Text(
          'This removes all captured notifications from the last 24 hours. WhatsApp and Instagram chats will not be affected.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Clear All',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await DatabaseHelper.instance.clearNotificationHistory();
      if (mounted) {
        _selectedPackage = null;
        await _loadData();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('24h notification history cleared'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    }
  }

  Future<void> _deleteItem(NotificationHistoryItem item) async {
    if (item.id == null) return;
    await DatabaseHelper.instance.deleteNotificationHistoryItem(item.id!);
    if (mounted) {
      await _loadData();
    }
  }

  void _copyText(NotificationHistoryItem item) {
    final parts = <String>[
      if (item.title.isNotEmpty) item.title,
      if (item.text.isNotEmpty) item.text,
    ];
    final payload = parts.join('\n');
    Clipboard.setData(ClipboardData(text: payload));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Notification copied to clipboard'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  void _showDetailSheet(NotificationHistoryItem item) {
    final formattedDate =
        DateFormat('dd/MMM/yy • h:mm:ss a').format(item.timestamp);
    final pictureFile = _existingFile(item.picturePath);
    final heroTag = 'notif_hist_sheet_${item.id ?? item.timestamp.millisecondsSinceEpoch}';
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.grey.shade900,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.85,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _buildNotificationAvatar(item, size: 42),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.appName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                          Text(
                            item.packageName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.grey.shade400,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  formattedDate,
                  style: TextStyle(color: Colors.tealAccent.shade200, fontSize: 12),
                ),
                const Divider(color: Colors.white12, height: 22),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (item.title.isNotEmpty) ...[
                          SelectableText(
                            item.title,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        if (item.text.isNotEmpty)
                          SelectableText(
                            item.text,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 14,
                              height: 1.4,
                            ),
                          ),
                        if (pictureFile != null) ...[
                          const SizedBox(height: 12),
                          GestureDetector(
                            onTap: () =>
                                _openPictureViewer(pictureFile.path, heroTag),
                            child: Hero(
                              tag: heroTag,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxHeight: 280,
                                  ),
                                  child: Image.file(
                                    pictureFile,
                                    fit: BoxFit.contain,
                                    cacheWidth: 960,
                                    errorBuilder: (_, __, ___) =>
                                        const SizedBox.shrink(),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _deleteItem(item);
                      },
                      icon: const Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                      ),
                      label: const Text(
                        'Delete',
                        style: TextStyle(color: Colors.redAccent),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _copyText(item);
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.deepPurple.shade600,
                        foregroundColor: Colors.white,
                      ),
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('Copy'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  File? _existingFile(String? path) {
    if (path == null || path.isEmpty) return null;
    try {
      final file = File(path);
      return file.existsSync() ? file : null;
    } catch (_) {
      return null;
    }
  }

  void _openPictureViewer(String picturePath, String heroTag) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => FullScreenMediaViewer(
          paths: [picturePath],
          heroTags: [heroTag],
          type: 'image',
        ),
      ),
    );
  }

  Color _avatarColorFor(String label) {
    const palette = <Color>[
      Colors.deepPurple,
      Colors.teal,
      Colors.indigo,
      Colors.blueGrey,
      Colors.pink,
      Colors.amber,
      Colors.cyan,
      Colors.deepOrange,
    ];
    if (label.isEmpty) return palette.first;
    final hash = label.codeUnits.fold<int>(0, (acc, c) => acc + c);
    return palette[hash % palette.length];
  }

  Widget _buildLetterAvatar(String appName, {double radius = 20}) {
    final trimmed = appName.trim();
    final letter = trimmed.isNotEmpty ? trimmed[0].toUpperCase() : '?';
    final bg = _avatarColorFor(trimmed);
    return CircleAvatar(
      radius: radius,
      backgroundColor: bg.withValues(alpha: 0.25),
      child: Text(
        letter,
        style: TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.bold,
          fontSize: radius * 0.85,
        ),
      ),
    );
  }

  Widget _buildNotificationAvatar(
    NotificationHistoryItem item, {
    double size = 40,
  }) {
    final avatarFile = _existingFile(item.avatarPath);
    final appIconFile = _existingFile(item.appIconPath);
    final fallback = _buildLetterAvatar(item.appName, radius: size / 2);

    if (avatarFile != null && appIconFile != null) {
      final badgeSize = size * 0.46;
      return SizedBox(
        width: size,
        height: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            ClipOval(
              child: Image.file(
                avatarFile,
                width: size,
                height: size,
                fit: BoxFit.cover,
                cacheWidth: 160,
                errorBuilder: (_, __, ___) => fallback,
              ),
            ),
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: badgeSize,
                height: badgeSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.grey.shade900, width: 1.5),
                ),
                child: ClipOval(
                  child: Image.file(
                    appIconFile,
                    fit: BoxFit.cover,
                    cacheWidth: 96,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (avatarFile != null) {
      return ClipOval(
        child: Image.file(
          avatarFile,
          width: size,
          height: size,
          fit: BoxFit.cover,
          cacheWidth: 160,
          errorBuilder: (_, __, ___) => fallback,
        ),
      );
    }

    if (appIconFile != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.25),
        child: Image.file(
          appIconFile,
          width: size,
          height: size,
          fit: BoxFit.cover,
          cacheWidth: 128,
          errorBuilder: (_, __, ___) => fallback,
        ),
      );
    }

    return fallback;
  }

  String _formatAge(DateTime ts) {
    final diff = DateTime.now().difference(ts);
    if (diff.inSeconds < 60) return 'now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m';
    return '${diff.inHours}h';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('24h Notifications'),
        backgroundColor: Colors.deepPurple.shade800,
        elevation: 0,
        actions: _isUnlocked
            ? [
                IconButton(
                  icon: const Icon(Icons.refresh),
                  tooltip: 'Refresh',
                  onPressed: _loadData,
                ),
                if (_totalCount24h > 0)
                  IconButton(
                    icon: const Icon(Icons.delete_sweep_outlined),
                    tooltip: 'Clear all',
                    onPressed: _confirmClearAll,
                  ),
              ]
            : null,
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black87],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: !_isUnlocked ? _buildLockedView() : _buildUnlockedView(),
      ),
    );
  }

  Widget _buildLockedView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lock_outline_rounded,
              size: 64,
              color: Colors.deepPurpleAccent.shade100,
            ),
            const SizedBox(height: 16),
            const Text(
              '24h Notification History Locked',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Authenticate to view notifications captured in the last 24 hours.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade400, fontSize: 13),
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: _isAuthenticating ? null : _authenticate,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.deepPurple.shade600,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 12,
                ),
              ),
              icon: const Icon(Icons.fingerprint),
              label: Text(_isAuthenticating ? 'Authenticating...' : 'Unlock'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnlockedView() {
    return Column(
      children: [
        if (!_captureEnabled)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.amber.withValues(alpha: 0.5)),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.pause_circle_outline,
                  color: Colors.amberAccent,
                  size: 20,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    'All-notification capture is currently paused.',
                    style: TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ),
                TextButton(
                  onPressed: _enableCapture,
                  child: const Text(
                    'Enable',
                    style: TextStyle(color: Colors.amberAccent),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: TextField(
            controller: _searchController,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'Search app, title, or message...',
              hintStyle: TextStyle(color: Colors.grey.shade500, fontSize: 14),
              prefixIcon: Icon(Icons.search, color: Colors.grey.shade400),
              suffixIcon: _searchController.text.isNotEmpty
                  ? IconButton(
                      icon: Icon(Icons.clear, color: Colors.grey.shade400),
                      onPressed: () {
                        _searchController.clear();
                        _loadData();
                      },
                    )
                  : null,
              filled: true,
              fillColor: Colors.grey.shade800.withValues(alpha: 0.6),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
            ),
            onChanged: (_) {
              _searchDebounce?.cancel();
              _searchDebounce = Timer(
                const Duration(milliseconds: 250),
                _loadData,
              );
              setState(() {});
            },
          ),
        ),
        if (_apps.isNotEmpty)
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text('All ($_totalCount24h)'),
                    selected: _selectedPackage == null,
                    selectedColor: Colors.deepPurple.shade600,
                    backgroundColor: Colors.grey.shade800,
                    labelStyle: TextStyle(
                      color: _selectedPackage == null
                          ? Colors.white
                          : Colors.white70,
                      fontSize: 12,
                    ),
                    onSelected: (_) {
                      if (_selectedPackage != null) {
                        setState(() => _selectedPackage = null);
                        _loadData();
                      }
                    },
                  ),
                ),
                ..._apps.map((app) {
                  final pkg = app['packageName'] as String? ?? '';
                  final name = app['appName'] as String? ?? pkg;
                  final count = app['count'] as int? ?? 0;
                  final iconFile = _existingFile(app['appIconPath'] as String?);
                  final selected = _selectedPackage == pkg;
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      avatar: iconFile != null
                          ? ClipOval(
                              child: Image.file(
                                iconFile,
                                width: 18,
                                height: 18,
                                fit: BoxFit.cover,
                                cacheWidth: 64,
                                errorBuilder: (_, __, ___) =>
                                    const SizedBox.shrink(),
                              ),
                            )
                          : null,
                      label: Text('$name ($count)'),
                      selected: selected,
                      selectedColor: Colors.deepPurple.shade600,
                      backgroundColor: Colors.grey.shade800,
                      labelStyle: TextStyle(
                        color: selected ? Colors.white : Colors.white70,
                        fontSize: 12,
                      ),
                      onSelected: (_) {
                        setState(() {
                          _selectedPackage = selected ? null : pkg;
                        });
                        _loadData();
                      },
                    ),
                  );
                }),
              ],
            ),
          ),
        Expanded(
          child: _isLoading
              ? const Center(
                  child: CircularProgressIndicator(color: Colors.deepPurple),
                )
              : _items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.notifications_none_rounded,
                              size: 54,
                              color: Colors.grey.shade600,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              _searchController.text.trim().isNotEmpty ||
                                      _selectedPackage != null
                                  ? 'No matching notifications in the last 24 hours'
                                  : 'No notifications captured in the last 24 hours',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 14,
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : RefreshIndicator(
                      onRefresh: _loadData,
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
                        itemCount: _items.length,
                        itemBuilder: (context, index) {
                          final item = _items[index];
                          final timeLabel =
                              DateFormat('h:mm a').format(item.timestamp);
                          final ageLabel = _formatAge(item.timestamp);
                          final pictureFile = _existingFile(item.picturePath);
                          final cardHeroTag =
                              'notif_hist_${item.id ?? index}';
                          return Card(
                            color: Colors.grey.shade800.withValues(alpha: 0.5),
                            margin: const EdgeInsets.only(bottom: 8),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: () => _showDetailSheet(item),
                              onLongPress: () => _copyText(item),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildNotificationAvatar(item, size: 40),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  item.appName,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: Colors
                                                        .deepPurpleAccent
                                                        .shade100,
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Text(
                                                '$timeLabel · $ageLabel',
                                                maxLines: 1,
                                                style: TextStyle(
                                                  color: Colors.grey.shade400,
                                                  fontSize: 11,
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (item.title.isNotEmpty) ...[
                                            const SizedBox(height: 3),
                                            Text(
                                              item.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 14,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ],
                                          if (item.text.isNotEmpty) ...[
                                            const SizedBox(height: 2),
                                            Text(
                                              item.text,
                                              maxLines: 3,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.grey.shade300,
                                                fontSize: 13,
                                              ),
                                            ),
                                          ],
                                          if (pictureFile != null) ...[
                                            const SizedBox(height: 8),
                                            GestureDetector(
                                              onTap: () => _openPictureViewer(
                                                pictureFile.path,
                                                cardHeroTag,
                                              ),
                                              child: Hero(
                                                tag: cardHeroTag,
                                                child: ClipRRect(
                                                  borderRadius:
                                                      BorderRadius.circular(10),
                                                  child: ConstrainedBox(
                                                    constraints:
                                                        const BoxConstraints(
                                                      maxHeight: 190,
                                                    ),
                                                    child: Image.file(
                                                      pictureFile,
                                                      fit: BoxFit.contain,
                                                      cacheWidth: 640,
                                                      errorBuilder:
                                                          (_, __, ___) =>
                                                              const SizedBox
                                                                  .shrink(),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
        ),
      ],
    );
  }
}
