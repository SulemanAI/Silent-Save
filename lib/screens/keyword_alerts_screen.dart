import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../services/keyword_alert_service.dart';
import '../utils/text_sanitizer.dart';
import 'conversation_screen.dart';

/// Manage keyword & contact alert rules and view triggered alert matches.
class KeywordAlertsScreen extends StatefulWidget {
  final String? initialPattern;
  final String initialMatchType;

  const KeywordAlertsScreen({
    super.key,
    this.initialPattern,
    this.initialMatchType = 'both',
  });

  @override
  State<KeywordAlertsScreen> createState() => _KeywordAlertsScreenState();
}

class _KeywordAlertsScreenState extends State<KeywordAlertsScreen> {
  bool _isLoading = true;
  bool _alertsEnabled = true;
  List<KeywordAlertRule> _rules = const [];
  List<KeywordAlertHit> _hits = const [];

  @override
  void initState() {
    super.initState();
    KeywordAlertService.instance.alertsUpdatedNotifier.addListener(
      _onAlertsUpdated,
    );
    _loadData().then((_) {
      if (mounted &&
          widget.initialPattern != null &&
          widget.initialPattern!.trim().isNotEmpty) {
        _openAddRuleDialog(
          initialPattern: widget.initialPattern!.trim(),
          initialMatchType: widget.initialMatchType,
        );
      }
    });
  }

  @override
  void dispose() {
    KeywordAlertService.instance.alertsUpdatedNotifier.removeListener(
      _onAlertsUpdated,
    );
    super.dispose();
  }

  void _onAlertsUpdated() {
    if (mounted) _loadData();
  }

  Future<void> _loadData() async {
    final enabled = await KeywordAlertService.instance.isAlertsEnabled();
    final rules = await KeywordAlertService.instance.getRules(reload: true);
    final hits = await KeywordAlertService.instance.getHits(reload: true);
    if (!mounted) return;
    setState(() {
      _alertsEnabled = enabled;
      _rules = rules;
      _hits = hits;
      _isLoading = false;
    });
  }

  Future<void> _openAddRuleDialog({
    String? initialPattern,
    String initialMatchType = 'both',
  }) async {
    final created = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) => _AddKeywordRuleDialog(
        initialPattern: initialPattern,
        initialMatchType: initialMatchType,
      ),
    );
    if (created == null) return;
    await KeywordAlertService.instance.addRule(
      pattern: created['pattern'] ?? '',
      matchType: created['matchType'] ?? 'both',
      appFilter: created['appFilter'] ?? 'all',
    );
    await _loadData();
  }

  String _matchTypeLabel(String matchType) {
    switch (matchType) {
      case 'keyword':
        return 'Keyword';
      case 'contact':
        return 'Contact';
      default:
        return 'Keyword & Contact';
    }
  }

  String _appFilterLabel(String appFilter) {
    switch (appFilter) {
      case 'whatsapp':
        return 'WhatsApp';
      case 'instagram':
        return 'Instagram';
      default:
        return 'All Apps';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Keyword & Contact Alerts',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.deepPurple.shade800,
        actions: [
          if (_hits.isNotEmpty)
            TextButton(
              onPressed: () async {
                await KeywordAlertService.instance.clearHits();
                await _loadData();
              },
              child: const Text(
                'Clear Log',
                style: TextStyle(color: Colors.amberAccent),
              ),
            ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openAddRuleDialog(),
        backgroundColor: Colors.deepPurpleAccent,
        icon: const Icon(Icons.add_alert_rounded, color: Colors.white),
        label: const Text(
          'Add Alert',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _loadData,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 88),
                  children: [
                    _buildMasterToggleCard(),
                    const SizedBox(height: 18),
                    _buildRulesSection(),
                    const SizedBox(height: 22),
                    _buildHitsSection(),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildMasterToggleCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: _alertsEnabled
              ? Colors.amberAccent.withValues(alpha: 0.45)
              : Colors.grey.shade800,
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.notifications_active_outlined,
            color: _alertsEnabled ? Colors.amberAccent : Colors.grey,
            size: 24,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Enable Alert Notifications',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Notify immediately when a matching keyword or contact arrives.',
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
                ),
              ],
            ),
          ),
          Switch(
            value: _alertsEnabled,
            activeThumbColor: Colors.amberAccent,
            onChanged: (val) async {
              setState(() => _alertsEnabled = val);
              await KeywordAlertService.instance.setAlertsEnabled(val);
            },
          ),
        ],
      ),
    );
  }

  Widget _buildRulesSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'Alert Rules',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const Spacer(),
            Text(
              '${_rules.length} rule${_rules.length == 1 ? '' : 's'}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (_rules.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.grey.shade900.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.grey.shade800),
            ),
            child: Text(
              'No alert rules yet. Tap "Add Alert" to watch for specific words (e.g. "urgent", "OTP") or contacts.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade400),
            ),
          )
        else
          ..._rules.map(
            (rule) => Card(
              margin: const EdgeInsets.only(bottom: 8),
              color: Colors.grey.shade900.withValues(alpha: 0.85),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: Colors.grey.shade800),
              ),
              child: ListTile(
                title: Text(
                  rule.pattern,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: rule.enabled ? Colors.white : Colors.grey.shade500,
                  ),
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '${_matchTypeLabel(rule.matchType)} • ${_appFilterLabel(rule.appFilter)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.grey.shade400,
                    ),
                  ),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Switch(
                      value: rule.enabled,
                      activeThumbColor: Colors.tealAccent,
                      onChanged: (v) async {
                        await KeywordAlertService.instance.toggleRule(
                          rule.id,
                          v,
                        );
                        await _loadData();
                      },
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                        size: 20,
                      ),
                      onPressed: () async {
                        await KeywordAlertService.instance.deleteRule(rule.id);
                        await _loadData();
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildHitsSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'Recent Matches',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const Spacer(),
            Text(
              '${_hits.length}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (_hits.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.grey.shade900.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.grey.shade800),
            ),
            child: Text(
              'No matched messages logged yet.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade500),
            ),
          )
        else
          ..._hits.map((hit) {
            final dt = DateTime.fromMillisecondsSinceEpoch(hit.timestampMs);
            return Card(
              margin: const EdgeInsets.only(bottom: 8),
              color: Colors.grey.shade900.withValues(alpha: 0.85),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: Colors.amberAccent.withValues(alpha: 0.25),
                ),
              ),
              child: ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0x33FFD740),
                  child: Icon(
                    Icons.notification_important,
                    color: Colors.amberAccent,
                    size: 20,
                  ),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        sanitizeText(hit.sender),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        hit.rulePattern,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Colors.amberAccent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    Text(
                      sanitizeText(hit.message),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade300,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      DateFormat('MMM d, HH:mm').format(dt),
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.grey.shade500,
                      ),
                    ),
                  ],
                ),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ConversationScreen(
                        sender: hit.sender,
                        app: hit.app,
                      ),
                    ),
                  );
                },
              ),
            );
          }),
      ],
    );
  }
}

