import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../widgets/video_thumbnail_widget.dart';
import 'package:gal/gal.dart';
import 'package:intl/intl.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:share_plus/share_plus.dart';
import '../models/message_model.dart';
import '../services/chat_export_service.dart';
import '../services/database_helper.dart';
import '../services/notification_service.dart';
import '../utils/text_sanitizer.dart';
import '../widgets/full_screen_media_viewer.dart';
import 'chat_info_screen.dart';
import 'keyword_alerts_screen.dart';

class ConversationScreen extends StatefulWidget {
  final String sender;
  final String app;
  final String? initialAvatarPath;
  final int? initialMessageId;
  final Future<Map<String, dynamic>> Function(String app, String sender)?
  canGhostReplyOverride;
  final Future<Map<String, dynamic>> Function(
    String app,
    String sender,
    String message,
  )?
  sendGhostReplyOverride;

  const ConversationScreen({
    super.key,
    required this.sender,
    required this.app,
    this.initialAvatarPath,
    this.initialMessageId,
    this.canGhostReplyOverride,
    this.sendGhostReplyOverride,
  });

  @override
  State<ConversationScreen> createState() => _ConversationScreenState();
}

class _ConversationScreenState extends State<ConversationScreen>
    with WidgetsBindingObserver {
  List<MessageModel> _messages = [];
  int _totalMessageCount = 0;
  bool _hasFetchedAllMessagesForSearch = false;
  bool _isLoading = true;
  // Prevents concurrent _loadMessages() calls from piling up.
  // Without this guard, rapid newMessageNotifier events (e.g. receiving several
  // WhatsApp messages at once) could trigger multiple simultaneous full DB reads,
  // causing SQLite lock errors and Dart heap spikes on large group chats.
  bool _isLoadingMessages = false;
  bool _isGroupChat = false;
  bool _hasSavedMessages = false;
  String? _avatarPath;
  String? _avatarsDir; // For looking up sender-specific avatars in groups

  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();

  List<String> _groupMembers = [];
  final Set<String> _selectedSenders = {};
  Map<String, int> _groupMemberCounts = {};

  int _getMemberCount(String name) {
    if (_groupMemberCounts.containsKey(name)) {
      return _groupMemberCounts[name]!;
    }
    final cleanName = name.toLowerCase().trim();
    if (cleanName.isEmpty) return 0;

    // 1. Case-insensitive exact match
    for (final entry in _groupMemberCounts.entries) {
      if (entry.key.toLowerCase().trim() == cleanName) {
        return entry.value;
      }
    }

    // 2. Prefix/first name match (e.g. "Hammad" matches "Hammad Tahir")
    for (final entry in _groupMemberCounts.entries) {
      final entryKey = entry.key.toLowerCase().trim();
      if (entryKey.startsWith('$cleanName ') ||
          cleanName.startsWith('$entryKey ')) {
        return entry.value;
      }
    }

    return 0;
  }

  int get _selectedSendersSum {
    if (_selectedSenders.isEmpty) {
      return _totalMessageCount;
    }
    int sum = 0;
    for (final sender in _selectedSenders) {
      sum += _getMemberCount(sender);
    }
    return sum;
  }

  // Highlighting and scrolling
  String _searchQuery = '';
  final List<int> _matchIndices = [];
  int _currentMatchIndex = -1;
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();
  final List<_ListItem> _displayItems = [];

  bool _isSelectionMode = false;
  final Set<int> _selectedMessageIds = {};
  bool _hasShownInitialMessage = false;

  bool _hasMore = true;
  bool _isLoadingMore = false;
  static const int _pageSize = 25;

  // Ghost Reply (Stealth Quick Reply)
  final TextEditingController _replyController = TextEditingController();
  bool _canGhostReply = false;
  bool _isSendingGhostReply = false;
  bool _isCheckingGhostReply = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    NotificationService.instance.newMessageNotifier.addListener(
      _onNewMessageReceived,
    );
    _itemPositionsListener.itemPositions.addListener(_scrollListener);
    _avatarPath = widget.initialAvatarPath;
    _loadMessages();
    _refreshGhostReplyStatus();
  }

  @override
  void dispose() {
    _itemPositionsListener.itemPositions.removeListener(_scrollListener);
    NotificationService.instance.newMessageNotifier.removeListener(
      _onNewMessageReceived,
    );
    WidgetsBinding.instance.removeObserver(this);
    _searchController.dispose();
    _replyController.dispose();
    super.dispose();
  }

  void _scrollListener() {
    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isNotEmpty) {
      final maxIndex = positions
          .map((p) => p.index)
          .reduce((a, b) => a > b ? a : b);

      // If we've scrolled near the end (visually top) of the list
      if (maxIndex >= _displayItems.length - 10) {
        _loadMoreMessages();
      }
    }
  }

  void _onNewMessageReceived() {
    if (mounted) {
      _loadMessages(isSilent: true);
      _refreshGhostReplyStatus();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadMessages();
      _refreshGhostReplyStatus();
    }
  }

  Future<void> _refreshGhostReplyStatus() async {
    if (_isCheckingGhostReply) return;
    _isCheckingGhostReply = true;
    try {
      final result = widget.canGhostReplyOverride != null
          ? await widget.canGhostReplyOverride!(widget.app, widget.sender)
          : await NotificationService.instance.canGhostReply(
              app: widget.app,
              sender: widget.sender,
            );
      final available = result['available'] == true;
      if (mounted && available != _canGhostReply) {
        setState(() => _canGhostReply = available);
      }
    } catch (e) {
      debugPrint('[ConversationScreen] Ghost Reply check error: $e');
    } finally {
      _isCheckingGhostReply = false;
    }
  }

  Future<void> _sendGhostReply() async {
    final text = _replyController.text.trim();
    if (text.isEmpty || _isSendingGhostReply) return;

    setState(() => _isSendingGhostReply = true);
    try {
      final result = widget.sendGhostReplyOverride != null
          ? await widget.sendGhostReplyOverride!(
              widget.app,
              widget.sender,
              text,
            )
          : await NotificationService.instance.sendGhostReply(
              app: widget.app,
              sender: widget.sender,
              message: text,
            );

      if (!mounted) return;
      final success = result['success'] == true;
      final status = result['status']?.toString() ?? 'error';

      if (success) {
        _replyController.clear();
        await DatabaseHelper.instance.insertMessage(
          MessageModel(
            sender: widget.sender,
            senderName: 'You',
            message: text,
            app: widget.app,
            timestamp: DateTime.now(),
            isRead: true,
            isGroupChat: _isGroupChat,
            avatarPath: _avatarPath,
            isOutgoing: true,
          ),
        );
        NotificationService.instance.newMessageNotifier.value++;
        await _loadMessages(isSilent: true);
      } else if (status == 'expired' || status == 'no_token') {
        setState(() => _canGhostReply = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Reply session expired — waiting for next notification from this chat.',
            ),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not send Ghost Reply')),
        );
      }
    } catch (e) {
      debugPrint('[ConversationScreen] Ghost Reply send error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not send Ghost Reply')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSendingGhostReply = false);
      }
    }
  }

  void _showGhostReplyInfoDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey.shade900,
        title: const Row(
          children: [
            Icon(Icons.visibility_off_rounded, color: Colors.tealAccent),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Ghost Reply',
                style: TextStyle(color: Colors.white),
              ),
            ),
          ],
        ),
        content: const Text(
          'Replies are dispatched directly through Android\'s notification reply action:\n\n'
          '• Stays Offline (does not open WhatsApp/Instagram)\n'
          '• Freezes Last Seen & hides "typing…"\n'
          '• Unlocks whenever this chat has an active notification\n\n'
          'Note: WhatsApp still sends blue ticks when replying unless Read Receipts are turned off in WhatsApp Privacy Settings.',
          style: TextStyle(color: Colors.white70, height: 1.4, fontSize: 13),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Got It'),
          ),
        ],
      ),
    );
  }

  Future<void> _loadMessages({bool isSilent = false}) async {
    // Prevent concurrent loads — critical for large group chats where a single
    // load can take hundreds of milliseconds and new message events arrive rapidly.
    if (_isLoadingMessages) return;
    _isLoadingMessages = true;
    try {
      if (!isSilent) {
        setState(() {
          _isLoading = true;
        });
      }

      // Mark all messages as read when opening the conversation
      await DatabaseHelper.instance.markMessagesAsRead(widget.sender);

      // Auto-reconcile any pending media files captured for this sender
      NotificationService.instance.reconcileUnmatchedMedia(widget.sender).then((
        linked,
      ) {
        if (linked > 0 && mounted) {
          _loadMessages(isSilent: true);
        }
      });

      bool isGroup = await DatabaseHelper.instance.isGroupChat(widget.sender);
      final hasSavedMessages = await DatabaseHelper.instance.hasSavedMessages(
        widget.sender,
      );

      List<MessageModel> messages;
      Map<String, int> memberCounts = {};
      List<String> allGroupSenders = [];

      if (isGroup) {
        // For group chats, load all messages at once efficiently following professional practice
        messages = await DatabaseHelper.instance.getMessagesBySender(
          widget.sender,
        );
        _hasMore = false;
        _hasFetchedAllMessagesForSearch = true;

        memberCounts = await DatabaseHelper.instance
            .getGroupMemberMessageCounts(widget.sender);
        allGroupSenders = memberCounts.keys.toList();
        allGroupSenders.sort(
          (a, b) => a.toLowerCase().compareTo(b.toLowerCase()),
        );
      } else {
        messages = widget.initialMessageId != null
            ? await DatabaseHelper.instance.getMessagesBySender(widget.sender)
            : await DatabaseHelper.instance.getMessagesBySender(
                widget.sender,
                limit: _pageSize,
                offset: 0,
              );
        isGroup = messages.any((msg) => msg.isGroupChat == true);
        if (isGroup) {
          // If detected as group chat from loaded messages, load all at once
          messages = await DatabaseHelper.instance.getMessagesBySender(
            widget.sender,
          );
          _hasMore = false;
          _hasFetchedAllMessagesForSearch = true;

          memberCounts = await DatabaseHelper.instance
              .getGroupMemberMessageCounts(widget.sender);
          allGroupSenders = memberCounts.keys.toList();
          allGroupSenders.sort(
            (a, b) => a.toLowerCase().compareTo(b.toLowerCase()),
          );
        } else {
          _hasMore =
              widget.initialMessageId == null && messages.length >= _pageSize;
          _hasFetchedAllMessagesForSearch = widget.initialMessageId != null;
          allGroupSenders = messages
              .map((m) => m.senderName ?? m.sender)
              .toSet()
              .toList();
          allGroupSenders.sort();
        }
      }

      // Ensure any senders present in loaded messages are included in member list
      for (final m in messages) {
        final name = m.senderName ?? m.sender;
        if (name.isNotEmpty && !allGroupSenders.contains(name)) {
          allGroupSenders.add(name);
        }
      }

      final stats = await DatabaseHelper.instance.getChatStatsSummary(
        widget.sender,
      );

      // Get the most recent avatarPath (from any message that has one)
      String? latestAvatarPath;
      for (final msg in messages) {
        if (msg.avatarPath != null && msg.avatarPath!.isNotEmpty) {
          latestAvatarPath = msg.avatarPath;
          break; // Messages are sorted by timestamp DESC, so first one is most recent
        }
      }

      // Initialize avatars directory for sender avatar lookup in group chats
      if (_avatarsDir == null) {
        try {
          final supportDir = await getApplicationSupportDirectory();
          _avatarsDir = '${supportDir.path}/avatars';
        } catch (e) {
          // Fallback: derive from existing avatar path
          if (latestAvatarPath != null && latestAvatarPath.isNotEmpty) {
            _avatarsDir = File(latestAvatarPath).parent.path;
          }
        }
      }

      if (mounted) {
        setState(() {
          _messages = messages;
          _totalMessageCount = stats['total'] ?? messages.length;
          _isGroupChat = isGroup;
          _hasSavedMessages = hasSavedMessages;
          _groupMembers = allGroupSenders;
          _groupMemberCounts = memberCounts;
          _avatarPath = latestAvatarPath;
          _isLoading = false;

          _updateDisplayItems();

          if (_isSearching && _searchController.text.isNotEmpty) {
            _filterMessages(_searchController.text);
          }
        });
        if (widget.initialMessageId != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _showInitialMessage();
          });
        }
      }
    } finally {
      // Always release the load guard so subsequent events can trigger a reload
      _isLoadingMessages = false;
    }
  }

  void _showInitialMessage() {
    if (_hasShownInitialMessage) return;
    final messageIndex = _displayItems.indexWhere(
      (item) => !item.isHeader && item.message?.id == widget.initialMessageId,
    );
    if (messageIndex == -1 || !mounted) return;

    _hasShownInitialMessage = true;
    setState(() {
      _matchIndices
        ..clear()
        ..add(messageIndex);
      _currentMatchIndex = 0;
    });
    _scrollToCurrentMatch();
  }

  Future<void> _showSavedMessage() async {
    final messages = await DatabaseHelper.instance.getMessagesBySender(
      widget.sender,
    );
    final savedMessages = messages
        .where(
          (message) => message.isSaved == true && message.isDeleted != true,
        )
        .toList();
    if (savedMessages.isEmpty || !mounted) return;

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.grey.shade900,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.5,
            minChildSize: 0.3,
            maxChildSize: 0.9,
            builder: (context, scrollController) {
              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
                    child: Row(
                      children: [
                        Icon(Icons.bookmark, color: Colors.amber.shade300),
                        const SizedBox(width: 10),
                        Text(
                          'Saved messages (${savedMessages.length})',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 17,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Colors.white24),
                  Expanded(
                    child: ListView.separated(
                      controller: scrollController,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: savedMessages.length,
                      separatorBuilder: (_, __) => const Divider(
                        height: 1,
                        indent: 56,
                        color: Colors.white12,
                      ),
                      itemBuilder: (context, index) {
                        final message = savedMessages[index];
                        final preview = message.message.trim().isEmpty
                            ? 'Saved media'
                            : message.message.trim();
                        return ListTile(
                          leading: Icon(
                            message.mediaPath?.isNotEmpty == true
                                ? Icons.perm_media
                                : Icons.bookmark,
                            color: Colors.amber.shade300,
                          ),
                          title: Text(
                            preview,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white),
                          ),
                          subtitle: Text(
                            '${DateFormat('dd/MMM/yy').format(message.timestamp)} ${_formatMessageTime(message.timestamp)}',
                            style: TextStyle(color: Colors.grey.shade400),
                          ),
                          onTap: () {
                            Navigator.pop(sheetContext);
                            _showMessageById(message.id!);
                          },
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _showMessageById(int messageId) async {
    final messages = await DatabaseHelper.instance.getMessagesBySender(
      widget.sender,
    );
    if (!mounted) return;

    setState(() {
      _messages = messages;
      _hasMore = false;
      _hasFetchedAllMessagesForSearch = true;
      _updateDisplayItems();
      final index = _displayItems.indexWhere(
        (item) => !item.isHeader && item.message?.id == messageId,
      );
      if (index == -1) return;
      _matchIndices
        ..clear()
        ..add(index);
      _currentMatchIndex = 0;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToCurrentMatch();
    });
  }

  Future<void> _loadMoreMessages() async {
    if (_isGroupChat || _isLoadingMore || !_hasMore) return;
    if (mounted) {
      setState(() {
        _isLoadingMore = true;
      });
    }

    final newMessages = await DatabaseHelper.instance.getMessagesBySender(
      widget.sender,
      limit: _pageSize,
      offset: _messages.length,
    );

    if (mounted) {
      setState(() {
        if (newMessages.length < _pageSize) {
          _hasMore = false;
        }
        _messages.addAll(newMessages);
        _isLoadingMore = false;
        _updateDisplayItems();
      });
    }
  }

  void _updateDisplayItems() {
    _displayItems.clear();
    var activeMessages = _messages
        .where((msg) => msg.isDeleted != true)
        .toList();

    if (_selectedSenders.isNotEmpty) {
      activeMessages = activeMessages.where((msg) {
        final rawSender = msg.senderName ?? msg.sender;
        final cleanRaw = rawSender.toLowerCase().trim();
        return _selectedSenders.contains(rawSender) ||
            _selectedSenders.any((s) {
              final cleanS = s.toLowerCase().trim();
              return cleanS == cleanRaw ||
                  cleanRaw.startsWith('$cleanS ') ||
                  cleanS.startsWith('$cleanRaw ');
            });
      }).toList();
    }

    // Deduplicate within the same ±2-second capture window used by native and
    // Flutter database inserts. Include media and sender so distinct message
    // variants are not merged.
    final seenTimestamps = <String, List<int>>{};
    activeMessages = activeMessages.where((msg) {
      final timestamp = msg.timestamp.millisecondsSinceEpoch;
      final key =
          '${msg.message}||${msg.mediaPath ?? ''}||${msg.senderName ?? msg.sender}';
      final timestamps = seenTimestamps[key] ?? <int>[];
      if (timestamps.any(
        (seenTimestamp) => (seenTimestamp - timestamp).abs() <= 2000,
      )) {
        return false;
      }
      timestamps.add(timestamp);
      seenTimestamps[key] = timestamps;
      return true;
    }).toList();

    if (!_hasMore && _selectedSenders.isEmpty) {
      _totalMessageCount = activeMessages.length;
    }

    if (activeMessages.isEmpty) return;

    // Build display items from Newest (index 0) to Oldest
    // activeMessages is descending (newest at index 0).
    for (int i = 0; i < activeMessages.length; i++) {
      final message = activeMessages[i];
      final messageDate = DateTime(
        message.timestamp.year,
        message.timestamp.month,
        message.timestamp.day,
      );

      _displayItems.add(
        _ListItem(isHeader: false, message: message, messageIndex: i),
      );

      // Add header after the last message of the day (which appears above it in UI)
      bool needsHeader = false;
      if (i == activeMessages.length - 1) {
        needsHeader = true;
      } else {
        final nextMessage = activeMessages[i + 1];
        final nextDate = DateTime(
          nextMessage.timestamp.year,
          nextMessage.timestamp.month,
          nextMessage.timestamp.day,
        );
        if (!_isSameDay(messageDate, nextDate)) needsHeader = true;
      }

      if (needsHeader) {
        _displayItems.add(_ListItem(isHeader: true, date: messageDate));
      }
    }
  }

  void _filterMessages(String query) async {
    if (query.isNotEmpty && !_hasFetchedAllMessagesForSearch) {
      // Fetch all messages to search through the entire chat history
      setState(() {
        _isLoading = true;
      });

      final allMessages = await DatabaseHelper.instance.getMessagesBySender(
        widget.sender,
      ); // no limit = all

      if (mounted) {
        setState(() {
          _messages = allMessages;
          _hasMore = false;
          _hasFetchedAllMessagesForSearch = true;
          _isLoading = false;
          _updateDisplayItems();
          _performSearch(query);
        });
      }
      return;
    }

    _performSearch(query);
  }

  void _handleChatInfoResult(dynamic result) {
    if (result == null || !mounted) return;
    if (result is String) {
      setState(() {
        _isSearching = true;
        _searchController.text = result;
        _filterMessages(result);
      });
    } else if (result is Map) {
      if (result['action'] == 'search_word') {
        final word = result['word'] as String?;
        if (word != null && word.isNotEmpty) {
          setState(() {
            _isSearching = true;
            _searchController.text = word;
            _filterMessages(word);
          });
        }
      } else if (result['action'] == 'filter_sender') {
        final sender = result['sender'] as String?;
        setState(() {
          _selectedSenders.clear();
          if (sender != null && sender.isNotEmpty) {
            _selectedSenders.add(sender);
          }
          _updateDisplayItems();
        });
      }
    }
  }

  void _performSearch(String query) {
    setState(() {
      _searchQuery = query;
      _matchIndices.clear();

      if (query.isNotEmpty) {
        final queryLower = query.toLowerCase();

        // Find matches in display items
        for (int i = 0; i < _displayItems.length; i++) {
          final item = _displayItems[i];
          if (!item.isHeader && item.message != null) {
            final text = item.message!.message.toLowerCase();
            final sender = item.message!.senderName?.toLowerCase() ?? '';
            if (text.contains(queryLower) || sender.contains(queryLower)) {
              _matchIndices.add(i); // i is the index in _displayItems
            }
          }
        }

        if (_matchIndices.isNotEmpty) {
          _currentMatchIndex = 0;
          _scrollToCurrentMatch();
        } else {
          _currentMatchIndex = -1;
        }
      } else {
        _currentMatchIndex = -1;
      }
    });
  }

  void _scrollToCurrentMatch() {
    if (_currentMatchIndex >= 0 && _currentMatchIndex < _matchIndices.length) {
      if (_itemScrollController.isAttached) {
        final index = _matchIndices[_currentMatchIndex];
        _itemScrollController.scrollTo(
          index: index,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeInOut,
          alignment: 0.5,
        );
      }
    }
  }

  void _nextMatch() {
    if (_matchIndices.isEmpty) return;
    setState(() {
      if (_currentMatchIndex < _matchIndices.length - 1) {
        _currentMatchIndex++;
        _scrollToCurrentMatch();
      }
    });
  }

  void _previousMatch() {
    setState(() {
      if (_currentMatchIndex > 0) {
        _currentMatchIndex--;
        _scrollToCurrentMatch();
      }
    });
  }

  void _showFilterDialog() {
    String searchQuery = '';
    bool sortByMostMessages = true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.grey.shade900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final filteredMembers = _groupMembers
                .where(
                  (m) => m.toLowerCase().contains(searchQuery.toLowerCase()),
                )
                .toList();
            filteredMembers.sort((a, b) {
              final countComparison = _getMemberCount(
                a,
              ).compareTo(_getMemberCount(b));
              if (countComparison != 0) {
                return sortByMostMessages ? -countComparison : countComparison;
              }
              return a.toLowerCase().compareTo(b.toLowerCase());
            });

            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.of(context).viewInsets.bottom,
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 24,
                ),
                height: MediaQuery.of(context).size.height * 0.7,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          'Filter by Sender',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          icon: const Icon(
                            Icons.analytics_outlined,
                            color: Colors.deepPurpleAccent,
                            size: 22,
                          ),
                          tooltip: 'Group Stats & Activity',
                          onPressed: () async {
                            Navigator.pop(context);
                            final result = await Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => ChatInfoScreen(
                                  sender: widget.sender,
                                  app: widget.app,
                                  avatarPath: _avatarPath,
                                  isGroupChat: _isGroupChat,
                                ),
                              ),
                            );
                            _handleChatInfoResult(result);
                          },
                        ),
                        const Spacer(),
                        PopupMenuButton<bool>(
                          icon: const Icon(Icons.sort, color: Colors.white70),
                          tooltip: 'Sort by message count',
                          onSelected: (mostMessagesFirst) {
                            setModalState(() {
                              sortByMostMessages = mostMessagesFirst;
                            });
                          },
                          itemBuilder: (context) => [
                            PopupMenuItem<bool>(
                              value: true,
                              child: Row(
                                children: [
                                  Icon(
                                    sortByMostMessages
                                        ? Icons.radio_button_checked
                                        : Icons.radio_button_unchecked,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 8),
                                  const Text('Most messages first'),
                                ],
                              ),
                            ),
                            PopupMenuItem<bool>(
                              value: false,
                              child: Row(
                                children: [
                                  Icon(
                                    !sortByMostMessages
                                        ? Icons.radio_button_checked
                                        : Icons.radio_button_unchecked,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 8),
                                  const Text('Least messages first'),
                                ],
                              ),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed: () {
                            setModalState(() {
                              _selectedSenders.clear();
                            });
                            setState(() {
                              _updateDisplayItems();
                            });
                          },
                          child: const Text(
                            'Clear All',
                            style: TextStyle(color: Colors.orangeAccent),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        hintText: 'Search members...',
                        hintStyle: TextStyle(color: Colors.grey.shade500),
                        prefixIcon: Icon(
                          Icons.search,
                          color: Colors.grey.shade400,
                        ),
                        filled: true,
                        fillColor: Colors.grey.shade800,
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 0,
                          horizontal: 16,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onChanged: (val) {
                        setModalState(() {
                          searchQuery = val;
                        });
                      },
                    ),
                    const SizedBox(height: 16),
                    Expanded(
                      child: filteredMembers.isEmpty
                          ? Center(
                              child: Text(
                                'No members found',
                                style: TextStyle(color: Colors.grey.shade500),
                              ),
                            )
                          : ListView.builder(
                              itemCount: filteredMembers.length,
                              itemBuilder: (context, index) {
                                final member = filteredMembers[index];
                                final isSelected = _selectedSenders.contains(
                                  member,
                                );
                                final memberCount = _getMemberCount(member);
                                return CheckboxListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 4,
                                  ),
                                  secondary: _buildSenderAvatar(
                                    member,
                                    _getSenderColor(member),
                                    heroTag: 'filter_sender_avatar_$member',
                                  ),
                                  title: Row(
                                    children: [
                                      Expanded(
                                        child: Text.rich(
                                          TextSpan(
                                            text: member,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 16,
                                            ),
                                            children: [
                                              if (_isGroupChat)
                                                TextSpan(
                                                  text: ' ($memberCount)',
                                                  style: TextStyle(
                                                    color: Colors.grey.shade400,
                                                    fontSize: 14,
                                                    fontWeight:
                                                        FontWeight.normal,
                                                  ),
                                                ),
                                            ],
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      IconButton(
                                        icon: const Icon(
                                          Icons.insights_rounded,
                                          size: 20,
                                          color: Colors.deepPurpleAccent,
                                        ),
                                        tooltip: 'View activity & stats',
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                          minWidth: 32,
                                          minHeight: 32,
                                        ),
                                        onPressed: () async {
                                          Navigator.pop(context);
                                          final result = await Navigator.push(
                                            context,
                                            MaterialPageRoute(
                                              builder: (context) =>
                                                  ChatInfoScreen(
                                                    sender: widget.sender,
                                                    app: widget.app,
                                                    avatarPath: _avatarPath,
                                                    isGroupChat: _isGroupChat,
                                                    initialSenderFilter: member,
                                                  ),
                                            ),
                                          );
                                          _handleChatInfoResult(result);
                                        },
                                      ),
                                    ],
                                  ),
                                  value: isSelected,
                                  activeColor: Colors.orangeAccent,
                                  checkColor: Colors.black,
                                  controlAffinity:
                                      ListTileControlAffinity.trailing,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  checkboxShape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  onChanged: (val) {
                                    setModalState(() {
                                      if (val == true) {
                                        _selectedSenders.add(member);
                                      } else {
                                        _selectedSenders.remove(member);
                                      }
                                    });
                                    setState(() {
                                      _updateDisplayItems();
                                    });
                                  },
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _getAppIcon(String packageName, {double size = 12, Color? color}) {
    if (packageName.contains('whatsapp')) {
      return FaIcon(
        FontAwesomeIcons.whatsapp,
        size: size,
        color: color ?? Colors.green,
      );
    } else if (packageName.contains('instagram')) {
      return FaIcon(
        FontAwesomeIcons.instagram,
        size: size,
        color: color ?? Colors.pinkAccent,
      );
    }
    return Icon(Icons.notifications, size: size, color: color ?? Colors.grey);
  }

  // Sanitize text to remove invalid UTF-16 characters that could crash the app
  String _sanitizeText(String? text) => sanitizeText(text);

  // Format time in AM/PM format for individual messages
  String _formatMessageTime(DateTime timestamp) {
    return DateFormat('h:mm a').format(timestamp); // e.g., "2:30 PM"
  }

  // Format date header WhatsApp-style
  String _formatDateHeader(DateTime date) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final messageDate = DateTime(date.year, date.month, date.day);

    if (messageDate == today) {
      return 'Today';
    } else if (messageDate == yesterday) {
      return 'Yesterday';
    } else if (now.year == date.year) {
      return DateFormat('MMMM dd').format(date); // e.g., "November 23"
    } else {
      return DateFormat(
        'MMMM dd, yyyy',
      ).format(date); // e.g., "November 23, 2024"
    }
  }

  // Check if two dates are on the same day
  bool _isSameDay(DateTime date1, DateTime date2) {
    return date1.year == date2.year &&
        date1.month == date2.month &&
        date1.day == date2.day;
  }

  // Generate a consistent color for sender names in group chats
  Color _getSenderColor(String senderName) {
    final colors = [
      Colors.blue.shade300,
      Colors.green.shade300,
      Colors.orange.shade300,
      Colors.pink.shade300,
      Colors.teal.shade300,
      Colors.amber.shade300,
      Colors.indigo.shade300,
      Colors.cyan.shade300,
      Colors.lime.shade300,
      Colors.red.shade300,
    ];
    final hash = senderName.hashCode.abs();
    return colors[hash % colors.length];
  }

  void _openAvatarViewer(String avatarPath, String heroTag) {
    if (!File(avatarPath).existsSync()) return;
    Navigator.of(context).push(
      PageRouteBuilder(
        opaque: false,
        barrierColor: Colors.black.withValues(alpha: 0.92),
        pageBuilder: (ctx, animation, _) {
          return FadeTransition(
            opacity: animation,
            child: FullScreenMediaViewer(
              paths: [avatarPath],
              heroTags: [heroTag],
              type: 'image',
              reverseOrder: true,
            ),
          );
        },
      ),
    );
  }

  // Build avatar widget with profile picture or fallback to letter/group icon
  Widget _buildAvatarWidget() {
    final bool hasAvatar =
        _avatarPath != null &&
        _avatarPath!.isNotEmpty &&
        File(_avatarPath!).existsSync();

    final avatar = Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        gradient: hasAvatar
            ? null
            : LinearGradient(
                colors: _isGroupChat
                    ? [Colors.teal.shade400, Colors.cyan.shade500]
                    : [Colors.deepPurple.shade400, Colors.purple.shade500],
              ),
        shape: BoxShape.circle,
        image: hasAvatar
            ? DecorationImage(
                image: ResizeImage(
                  FileImage(File(_avatarPath!)),
                  width: 120,
                  height: 120,
                ),
                fit: BoxFit.cover,
              )
            : null,
      ),
      child: hasAvatar
          ? null
          : Center(
              child: _isGroupChat
                  ? const Icon(Icons.group, color: Colors.white, size: 20)
                  : Text(
                      widget.sender.isNotEmpty
                          ? widget.sender.characters.first.toUpperCase()
                          : '?',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
            ),
    );

    if (!hasAvatar) return avatar;

    final heroTag = 'chat_header_avatar_${widget.sender}_${widget.app}';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _openAvatarViewer(_avatarPath!, heroTag),
      child: Hero(tag: heroTag, child: avatar),
    );
  }

  void _toggleSelection(int messageId) {
    setState(() {
      if (_selectedMessageIds.contains(messageId)) {
        _selectedMessageIds.remove(messageId);
        if (_selectedMessageIds.isEmpty) _isSelectionMode = false;
      } else {
        _selectedMessageIds.add(messageId);
      }
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _isSelectionMode = false;
      _selectedMessageIds.clear();
    });
  }

  Future<void> _copySelected() async {
    final selectedMsgs = _messages
        .where((m) => _selectedMessageIds.contains(m.id))
        .toList();
    selectedMsgs.sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final mediaMsgs = selectedMsgs
        .where(
          (m) =>
              m.mediaPath != null &&
              m.mediaPath!.isNotEmpty &&
              File(m.mediaPath!).existsSync(),
        )
        .toList();

    if (mediaMsgs.isNotEmpty) {
      final textParts = <String>[];
      for (final m in selectedMsgs) {
        if (m.mediaPath != null && File(m.mediaPath!).existsSync()) {
          if (!_isGenericMediaLabel(m.message) && m.message.trim().isNotEmpty) {
            textParts.add(m.message.trim());
          }
        } else {
          final fallback = _getFallbackDisplayText(m);
          if (fallback.trim().isNotEmpty) {
            textParts.add(fallback.trim());
          }
        }
      }
      final text = textParts.isNotEmpty ? textParts.join('\n\n') : null;
      final paths = mediaMsgs.map((m) => m.mediaPath!).toList();

      final success = await NotificationService.instance.copyMediaToClipboard(
        filePaths: paths,
        text: text,
      );

      _exitSelectionMode();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              success
                  ? (mediaMsgs.length == 1
                        ? 'Media copied to clipboard'
                        : '${mediaMsgs.length} media copied to clipboard')
                  : 'Failed to copy media to clipboard',
            ),
          ),
        );
      }
    } else {
      final text = selectedMsgs.map((m) => m.message).join('\n\n');
      Clipboard.setData(ClipboardData(text: text));
      _exitSelectionMode();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${selectedMsgs.length} message${selectedMsgs.length == 1 ? '' : 's'} copied',
            ),
          ),
        );
      }
    }
  }

  Future<void> _toggleSelectedSaved() async {
    final selectedMessages = _messages
        .where((message) => _selectedMessageIds.contains(message.id))
        .toList();
    if (selectedMessages.isEmpty) return;

    final shouldSave = selectedMessages.any(
      (message) => message.isSaved != true,
    );
    final updated = await DatabaseHelper.instance.setMessagesSaved(
      selectedMessages.map((message) => message.id!).whereType<int>(),
      shouldSave,
    );

    _exitSelectionMode();
    await _loadMessages(isSilent: true);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            shouldSave
                ? '$updated message${updated == 1 ? '' : 's'} saved'
                : '$updated message${updated == 1 ? '' : 's'} unsaved',
          ),
        ),
      );
    }
  }

  Future<void> _toggleMessageSaved(MessageModel message) async {
    if (message.id == null) return;
    final shouldSave = message.isSaved != true;
    await DatabaseHelper.instance.setMessageSaved(message.id!, shouldSave);
    if (mounted) {
      Navigator.pop(context);
      await _loadMessages(isSilent: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(shouldSave ? 'Message saved' : 'Message unsaved'),
          ),
        );
      }
    }
  }

  void _shareSelected() {
    final selectedMsgs = _messages
        .where((m) => _selectedMessageIds.contains(m.id))
        .toList();
    selectedMsgs.sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final mediaMsgs = selectedMsgs
        .where(
          (m) =>
              m.mediaPath != null &&
              m.mediaPath!.isNotEmpty &&
              File(m.mediaPath!).existsSync(),
        )
        .toList();

    if (mediaMsgs.isNotEmpty) {
      final xFiles = mediaMsgs.map((m) => XFile(m.mediaPath!)).toList();
      final textParts = <String>[];
      for (final m in selectedMsgs) {
        if (m.mediaPath != null && File(m.mediaPath!).existsSync()) {
          if (!_isGenericMediaLabel(m.message) && m.message.trim().isNotEmpty) {
            textParts.add(m.message.trim());
          }
        } else if (m.message.trim().isNotEmpty) {
          textParts.add(m.message.trim());
        }
      }
      final text = textParts.isNotEmpty ? textParts.join('\n\n') : null;
      SharePlus.instance.share(ShareParams(files: xFiles, text: text));
    } else {
      final text = selectedMsgs.map((m) => m.message).join('\n\n');
      SharePlus.instance.share(ShareParams(text: text));
    }
    _exitSelectionMode();
  }

  Future<void> _showExportDialog() async {
    bool asPdf = true;
    bool includeMedia = true;
    bool isExporting = false;
    final messenger = ScaffoldMessenger.of(context);

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return PopScope(
              canPop: !isExporting,
              child: AlertDialog(
                title: const Text('Export Chat'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Choose export format for "${widget.sender}":',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 12),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment<bool>(
                          value: true,
                          label: Text('PDF'),
                          icon: Icon(Icons.picture_as_pdf_outlined),
                        ),
                        ButtonSegment<bool>(
                          value: false,
                          label: Text('TXT'),
                          icon: Icon(Icons.description_outlined),
                        ),
                      ],
                      selected: {asPdf},
                      onSelectionChanged: isExporting
                          ? null
                          : (selection) {
                              setDialogState(() {
                                asPdf = selection.first;
                              });
                            },
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Include media files'),
                      subtitle: Text(
                        asPdf
                            ? 'Embed photos and video previews directly inside the PDF'
                            : 'Share saved media attachments right after the TXT file',
                      ),
                      value: includeMedia,
                      onChanged: isExporting
                          ? null
                          : (value) {
                              setDialogState(() {
                                includeMedia = value;
                              });
                            },
                    ),
                    if (_isGroupChat && _selectedSenders.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          'Filtered to ${_selectedSenders.length} selected member(s).',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: isExporting
                        ? null
                        : () => Navigator.of(dialogContext).pop(),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: isExporting
                        ? null
                        : () async {
                            setDialogState(() => isExporting = true);
                            try {
                              final sharedCount = await ChatExportService
                                  .instance
                                  .exportAndShareChat(
                                    context: dialogContext,
                                    sender: widget.sender,
                                    app: widget.app,
                                    asPdf: asPdf,
                                    includeMedia: includeMedia,
                                    isGroupChat: _isGroupChat,
                                    senderFilter: _selectedSenders.isEmpty
                                        ? null
                                        : _selectedSenders,
                                  );
                              if (dialogContext.mounted) {
                                Navigator.of(dialogContext).pop();
                              }
                              if (!mounted) return;
                              messenger.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    'Exported ${asPdf ? 'PDF' : 'TXT'} ($sharedCount file${sharedCount == 1 ? '' : 's'})',
                                  ),
                                ),
                              );
                            } catch (e) {
                              if (dialogContext.mounted) {
                                setDialogState(() => isExporting = false);
                              }
                              if (!mounted) return;
                              messenger.showSnackBar(
                                SnackBar(content: Text('Export failed: $e')),
                              );
                            }
                          },
                    child: isExporting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Export & Share'),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: _isSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: _exitSelectionMode,
              )
            : null,
        elevation: 0,
        flexibleSpace: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: _isGroupChat
                  ? [Colors.teal.shade800, Colors.cyan.shade900]
                  : [Colors.deepPurple.shade800, Colors.purple.shade900],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
        ),
        title: _isSelectionMode
            ? Text(
                '${_selectedMessageIds.length} Selected',
                style: const TextStyle(color: Colors.white),
              )
            : _isSearching
            ? TextField(
                controller: _searchController,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: 'Search messages...',
                  hintStyle: TextStyle(
                    color: Colors.white.withValues(alpha: 0.7),
                  ),
                  border: InputBorder.none,
                ),
                onChanged: _filterMessages,
              )
            : GestureDetector(
                onTap: () async {
                  final result = await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => ChatInfoScreen(
                        sender: widget.sender,
                        app: widget.app,
                        avatarPath: _avatarPath,
                        isGroupChat: _isGroupChat,
                        initialSenderFilter: _selectedSenders.length == 1
                            ? _selectedSenders.first
                            : null,
                      ),
                    ),
                  );

                  _handleChatInfoResult(result);
                },
                child: Row(
                  children: [
                    // Avatar
                    _buildAvatarWidget(),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _sanitizeText(widget.sender),
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                          Row(
                            children: [
                              _getAppIcon(widget.app, size: 12),
                              const SizedBox(width: 4),
                              Text(
                                _isGroupChat ? 'Group Chat' : 'Private Chat',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade300,
                                ),
                              ),
                              if (_messages.isNotEmpty) ...[
                                Flexible(
                                  child: Text(
                                    _selectedSenders.isNotEmpty
                                        ? ' • $_selectedSendersSum ${_selectedSendersSum == 1 ? 'message' : 'messages'}'
                                        : ' • $_totalMessageCount ${_totalMessageCount == 1 ? 'message' : 'messages'}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade400,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
        actions: _isSelectionMode
            ? [
                IconButton(
                  icon: Icon(
                    _selectedMessageIds
                            .map(
                              (id) =>
                                  _messages
                                      .firstWhere((message) => message.id == id)
                                      .isSaved ==
                                  true,
                            )
                            .every((saved) => saved)
                        ? Icons.bookmark
                        : Icons.bookmark_border,
                  ),
                  onPressed: _toggleSelectedSaved,
                  tooltip: 'Save selected messages',
                ),
                IconButton(
                  icon: const Icon(Icons.copy),
                  onPressed: _copySelected,
                ),
                IconButton(
                  icon: const Icon(Icons.share),
                  onPressed: _shareSelected,
                ),
              ]
            : [
                if (_isSearching && _matchIndices.isNotEmpty) ...[
                  Center(
                    child: Text(
                      '${_currentMatchIndex + 1}/${_matchIndices.length}',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_up),
                    onPressed: _currentMatchIndex < _matchIndices.length - 1
                        ? _nextMatch
                        : null,
                    tooltip: 'Older messages',
                  ),
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_down),
                    onPressed: _currentMatchIndex > 0 ? _previousMatch : null,
                    tooltip: 'Newer messages',
                  ),
                ],
                if (_isGroupChat)
                  IconButton(
                    icon: Icon(
                      _selectedSenders.isNotEmpty
                          ? Icons.filter_list_alt
                          : Icons.filter_list,
                      color: _selectedSenders.isNotEmpty
                          ? Colors.orangeAccent
                          : Colors.white,
                    ),
                    onPressed: _showFilterDialog,
                    tooltip: 'Filter by sender',
                  ),
                if (_hasSavedMessages)
                  IconButton(
                    icon: Icon(Icons.bookmark, color: Colors.amber.shade300),
                    onPressed: _showSavedMessage,
                    tooltip: 'Show saved message',
                  ),
                IconButton(
                  icon: Icon(_isSearching ? Icons.close : Icons.search),
                  onPressed: () {
                    setState(() {
                      if (_isSearching) {
                        _isSearching = false;
                        _searchController.clear();
                        _searchQuery = '';
                        _matchIndices.clear();
                        _currentMatchIndex = -1;
                        FocusScope.of(context).unfocus();
                      } else {
                        _isSearching = true;
                      }
                    });
                  },
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_vert),
                  onSelected: (value) {
                    if (value == 'export') {
                      _showExportDialog();
                    } else if (value == 'alerts') {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => KeywordAlertsScreen(
                            initialPattern: widget.sender,
                            initialMatchType: 'contact',
                          ),
                        ),
                      );
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'export',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.ios_share),
                        title: Text('Export Chat (TXT / PDF)'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'alerts',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.notifications_active_outlined),
                        title: Text('Keyword / Contact Alerts'),
                      ),
                    ),
                  ],
                ),
              ],
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black87],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: Column(
          children: [
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(
                        valueColor: AlwaysStoppedAnimation<Color>(
                          Colors.deepPurple,
                        ),
                      ),
                    )
                  : _messages.isEmpty
                  ? _buildEmptyState(
                      'No messages yet',
                      'Messages from ${_sanitizeText(widget.sender)} will appear here',
                    )
                  : _buildMessageList(),
            ),
            if (!_isSelectionMode) _buildGhostReplyBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildGhostReplyBar() {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: BoxDecoration(
          color: Colors.grey.shade900.withValues(alpha: 0.95),
          border: Border(
            top: BorderSide(color: Colors.grey.shade800),
          ),
        ),
        child: _canGhostReply
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: const BoxDecoration(
                          color: Colors.tealAccent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Expanded(
                        child: Text(
                          'Ghost Reply ready • Stays offline',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.tealAccent,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _showGhostReplyInfoDialog,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 2,
                          ),
                          child: Icon(
                            Icons.info_outline,
                            size: 16,
                            color: Colors.grey.shade400,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _replyController,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _sendGhostReply(),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                          ),
                          decoration: InputDecoration(
                            hintText: 'Ghost reply...',
                            hintStyle: TextStyle(
                              color: Colors.grey.shade500,
                              fontSize: 14,
                            ),
                            isDense: true,
                            filled: true,
                            fillColor: Colors.grey.shade800.withValues(
                              alpha: 0.75,
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Material(
                        color: Colors.tealAccent.shade700,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _isSendingGhostReply ? null : _sendGhostReply,
                          child: SizedBox(
                            width: 42,
                            height: 42,
                            child: Center(
                              child: _isSendingGhostReply
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.send_rounded,
                                      color: Colors.white,
                                      size: 20,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              )
            : Row(
                children: [
                  Icon(
                    Icons.visibility_off_outlined,
                    size: 16,
                    color: Colors.grey.shade500,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Ghost Reply unlocks when a new notification arrives',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.grey.shade400,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.refresh,
                      size: 18,
                      color: Colors.grey.shade400,
                    ),
                    tooltip: 'Check Ghost Reply availability',
                    visualDensity: VisualDensity.compact,
                    onPressed: _refreshGhostReplyStatus,
                  ),
                ],
              ),
      ),
    );
  }

  Widget _buildEmptyState(String title, String subtitle) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: Colors.grey.shade800.withValues(alpha: 0.5),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.chat_bubble_outline,
              size: 60,
              color: Colors.grey.shade600,
            ),
          ),
          const SizedBox(height: 20),
          Text(
            title,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w600,
              color: Colors.grey.shade500,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: TextStyle(fontSize: 14, color: Colors.grey.shade600),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _buildMessageList() {
    if (_displayItems.isEmpty) {
      if (_isSearching && _searchQuery.isNotEmpty) {
        return _buildEmptyState(
          'No matches',
          'Try searching with a different term',
        );
      }
      return _buildEmptyState(
        'No messages yet',
        'Messages from ${_sanitizeText(widget.sender)} will appear here',
      );
    }

    return ScrollablePositionedList.builder(
      padding: const EdgeInsets.all(16),
      reverse: true,
      itemCount: _displayItems.length,
      itemScrollController: _itemScrollController,
      itemPositionsListener: _itemPositionsListener,
      itemBuilder: (context, index) {
        return _buildListItem(index);
      },
    );
  }

  // Build either a date header or message bubble
  Widget _buildListItem(int index) {
    if (index < 0 || index >= _displayItems.length) {
      return const SizedBox.shrink();
    }

    final item = _displayItems[index];

    if (item.isHeader) {
      return _buildDateHeader(item.date!);
    } else {
      // Get the previous message (visually above) for grouping logic.
      // Since index 0 is at bottom, visually above is index + 1
      String? previousSenderName;
      if (index + 1 < _displayItems.length) {
        final prevItem = _displayItems[index + 1];
        if (!prevItem.isHeader && prevItem.message != null) {
          previousSenderName = _sanitizeText(
            prevItem.message!.senderName ?? prevItem.message!.sender,
          );
        }
      }

      final isMatched = _matchIndices.contains(index);
      final isCurrentMatch =
          _currentMatchIndex >= 0 &&
          _matchIndices.isNotEmpty &&
          _matchIndices[_currentMatchIndex] == index;

      return _buildMessageBubble(
        item.message!,
        previousSenderName,
        isMatched: isMatched,
        isCurrentMatch: isCurrentMatch,
        isSelected:
            item.message!.id != null &&
            _selectedMessageIds.contains(item.message!.id),
      );
    }
  }

  // Build date header widget
  Widget _buildDateHeader(DateTime date) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.grey.shade800.withValues(alpha: 0.8),
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.2),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Text(
            _formatDateHeader(date),
            style: TextStyle(
              fontSize: 13,
              color: Colors.grey.shade400,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.3,
            ),
          ),
        ),
      ),
    );
  }

  // Build sender avatar widget — tries to load the sender's actual DP file,
  // falls back to letter initial if not available
  Widget _buildSenderAvatar(
    String senderName,
    Color senderColor, {
    String? heroTag,
    bool enableTapToView = true,
  }) {
    // Try to find sender-specific avatar file saved by native code
    if (_avatarsDir != null) {
      final appPrefix = widget.app.contains('whatsapp')
          ? 'wa'
          : widget.app.contains('instagram')
          ? 'ig'
          : 'other';
      final safeName = senderName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final truncatedName = safeName.length > 50
          ? safeName.substring(0, 50)
          : safeName;
      final avatarFile = File(
        '$_avatarsDir/${appPrefix}_sender_$truncatedName.png',
      );

      if (avatarFile.existsSync()) {
        final avatarContainer = Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            image: DecorationImage(
              image: ResizeImage(
                FileImage(avatarFile),
                width: 100,
                height: 100,
              ),
              fit: BoxFit.cover,
            ),
            border: Border.all(
              color: senderColor.withValues(alpha: 0.5),
              width: 1,
            ),
          ),
        );

        if (!enableTapToView) return avatarContainer;

        final effectiveHeroTag = heroTag ?? 'sender_avatar_${senderName.hashCode}';
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openAvatarViewer(avatarFile.path, effectiveHeroTag),
          child: heroTag != null
              ? Hero(tag: heroTag, child: avatarContainer)
              : avatarContainer,
        );
      }
    }

    // Fallback: letter initial
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: senderColor.withValues(alpha: 0.2),
        shape: BoxShape.circle,
        border: Border.all(color: senderColor.withValues(alpha: 0.5), width: 1),
      ),
      child: Center(
        child: Text(
          senderName.isNotEmpty
              ? senderName.characters.first.toUpperCase()
              : '?',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.bold,
            color: senderColor,
          ),
        ),
      ),
    );
  }

  /// Show options menu when long-pressing a message (copy, view full image, etc.)
  void _showMessageOptions(BuildContext context, MessageModel message) {
    final senderName = _sanitizeText(message.senderName ?? message.sender);
    final hasImage =
        message.mediaPath != null &&
        message.mediaPath!.isNotEmpty &&
        File(message.mediaPath!).existsSync();
    final isMedia = _isGenericMediaLabel(message.message);
    final scaffoldMessenger = ScaffoldMessenger.of(context);

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.grey.shade900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Handle bar
              Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                  color: Colors.grey.shade600,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              // Message preview — show icon for media messages
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child:
                    isMedia &&
                        !hasImage &&
                        !_isAudioMessage(message, message.mediaPath) &&
                        !_isVideoMessage(message, message.mediaPath) &&
                        !_isDocumentMessage(message, message.mediaPath)
                    ? Row(
                        children: [
                          Icon(
                            _mediaTypeInfo(message.message).icon,
                            color: _mediaTypeInfo(message.message).color,
                            size: 16,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            _mediaTypeInfo(message.message).label,
                            style: TextStyle(
                              fontSize: 13,
                              color: Colors.grey.shade400,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ],
                      )
                    : Text(
                        truncateText(_getFallbackDisplayText(message), 100),
                        style: TextStyle(
                          fontSize: 13,
                          color: Colors.grey.shade400,
                          fontStyle: FontStyle.italic,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              const Divider(height: 1, color: Colors.grey),

              if (message.id != null)
                ListTile(
                  leading: Icon(
                    message.isSaved == true
                        ? Icons.bookmark
                        : Icons.bookmark_border,
                    color: Colors.white70,
                  ),
                  title: Text(
                    message.isSaved == true
                        ? 'Remove from saved messages'
                        : 'Save message',
                    style: const TextStyle(color: Colors.white),
                  ),
                  onTap: () => _toggleMessageSaved(message),
                ),

              // ── Document or Media options ──────────────────────────────
              if (hasImage &&
                  [
                    'pdf',
                    'doc',
                    'docx',
                    'csv',
                    'xls',
                    'xlsx',
                    'txt',
                    'ppt',
                    'pptx',
                    'zip',
                    'rar',
                  ].contains(
                    message.mediaPath!.toLowerCase().split('.').last,
                  )) ...[
                ListTile(
                  leading: const Icon(Icons.open_in_new, color: Colors.white70),
                  title: const Text(
                    'Open document',
                    style: TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _openDocument(message.mediaPath!);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.share, color: Colors.white70),
                  title: const Text(
                    'Share document',
                    style: TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    SharePlus.instance.share(
                      ShareParams(files: [XFile(message.mediaPath!)]),
                    );
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.copy, color: Colors.white70),
                  title: const Text(
                    'Copy document to clipboard',
                    style: TextStyle(color: Colors.white),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final ok = await NotificationService.instance
                        .copyMediaToClipboard(filePath: message.mediaPath!);
                    if (!mounted) return;
                    scaffoldMessenger.showSnackBar(
                      SnackBar(
                        content: Text(
                          ok
                              ? 'Document copied to clipboard'
                              : 'Failed to copy document',
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  },
                ),
              ] else if (hasImage) ...[
                () {
                  final ext = message.mediaPath!.toLowerCase().split('.').last;
                  final isVideo = [
                    'mp4',
                    'mov',
                    'avi',
                    'mkv',
                    '3gp',
                  ].contains(ext);
                  final isAudio = [
                    'opus',
                    'ogg',
                    'mp3',
                    'm4a',
                    'wav',
                    'aac',
                  ].contains(ext);
                  final mediaName = isVideo
                      ? 'video'
                      : (isAudio ? 'voice message' : 'image');
                  final heroTag = 'media_${message.id}';

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!isAudio)
                        ListTile(
                          leading: const Icon(
                            Icons.fullscreen,
                            color: Colors.white70,
                          ),
                          title: Text(
                            isVideo ? 'Play video' : 'View full image',
                            style: const TextStyle(color: Colors.white),
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            _openFullScreenImage(message.mediaPath!, heroTag);
                          },
                        ),
                      ListTile(
                        leading: const Icon(Icons.share, color: Colors.white70),
                        title: Text(
                          'Share $mediaName',
                          style: const TextStyle(color: Colors.white),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          final caption =
                              (!isMedia && message.message.trim().isNotEmpty)
                              ? message.message.trim()
                              : null;
                          SharePlus.instance.share(
                            ShareParams(
                              files: [XFile(message.mediaPath!)],
                              text: caption,
                            ),
                          );
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.copy, color: Colors.white70),
                        title: Text(
                          'Copy $mediaName to clipboard',
                          style: const TextStyle(color: Colors.white),
                        ),
                        onTap: () async {
                          Navigator.pop(ctx);
                          final caption =
                              (!isMedia && message.message.trim().isNotEmpty)
                              ? message.message.trim()
                              : null;
                          final ok = await NotificationService.instance
                              .copyMediaToClipboard(
                                filePath: message.mediaPath!,
                                text: caption,
                              );
                          if (!mounted) return;
                          scaffoldMessenger.showSnackBar(
                            SnackBar(
                              content: Text(
                                ok
                                    ? '${mediaName[0].toUpperCase()}${mediaName.substring(1)} copied to clipboard'
                                    : 'Failed to copy',
                              ),
                              duration: const Duration(seconds: 2),
                            ),
                          );
                        },
                      ),
                      ListTile(
                        leading: const Icon(
                          Icons.download,
                          color: Colors.white70,
                        ),
                        title: Text(
                          isAudio ? 'Save to Downloads' : 'Save to Gallery',
                          style: const TextStyle(color: Colors.white),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          _saveMediaFile(message.mediaPath!);
                        },
                      ),
                    ],
                  );
                }(),
              ],

              // ── Copy message text (when non-placeholder text exists or media has fallback text) ────
              if (_getFallbackDisplayText(message).trim().isNotEmpty &&
                  (!isMedia ||
                      hasImage ||
                      _isAudioMessage(message, message.mediaPath) ||
                      _isVideoMessage(message, message.mediaPath) ||
                      _isDocumentMessage(message, message.mediaPath))) ...[
                ListTile(
                  leading: const Icon(Icons.text_fields, color: Colors.white70),
                  title: const Text(
                    'Copy message text',
                    style: TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    Clipboard.setData(
                      ClipboardData(text: _getFallbackDisplayText(message)),
                    );
                    Navigator.pop(ctx);
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Message text copied to clipboard'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  },
                ),
                if (_isGroupChat)
                  ListTile(
                    leading: const Icon(
                      Icons.content_copy,
                      color: Colors.white70,
                    ),
                    title: const Text(
                      'Copy with sender info',
                      style: TextStyle(color: Colors.white),
                    ),
                    onTap: () {
                      final formattedTime = _formatMessageTime(
                        message.timestamp,
                      );
                      final textToCopy =
                          '[$formattedTime] $senderName: ${message.message}';
                      Clipboard.setData(ClipboardData(text: textToCopy));
                      Navigator.pop(ctx);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Message with sender info copied'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                  ),
              ],

              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHighlightText(String text, bool isCurrentMatch) {
    final wellFormedText = text.toWellFormed();
    if (_searchQuery.isEmpty) {
      return Text(
        wellFormedText,
        style: const TextStyle(fontSize: 15, color: Colors.white, height: 1.4),
      );
    }

    final queryStr = _searchQuery.toLowerCase();
    final lowerText = wellFormedText.toLowerCase();
    final spans = <TextSpan>[];
    int start = 0;

    while (true) {
      final index = lowerText.indexOf(queryStr, start);
      if (index == -1) {
        spans.add(
          TextSpan(text: wellFormedText.substring(start).toWellFormed()),
        );
        break;
      }

      if (index > start) {
        spans.add(
          TextSpan(text: wellFormedText.substring(start, index).toWellFormed()),
        );
      }

      spans.add(
        TextSpan(
          text: wellFormedText
              .substring(index, index + queryStr.length)
              .toWellFormed(),
          style: TextStyle(
            backgroundColor: isCurrentMatch
                ? Colors.orange
                : Colors.yellow.withValues(alpha: 0.5),
            color: isCurrentMatch ? Colors.black : Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
      );

      start = index + queryStr.length;
    }

    return RichText(
      text: TextSpan(
        style: const TextStyle(fontSize: 15, color: Colors.white, height: 1.4),
        children: spans,
      ),
    );
  }

  Widget _buildMessageBubble(
    MessageModel message,
    String? previousSenderName, {
    bool isMatched = false,
    bool isCurrentMatch = false,
    bool isSelected = false,
  }) {
    final senderName = _sanitizeText(message.senderName ?? message.sender);
    final isOutgoing = message.isOutgoing == true;

    // Determine if we should show the sender name header
    // Show it in group chats when the sender changes from the previous message
    bool showSenderHeader =
        !isOutgoing && _isGroupChat && senderName != previousSenderName;

    // Get sender color for group chats
    final senderColor = _getSenderColor(senderName);
    final maxBubbleWidth = MediaQuery.of(context).size.width * 0.78;

    return Padding(
      padding: EdgeInsets.only(bottom: 4, top: showSenderHeader ? 12 : 0),
      child: Column(
        crossAxisAlignment: isOutgoing
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          // Sender name header for group chats
          if (showSenderHeader) ...[
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 6),
              child: Row(
                children: [
                  _buildSenderAvatar(
                    senderName,
                    senderColor,
                    heroTag:
                        'msg_sender_avatar_${message.id ?? message.timestamp.microsecondsSinceEpoch}',
                  ),
                  const SizedBox(width: 8),
                  Text(
                    senderName,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: senderColor,
                    ),
                  ),
                ],
              ),
            ),
          ],
          // Message bubble — long press to select
          Align(
            alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxBubbleWidth),
              child: GestureDetector(
                onLongPress: () {
                  if (message.id != null) {
                    if (_isSelectionMode) {
                      _showMessageOptions(context, message);
                    } else {
                      setState(() {
                        _isSelectionMode = true;
                        _selectedMessageIds.add(message.id!);
                      });
                    }
                  } else {
                    _showMessageOptions(context, message);
                  }
                },
                onTap: () {
                  if (_isSelectionMode && message.id != null) {
                    _toggleSelection(message.id!);
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    gradient: isSelected
                        ? LinearGradient(
                            colors: [
                              Colors.blue.shade800.withValues(alpha: 0.8),
                              Colors.blue.shade900.withValues(alpha: 0.6),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          )
                        : isCurrentMatch
                        ? LinearGradient(
                            colors: [
                              Colors.orange.shade800.withValues(alpha: 0.9),
                              Colors.deepOrange.shade900.withValues(alpha: 0.8),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          )
                        : isOutgoing
                        ? LinearGradient(
                            colors: [
                              Colors.teal.shade800.withValues(alpha: 0.72),
                              Colors.deepPurple.shade800.withValues(
                                alpha: 0.65,
                              ),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          )
                        : LinearGradient(
                            colors: _isGroupChat
                                ? [
                                    senderColor.withValues(alpha: 0.15),
                                    senderColor.withValues(alpha: 0.08),
                                  ]
                                : [
                                    Colors.deepPurple.shade800.withValues(
                                      alpha: 0.5,
                                    ),
                                    Colors.purple.shade900.withValues(
                                      alpha: 0.3,
                                    ),
                                  ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: isSelected
                          ? Colors.blueAccent
                          : isCurrentMatch
                          ? Colors.orangeAccent
                          : isOutgoing
                          ? Colors.tealAccent.withValues(alpha: 0.45)
                          : _isGroupChat
                          ? senderColor.withValues(alpha: 0.3)
                          : Colors.deepPurple.shade600.withValues(alpha: 0.3),
                      width: (isCurrentMatch || isSelected) ? 2 : 1,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── Media content: real image OR placeholder ──────────────
                      _buildMediaContent(message, isCurrentMatch),
                      // ── Timestamp + read tick ─────────────────────────────────
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isOutgoing) ...[
                            const Icon(
                              Icons.visibility_off_rounded,
                              size: 12,
                              color: Colors.tealAccent,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Text(
                            _formatMessageTime(message.timestamp),
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.grey.shade500,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            message.isRead == true
                                ? Icons.done_all
                                : Icons.done,
                            size: 14,
                            color: message.isRead == true
                                ? Colors.blue.shade300
                                : Colors.grey.shade600,
                          ),
                          if (message.isSaved == true) ...[
                            const SizedBox(width: 5),
                            Icon(
                              Icons.bookmark,
                              size: 14,
                              color: Colors.amber.shade300,
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ══════════════════════════════════════════════════════════════════════

  // ══════════════════════════════════════════════════════════════════════
  // MEDIA RENDERING
  // ══════════════════════════════════════════════════════════════════════

  /// Decides what to render for a message's media content.
  bool _isCallText(String lower) {
    if (lower.contains('call') &&
        (lower.contains('missed') ||
            lower.contains('incoming') ||
            lower.contains('ongoing') ||
            lower.contains('ringing') ||
            lower.contains('ended'))) {
      return true;
    }
    return lower == 'voice call' ||
        lower == 'video call' ||
        lower == 'group call';
  }

  bool _isAudioMessage(MessageModel message, [String? mediaPath]) {
    final lower = message.message.trim().toLowerCase();
    // 1. Reactions: NEVER treat reactions as audio messages
    if (lower.startsWith('reacted ') || lower.startsWith('reacted to ')) {
      return false;
    }
    // 2. Call notifications: NEVER treat calls as audio messages
    if (_isCallText(lower)) return false;

    // Check media file extension
    final path = mediaPath ?? message.mediaPath;
    final ext = (path != null && path.contains('.'))
        ? path.toLowerCase().split('.').last
        : '';
    final isAudioExt = [
      'mp3',
      'm4a',
      'wav',
      'ogg',
      'opus',
      'aac',
    ].contains(ext);

    // Audio placeholders: WhatsApp notifications for audio/voice notes
    final isAudioPlaceholder =
        lower.startsWith('🎤') ||
        lower.startsWith('🎙') ||
        lower.startsWith('ptt-') ||
        lower.startsWith('aud-') ||
        lower == 'voice message' ||
        lower == 'voice note' ||
        lower == 'voice message omitted' ||
        lower == 'audio message' ||
        lower == 'audio omitted' ||
        RegExp(
          r'^[🎤🎙]\s*(?:voice|audio)?\s*(?:message|note)?(?:\s*\(\d+:\d+\))?$',
        ).hasMatch(lower) ||
        RegExp(
          r'^voice\s+(?:message|note)(?:\s*\(\d+:\d+\))?$',
        ).hasMatch(lower) ||
        RegExp(r'^(?:voice|audio)\s*\(\d+:\d+\)$').hasMatch(lower);

    // Only return true if it is an explicit audio placeholder, or if it is an audio file and message is empty or placeholder
    return isAudioPlaceholder ||
        (isAudioExt && (lower.isEmpty || isAudioPlaceholder));
  }

  bool _isVideoMessage(MessageModel message, [String? mediaPath]) {
    final lower = message.message.trim().toLowerCase();
    // 1. Reactions: NEVER treat reactions as video messages
    if (lower.startsWith('reacted ') || lower.startsWith('reacted to ')) {
      return false;
    }
    // 2. Call notifications: NEVER treat calls as video messages
    if (_isCallText(lower)) return false;

    // Check media file extension
    final path = mediaPath ?? message.mediaPath;
    final ext = (path != null && path.contains('.'))
        ? path.toLowerCase().split('.').last
        : '';
    final isVideoExt = ['mp4', 'mov', 'avi', 'mkv', '3gp'].contains(ext);

    // Video placeholders: WhatsApp notifications for videos
    final isVideoPlaceholder =
        lower.startsWith('🎥') ||
        lower.startsWith('📹') ||
        lower.startsWith('vid-') ||
        lower == 'video message' ||
        lower == 'video omitted' ||
        RegExp(r'^[🎥📹]\s*video(?:\s*\(\d+:\d+\))?$').hasMatch(lower) ||
        RegExp(r'^video\s*\(\d+:\d+\)$').hasMatch(lower);

    // Only return true if it is an explicit video placeholder, or if it is a video file and message is empty or placeholder
    return isVideoPlaceholder ||
        (isVideoExt && (lower.isEmpty || isVideoPlaceholder));
  }

  bool _isDocumentMessage(MessageModel message, [String? mediaPath]) {
    final lower = message.message.trim().toLowerCase();
    // 1. Reactions: NEVER treat reactions as document messages
    if (lower.startsWith('reacted ') || lower.startsWith('reacted to ')) {
      return false;
    }
    // 2. Call notifications
    if (_isCallText(lower)) return false;

    // Check media file extension
    final path = mediaPath ?? message.mediaPath;
    final ext = (path != null && path.contains('.'))
        ? path.toLowerCase().split('.').last
        : '';
    final isDocExt = [
      'pdf',
      'doc',
      'docx',
      'csv',
      'xls',
      'xlsx',
      'txt',
      'ppt',
      'pptx',
      'zip',
      'rar',
      'apk',
    ].contains(ext);

    final isDocPlaceholder =
        lower.startsWith('📄') ||
        lower.startsWith('📎') ||
        lower.startsWith('doc-') ||
        lower == 'document omitted' ||
        RegExp(r'\.(pdf|docx?|xlsx?|pptx?|txt|zip|rar|csv)$').hasMatch(lower);

    return isDocPlaceholder ||
        (isDocExt && (lower.isEmpty || isDocPlaceholder));
  }

  String _formatVoiceNoteFallbackText(String rawMessage) {
    final trimmed = rawMessage.trim();
    final durationMatch = RegExp(r'\(\d+:\d+\)').firstMatch(trimmed);
    if (durationMatch != null) {
      if (trimmed.startsWith('🎤')) {
        return trimmed;
      }
      return '🎤 Voice message ${durationMatch.group(0)}';
    }
    return trimmed.startsWith('🎤') ? trimmed : '🎤 Voice message';
  }

  String _formatVideoFallbackText(String rawMessage) {
    final trimmed = rawMessage.trim();
    final durationMatch = RegExp(r'\(\d+:\d+\)').firstMatch(trimmed);
    if (durationMatch != null) {
      if (trimmed.startsWith('🎥') || trimmed.startsWith('📹')) {
        return trimmed;
      }
      return '🎥 Video ${durationMatch.group(0)}';
    }
    return (trimmed.startsWith('🎥') || trimmed.startsWith('📹'))
        ? trimmed
        : '🎥 Video';
  }

  String _formatDocumentFallbackText(String rawMessage, [String? mediaPath]) {
    final trimmed = rawMessage.trim();
    final fileName = (mediaPath != null && mediaPath.isNotEmpty)
        ? mediaPath.split(Platform.pathSeparator).last
        : '';

    if (trimmed.isNotEmpty) {
      final clean = _cleanDocumentCaption(trimmed);
      final lowerClean = clean.toLowerCase();
      if (lowerClean != 'document' &&
          lowerClean != 'file' &&
          lowerClean != 'document omitted' &&
          lowerClean.isNotEmpty) {
        return clean;
      }
    }

    if (fileName.isNotEmpty && fileName.toLowerCase() != 'document') {
      return fileName;
    }

    if (trimmed.isNotEmpty) return trimmed;
    return 'Document';
  }

  String _getFallbackDisplayText(MessageModel message) {
    if (_isAudioMessage(message, message.mediaPath)) {
      return _formatVoiceNoteFallbackText(message.message);
    }
    if (_isDocumentMessage(message, message.mediaPath)) {
      return _formatDocumentFallbackText(message.message, message.mediaPath);
    }
    if (_isVideoMessage(message, message.mediaPath)) {
      return _formatVideoFallbackText(message.message);
    }
    return message.message;
  }

  /// Dispatches media rendering based on physical file availability:
  ///   1. Call notification            → always plain text
  ///   2. File exists at mediaPath     → render actual image / video / audio / doc
  ///   3. Unloaded Voice Note / Video  → fallback text bubble with emoji and duration
  ///   4. Unloaded Document            → document filename/caption as text bubble
  ///   5. Missing/Uncaptured Photo     → styled placeholder or missing card
  ///   6. Everything else              → plain text
  Widget _buildMediaContent(MessageModel message, bool isCurrentMatch) {
    final isWhatsApp = message.app.toLowerCase().contains('whatsapp');
    final mediaPath = message.mediaPath;
    final lowerMsg = message.message.trim().toLowerCase();

    final isCallNotif = _isCallText(lowerMsg);

    // Verify that the message belongs to the current conversation
    final msgSender = message.sender.trim().toLowerCase();
    final currentChat = widget.sender.trim().toLowerCase();
    final msgSenderName = (message.senderName ?? '').trim().toLowerCase();
    final isMatchingChat =
        msgSender == currentChat ||
        (msgSenderName.isNotEmpty && msgSenderName == currentChat) ||
        (message.isGroupChat == true);

    // ── Case 1: Call notifications → plain text ──────────────────────────
    if (isCallNotif) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildHighlightText(_sanitizeText(message.message), isCurrentMatch),
          const SizedBox(height: 6),
        ],
      );
    }

    // ── Case 2: File exists on disk → render actual media ────────────────
    final hasPhysicalFile =
        isWhatsApp &&
        isMatchingChat &&
        mediaPath != null &&
        mediaPath.isNotEmpty &&
        File(mediaPath).existsSync();

    if (hasPhysicalFile) {
      final isGeneric = _isGenericMediaLabel(message.message, mediaPath);
      final hasCaption = !isGeneric && message.message.trim().isNotEmpty;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildRealImage(message, mediaPath),
          if (hasCaption) ...[
            const SizedBox(height: 6),
            _buildHighlightText(
              _sanitizeText(_cleanDocumentCaption(message.message)),
              isCurrentMatch,
            ),
          ],
          const SizedBox(height: 8),
        ],
      );
    }

    // ── Case 3: Media cannot be loaded on disk (unloaded / uncaptured / missing) ─
    if (isWhatsApp && isMatchingChat) {
      // Audio / Voice note: show "🎤 Voice message (0:02)" text
      if (_isAudioMessage(message, mediaPath)) {
        final text = _formatVoiceNoteFallbackText(message.message);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHighlightText(_sanitizeText(text), isCurrentMatch),
            const SizedBox(height: 6),
          ],
        );
      }

      // Document: show document name as text
      if (_isDocumentMessage(message, mediaPath)) {
        final docName = _formatDocumentFallbackText(message.message, mediaPath);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHighlightText(_sanitizeText(docName), isCurrentMatch),
            const SizedBox(height: 6),
          ],
        );
      }

      // Video: show "🎤 Video (0:05)" text
      if (_isVideoMessage(message, mediaPath)) {
        final text = _formatVideoFallbackText(message.message);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHighlightText(_sanitizeText(text), isCurrentMatch),
            const SizedBox(height: 6),
          ],
        );
      }

      // If mediaPath was recorded but photo file is gone
      if (mediaPath != null && mediaPath.isNotEmpty) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildMissingMediaCard(mediaPath),
            const SizedBox(height: 8),
          ],
        );
      }

      // Photo / sticker placeholder when never captured
      if (_isGenericMediaLabel(message.message)) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildMediaPlaceholder(message.message, isWhatsApp: isWhatsApp),
            const SizedBox(height: 8),
          ],
        );
      }
    }

    // ── Case 4: Plain text ────────────────────────────────────────────────
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHighlightText(_sanitizeText(message.message), isCurrentMatch),
        const SizedBox(height: 6),
      ],
    );
  }

  /// Renders the captured image, video/audio placeholder, or document card.
  Widget _buildRealImage(MessageModel message, String path) {
    final heroTag = 'media_${message.id}';
    final ext = path.toLowerCase().split('.').last;
    final isVideo = ['mp4', 'mov', 'avi', 'mkv'].contains(ext);
    final isAudio = ['mp3', 'm4a', 'wav', 'ogg', 'opus', 'aac'].contains(ext);
    final isDoc = [
      'pdf',
      'doc',
      'docx',
      'csv',
      'xls',
      'xlsx',
      'txt',
      'ppt',
      'pptx',
      'zip',
      'rar',
    ].contains(ext);
    final mediaType = isVideo
        ? 'video'
        : (isAudio ? 'audio' : (isDoc ? 'document' : 'image'));

    if (isDoc) {
      return _buildDocumentCard(message, path, ext);
    }

    return GestureDetector(
      onTap: () => _openFullScreenImage(path, heroTag, type: mediaType),
      child: Hero(
        tag: heroTag,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: (isVideo || isAudio)
              ? Stack(
                  alignment: Alignment.center,
                  children: [
                    if (isVideo)
                      SizedBox(
                        width: double.infinity,
                        height: 220,
                        child: VideoThumbnailWidget(videoPath: path),
                      )
                    else
                      Container(
                        width: double.infinity,
                        height: 220,
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.15),
                          border: Border.all(
                            color: Colors.orange.withValues(alpha: 0.3),
                          ),
                        ),
                        child: const Center(
                          child: Icon(
                            Icons.mic,
                            color: Colors.orange,
                            size: 64,
                          ),
                        ),
                      ),

                    // Play overlay for both video and audio
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 38,
                      ),
                    ),

                    // Optional label for Audio
                    if (isAudio)
                      Positioned(
                        bottom: 24,
                        child: Text(
                          'Voice Note',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: Colors.white.withValues(alpha: 0.9),
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ),
                  ],
                )
              : Stack(
                  children: [
                    Image.file(
                      File(path),
                      fit: BoxFit.cover,
                      width: double.infinity,
                      height: 220,
                      cacheWidth: 800,
                      errorBuilder: (_, __, ___) => _buildImageError(),
                    ),
                    // Tap-to-expand affordance
                    Positioned(
                      bottom: 8,
                      right: 8,
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Icon(
                          Icons.fullscreen,
                          color: Colors.white,
                          size: 18,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  /// Interactive document card for PDF, Word, Excel/CSV, Text, and other files.
  Widget _buildDocumentCard(MessageModel message, String path, String ext) {
    final file = File(path);
    final fileName = path.split(Platform.pathSeparator).last;
    String fileSizeStr = '';
    try {
      if (file.existsSync()) {
        final bytes = file.lengthSync();
        if (bytes < 1024) {
          fileSizeStr = '$bytes B';
        } else if (bytes < 1024 * 1024) {
          fileSizeStr = '${(bytes / 1024).toStringAsFixed(1)} KB';
        } else {
          fileSizeStr = '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
        }
      }
    } catch (_) {}

    final (docIcon, docColor, docLabel) = switch (ext) {
      'pdf' => (
        Icons.picture_as_pdf_rounded,
        Colors.red.shade400,
        'PDF Document',
      ),
      'doc' || 'docx' => (
        Icons.description_rounded,
        Colors.blue.shade400,
        'Word Document',
      ),
      'csv' || 'xls' || 'xlsx' => (
        Icons.table_chart_rounded,
        Colors.green.shade400,
        'Spreadsheet / CSV',
      ),
      'ppt' || 'pptx' => (
        Icons.slideshow_rounded,
        Colors.orange.shade400,
        'Presentation',
      ),
      'zip' ||
      'rar' => (Icons.folder_zip_rounded, Colors.amber.shade400, 'Archive'),
      _ => (Icons.insert_drive_file_rounded, Colors.teal.shade300, 'Document'),
    };

    return GestureDetector(
      onTap: () => _openDocument(path),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: docColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: docColor.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: docColor.withValues(alpha: 0.2),
                shape: BoxShape.circle,
              ),
              child: Icon(docIcon, color: docColor, size: 24),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    fileName,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: docColor.withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          ext.toUpperCase(),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: docColor,
                          ),
                        ),
                      ),
                      if (fileSizeStr.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          fileSizeStr,
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade400,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.open_in_new_rounded,
                color: Colors.white70,
                size: 18,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Opens any document (PDF, Word, CSV, etc.) using default viewer app via Android FileProvider.
  Future<void> _openDocument(String path) async {
    try {
      final success = await NotificationService.instance.openFile(path);
      if (!success && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open file'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not open file: $e'),
          ),
        );
      }
    }
  }

  /// Save media file (image/video to gallery, audio to downloads)
  Future<void> _saveMediaFile(String path) async {
    try {
      final ext = path.toLowerCase().split('.').last;
      final isVideo = ['mp4', 'mov', 'avi', 'mkv', '3gp'].contains(ext);
      final isAudio = ['mp3', 'm4a', 'wav', 'ogg', 'opus', 'aac'].contains(ext);

      final hasAccess = await Gal.hasAccess();
      if (!hasAccess) {
        await Gal.requestAccess();
      }

      if (isVideo) {
        await Gal.putVideo(path);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Video saved to Gallery'),
            ),
          );
        }
      } else if (isAudio) {
        final downloads = Directory('/storage/emulated/0/Download/SilentSave');
        if (!await downloads.exists()) {
          await downloads.create(recursive: true);
        }
        final fileName = path.split(Platform.pathSeparator).last;
        await File(path).copy('${downloads.path}/$fileName');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Audio saved to Downloads/SilentSave'),
            ),
          );
        }
      } else {
        await Gal.putImage(path);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Image saved to Gallery'),
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error saving media: $e'),
          ),
        );
      }
    }
  }

  /// Styled placeholder for media messages where the file wasn't captured
  /// (e.g. the notification carried no BigPicture, or SAF is not yet set up).
  Widget _buildMediaPlaceholder(String rawLabel, {required bool isWhatsApp}) {
    final info = _mediaTypeInfo(rawLabel);
    return GestureDetector(
      onTap: () async {
        final String text;
        if (isWhatsApp) {
          final hasSaf = await NotificationService.instance
              .getSafPermissionStatus();
          text = hasSaf
              ? 'Media not found on device. It may have been deleted before downloading, or Auto-Download is disabled in WhatsApp.'
              : 'Full media capture coming — grant WhatsApp folder access in Settings.';
        } else {
          text =
              'Instagram media cannot be saved automatically as it is not downloaded to your device storage.';
        }

        if (!mounted) return;

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(info.icon, color: Colors.black87, size: 16),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    text,
                    style: const TextStyle(fontSize: 13, color: Colors.black87),
                  ),
                ),
              ],
            ),
            duration: const Duration(seconds: 4),
          ),
        );
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          gradient: LinearGradient(
            colors: [
              info.color.withValues(alpha: 0.18),
              info.color.withValues(alpha: 0.08),
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          border: Border.all(
            color: info.color.withValues(alpha: 0.35),
            width: 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: info.color.withValues(alpha: 0.2),
                shape: BoxShape.circle,
              ),
              child: Icon(info.icon, color: info.color, size: 24),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    info.label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Tap to learn more',
                    style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              color: info.color.withValues(alpha: 0.6),
              size: 20,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildImageError() {
    return Container(
      height: 80,
      color: Colors.grey.shade900,
      child: Center(
        child: Icon(
          Icons.broken_image_outlined,
          color: Colors.grey.shade600,
          size: 32,
        ),
      ),
    );
  }

  /// Compact card for a mediaPath that was recorded in the DB but whose file
  /// is no longer available on disk (deleted, moved, or cleared by the OS).
  Widget _buildMissingMediaCard(String path) {
    final ext = path.toLowerCase().split('.').last;
    final isVideo = ['mp4', 'mov', 'avi', 'mkv', '3gp'].contains(ext);
    final isAudio = ['mp3', 'm4a', 'wav', 'ogg', 'opus', 'aac'].contains(ext);
    final (icon, color, label) = isVideo
        ? (Icons.videocam_rounded, Colors.blue.shade300, 'Video')
        : isAudio
        ? (Icons.mic_rounded, Colors.orange.shade300, 'Voice Note')
        : (Icons.image_not_supported_rounded, Colors.grey.shade400, 'Photo');

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          Icon(icon, color: color.withValues(alpha: 0.6), size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '$label · No longer available',
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade500,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openFullScreenImage(
    String path,
    String heroTag, {
    String? type,
  }) async {
    final allMedia = await DatabaseHelper.instance.getMediaMessagesBySender(
      widget.sender,
    );
    int index = allMedia.indexWhere((m) => m.mediaPath == path);
    if (index == -1) index = 0;

    List<String> paths = allMedia.map((m) => m.mediaPath!).toList();
    List<String> heroTags = allMedia.map((m) => 'media_${m.id}').toList();

    if (paths.isEmpty) {
      paths = [path];
      heroTags = [heroTag];
      index = 0;
    } else {
      heroTags[index] = heroTag;
    }

    if (mounted) {
      Navigator.of(context).push(
        PageRouteBuilder(
          opaque: false,
          barrierColor: Colors.black.withValues(alpha: 0.92),
          pageBuilder: (ctx, animation, _) {
            return FadeTransition(
              opacity: animation,
              child: FullScreenMediaViewer(
                paths: paths,
                heroTags: heroTags,
                initialIndex: index,
                type: type,
                reverseOrder: true,
              ),
            );
          },
        ),
      );
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // MEDIA TYPE HELPERS
  // ══════════════════════════════════════════════════════════════════════

  /// Returns true if [text] is a generic notification label that adds no
  /// meaningful information when a media image/document is already shown, OR when we
  /// want to show a media placeholder instead of raw text.
  bool _isGenericMediaLabel(String text, [String? mediaPath]) {
    final lower = text.trim().toLowerCase();
    // 0. Reactions: NEVER treat reactions as media labels
    if (lower.startsWith('reacted ') || lower.startsWith('reacted to ')) {
      return false;
    }

    // Call notifications are NOT media labels
    if (lower.contains('call') &&
        (lower.contains('missed') ||
            lower.contains('incoming') ||
            lower.contains('ongoing') ||
            lower.contains('ringing') ||
            lower.contains('ended'))) {
      return false;
    }
    if (lower == 'voice call' ||
        lower == 'video call' ||
        lower == 'group call') {
      return false;
    }

    // Exact label matches (WhatsApp notification text)
    const labels = {
      'photo',
      'image',
      'video',
      'sticker',
      'gif',
      'image omitted',
      'video omitted',
      'audio omitted',
      'sticker omitted',
      'voice message',
      'voice message omitted',
      'audio',
      'contact card',
      'location',
      'live location',
      'document',
      'document omitted',
      'file',
      'sent a photo',
      'sent a video',
      'sent a picture',
      'sent an audio',
      'sent a voice message',
      'sent a document',
      'sent a sticker',
      'sent a gif',
    };
    if (labels.contains(lower)) return true;

    // Emoji-prefixed labels WhatsApp uses in BigText (e.g. "📷 Photo", "🎤 Voice message")
    // If text starts with an emoji prefix, check what remains after stripping the emoji.
    // If the stripped text is empty or a generic label, it IS a generic label.
    // If there is other user text (e.g. "📷 Location: DHA SUFFA UNIVERSITY..."), it is a REAL CAPTION!
    final strippedEmoji = lower
        .replaceFirst(RegExp(r'^[📷📹🎤🎵🎞🗺📍👤🎥🖼🎙]\s*'), '')
        .trim();
    if (strippedEmoji != lower) {
      if (strippedEmoji.isEmpty || labels.contains(strippedEmoji)) return true;
      // Duration tag like "voice message (0:02)"
      if (RegExp(
        r'^(?:voice|audio)?\s*(?:message|note)?(?:\s*\(\d+:\d+\))?$',
      ).hasMatch(strippedEmoji))
        return true;
      if (RegExp(r'^video(?:\s*\(\d+:\d+\))?$').hasMatch(strippedEmoji))
        return true;
      return false; // Contains a real caption or user message text!
    }

    // Document file summary patterns like "📄 filename.pdf (1 page)" or "📄 Document"
    if (lower.startsWith('📄') || lower.startsWith('📎')) {
      final withoutEmoji = lower.replaceFirst(RegExp(r'^[📄📎]\s*'), '').trim();
      if (withoutEmoji.isEmpty ||
          withoutEmoji == 'document' ||
          withoutEmoji == 'file') {
        return true;
      }
      // Ends with (N page) or (N pages)
      if (RegExp(r'\([^)]*page[s]?\)$').hasMatch(withoutEmoji)) return true;
      // If a media file is attached, check if withoutEmoji is just the file's name
      if (mediaPath != null) {
        final fName = mediaPath
            .split(Platform.pathSeparator)
            .last
            .toLowerCase();
        final fBase = fName.contains('.')
            ? fName.substring(0, fName.lastIndexOf('.'))
            : fName;
        final fBaseNorm = fBase.replaceAll('_', ' ');
        if (withoutEmoji == fName ||
            withoutEmoji == fBase ||
            withoutEmoji == fBaseNorm) {
          return true;
        }
      }
    }

    // WhatsApp business/group media patterns: "Name: 📷 Photo" or "Name: image"
    final colonIdx = lower.indexOf(':');
    if (colonIdx > 0 && colonIdx < lower.length - 1) {
      final afterColon = lower.substring(colonIdx + 1).trim();
      if (labels.contains(afterColon)) return true;
      final strippedAfterColon = afterColon
          .replaceFirst(RegExp(r'^[📷📹🎤🎵🎞🗺📍👤🎥🖼🎙]\s*'), '')
          .trim();
      if (strippedAfterColon != afterColon &&
          (strippedAfterColon.isEmpty || labels.contains(strippedAfterColon))) {
        return true;
      }
    }

    return false;
  }

  /// Cleans redundant WhatsApp media emoji prefixes (e.g. "📷 ", "📄 ") from captions
  String _cleanMediaCaption(String caption) {
    if (caption.startsWith('📄') || caption.startsWith('📎')) {
      final cleaned = caption.replaceFirst(RegExp(r'^[📄📎]\s*'), '').trim();
      if (cleaned.isNotEmpty) return cleaned;
    }
    if (caption.startsWith('📷') || caption.startsWith('🖼')) {
      final cleaned = caption.replaceFirst(RegExp(r'^[📷🖼]\s*'), '').trim();
      if (cleaned.isNotEmpty &&
          cleaned.toLowerCase() != 'photo' &&
          cleaned.toLowerCase() != 'image') {
        return cleaned;
      }
    }
    return caption;
  }

  /// Cleans redundant WhatsApp document prefixes from user captions
  String _cleanDocumentCaption(String caption) {
    return _cleanMediaCaption(caption);
  }

  _MediaTypeInfo _mediaTypeInfo(String rawLabel) {
    final lower = rawLabel.trim().toLowerCase();
    if (lower.contains('call')) {
      final isVideo = lower.contains('video');
      return _MediaTypeInfo(
        icon: isVideo ? Icons.videocam_off_rounded : Icons.phone_missed_rounded,
        color: Colors.red.shade400,
        label: isVideo ? 'Missed Video Call' : 'Missed Call',
      );
    }
    if (lower.startsWith('🎤') ||
        lower.startsWith('🎙') ||
        lower.startsWith('ptt-') ||
        lower.startsWith('aud-') ||
        lower == 'voice message' ||
        lower == 'voice note' ||
        lower == 'audio') {
      return _MediaTypeInfo(
        icon: Icons.mic_rounded,
        color: Colors.deepPurple.shade300,
        label: 'Voice Message',
      );
    }
    if (lower.startsWith('🎥') ||
        lower.startsWith('📹') ||
        lower.startsWith('vid-') ||
        lower == 'video' ||
        lower == 'video message') {
      return _MediaTypeInfo(
        icon: Icons.videocam_rounded,
        color: Colors.blue.shade300,
        label: 'Video',
      );
    }
    if (lower.contains('sticker') ||
        lower.contains('gif') ||
        lower.startsWith('stk-')) {
      return _MediaTypeInfo(
        icon: Icons.emoji_emotions_rounded,
        color: Colors.amber.shade300,
        label: 'Sticker / GIF',
      );
    }
    if (lower.startsWith('📄') ||
        lower.startsWith('📎') ||
        lower.startsWith('doc-') ||
        lower == 'document' ||
        lower == 'file' ||
        lower.endsWith('.pdf') ||
        lower.endsWith('.doc') ||
        lower.endsWith('.docx') ||
        lower.endsWith('.xls') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.csv')) {
      final isPdf = lower.contains('.pdf');
      return _MediaTypeInfo(
        icon: isPdf
            ? Icons.picture_as_pdf_rounded
            : Icons.insert_drive_file_rounded,
        color: isPdf ? Colors.red.shade400 : Colors.teal.shade300,
        label: isPdf ? 'PDF Document' : 'Document',
      );
    }
    // Strict match for location sharing only — NEVER match sentences containing "location"
    if (lower == 'location' ||
        lower == 'live location' ||
        lower == '📍 location' ||
        lower == '🗺 live location' ||
        lower == '🗺 location' ||
        lower == '📍 live location' ||
        lower == '📍' ||
        lower == '🗺') {
      return _MediaTypeInfo(
        icon: Icons.location_on_rounded,
        color: Colors.red.shade300,
        label: 'Location',
      );
    }
    // Default: image / photo
    return _MediaTypeInfo(
      icon: Icons.image_rounded,
      color: Colors.green.shade300,
      label: 'Photo',
    );
  }
}
// ══════════════════════════════════════════════════════════════════════
// MODELS
// ══════════════════════════════════════════════════════════════════════

class _MediaTypeInfo {
  final IconData icon;
  final Color color;
  final String label;
  const _MediaTypeInfo({
    required this.icon,
    required this.color,
    required this.label,
  });
}

// Helper class for list items (either date header or message)
class _ListItem {
  final bool isHeader;
  final DateTime? date;
  final MessageModel? message;
  final int? messageIndex;

  _ListItem({
    required this.isHeader,
    this.date,
    this.message,
    this.messageIndex,
  });
}