class _AddKeywordRuleDialog extends StatefulWidget {
  final String? initialPattern;
  final String initialMatchType;

  const _AddKeywordRuleDialog({
    this.initialPattern,
    required this.initialMatchType,
  });

  @override
  State<_AddKeywordRuleDialog> createState() => _AddKeywordRuleDialogState();
}

class _AddKeywordRuleDialogState extends State<_AddKeywordRuleDialog> {
  late final TextEditingController _patternController;
  late String _matchType;
  String _appFilter = 'all';

  @override
  void initState() {
    super.initState();
    _patternController = TextEditingController(
      text: widget.initialPattern ?? '',
    );
    _matchType = widget.initialMatchType;
  }

  @override
  void dispose() {
    _patternController.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _patternController.text.trim();
    if (text.isEmpty) return;
    Navigator.pop(context, {
      'pattern': text,
      'matchType': _matchType,
      'appFilter': _appFilter,
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add Keyword / Contact Alert'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _patternController,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Word, phrase, or contact name',
                hintText: 'e.g. urgent, invoice, Ali',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 14),
            const Text(
              'Match in',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('Both'),
                  selected: _matchType == 'both',
                  onSelected: (_) => setState(() => _matchType = 'both'),
                ),
                ChoiceChip(
                  label: const Text('Keyword'),
                  selected: _matchType == 'keyword',
                  onSelected: (_) => setState(() => _matchType = 'keyword'),
                ),
                ChoiceChip(
                  label: const Text('Contact'),
                  selected: _matchType == 'contact',
                  onSelected: (_) => setState(() => _matchType = 'contact'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'App',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('All'),
                  selected: _appFilter == 'all',
                  onSelected: (_) => setState(() => _appFilter = 'all'),
                ),
                ChoiceChip(
                  label: const Text('WhatsApp'),
                  selected: _appFilter == 'whatsapp',
                  onSelected: (_) => setState(() => _appFilter = 'whatsapp'),
                ),
                ChoiceChip(
                  label: const Text('Instagram'),
                  selected: _appFilter == 'instagram',
                  onSelected: (_) => setState(() => _appFilter = 'instagram'),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save Alert')),
      ],
    );
  }
}
