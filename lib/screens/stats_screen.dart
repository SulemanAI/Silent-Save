import 'dart:io';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:intl/intl.dart';
import '../services/database_helper.dart';
import '../utils/text_sanitizer.dart';
import 'conversation_screen.dart';

/// App-wide analytics dashboard displaying KPIs, messages per day (`fl_chart`),
/// platform breakdown, peak activity hours, and top contacts.
class StatsScreen extends StatefulWidget {
  const StatsScreen({super.key});

  @override
  State<StatsScreen> createState() => _StatsScreenState();
}

class _StatsScreenState extends State<StatsScreen> {
  bool _isLoading = true;
  int _selectedDays = 7;
  String? _appFilter; // null = All Apps, 'whatsapp', 'instagram'
  int _loadSeq = 0;

  Map<String, int> _summary = {};
  List<Map<String, dynamic>> _messagesPerDay = [];
  List<Map<String, dynamic>> _topContacts = [];
  List<int> _hourlyDistribution = List<int>.filled(24, 0);

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  Future<void> _loadStats({bool silent = false}) async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    if (!silent) {
      setState(() => _isLoading = true);
    }
    try {
      final data = await DatabaseHelper.instance.getDashboardStats(
        days: _selectedDays,
        appFilter: _appFilter,
      );
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _summary = Map<String, int>.from(data['summary'] as Map? ?? {});
        _messagesPerDay = List<Map<String, dynamic>>.from(
          (data['messagesPerDay'] as List? ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map)),
        );
        _topContacts = List<Map<String, dynamic>>.from(
          (data['topContacts'] as List? ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map)),
        );
        final rawHourly = data['hourlyDistribution'] as List? ?? const [];
        _hourlyDistribution = rawHourly.length == 24
            ? rawHourly.map((e) => (e as num).toInt()).toList()
            : List<int>.filled(24, 0);
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('[StatsScreen] Failed to load stats: $e');
      if (mounted && seq == _loadSeq) {
        setState(() => _isLoading = false);
      }
    }
  }

  String _formatCount(int n) {
    if (n >= 1000000) {
      return '${(n / 1000000).toStringAsFixed(1)}M';
    }
    if (n >= 10000) {
      return '${(n / 1000).toStringAsFixed(1)}K';
    }
    return NumberFormat('#,##0').format(n);
  }

  String _formatHourLabel(int hour) {
    if (hour == 0) return '12 AM';
    if (hour < 12) return '$hour AM';
    if (hour == 12) return '12 PM';
    return '${hour - 12} PM';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Stats Dashboard',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh stats',
            onPressed: () => _loadStats(silent: true),
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: () => _loadStats(silent: true),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                children: [
                  _buildFilterBar(),
                  const SizedBox(height: 16),
                  _buildKpiGrid(),
                  const SizedBox(height: 16),
                  _buildMessagesPerDayCard(),
                  if (_appFilter == null &&
                      ((_summary['whatsappCount'] ?? 0) +
                              (_summary['instagramCount'] ?? 0)) >
                          0) ...[
                    const SizedBox(height: 16),
                    _buildPlatformSplitCard(),
                  ],
                  const SizedBox(height: 16),
                  _buildPeakHoursCard(),
                  const SizedBox(height: 16),
                  _buildTopContactsCard(),
                ],
              ),
            ),
    );
  }

  Widget _buildFilterBar() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _buildAppChip(label: 'All Apps', value: null, color: Colors.tealAccent),
              const SizedBox(width: 8),
              _buildAppChip(
                label: 'WhatsApp',
                value: 'whatsapp',
                color: Colors.green,
                faIcon: FontAwesomeIcons.whatsapp,
              ),
              const SizedBox(width: 8),
              _buildAppChip(
                label: 'Instagram',
                value: 'instagram',
                color: Colors.pinkAccent,
                faIcon: FontAwesomeIcons.instagram,
              ),
              const SizedBox(width: 16),
              for (final d in const [7, 14, 30]) ...[
                ChoiceChip(
                  label: Text('${d}D'),
                  selected: _selectedDays == d,
                  visualDensity: VisualDensity.compact,
                  selectedColor: Colors.deepPurple.shade600,
                  onSelected: (selected) {
                    if (selected && _selectedDays != d) {
                      setState(() => _selectedDays = d);
                      _loadStats(silent: true);
                    }
                  },
                ),
                if (d != 30) const SizedBox(width: 6),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAppChip({
    required String label,
    required String? value,
    required Color color,
    FaIconData? faIcon,
  }) {
    final isSelected = _appFilter == value;
    return ChoiceChip(
      avatar: faIcon != null ? FaIcon(faIcon, size: 15, color: color) : null,
      label: Text(label),
      selected: isSelected,
      visualDensity: VisualDensity.compact,
      selectedColor: color.withValues(alpha: 0.25),
      side: BorderSide(
        color: isSelected
            ? color.withValues(alpha: 0.8)
            : Colors.grey.shade700.withValues(alpha: 0.5),
      ),
      onSelected: (selected) {
        if (selected && _appFilter != value) {
          setState(() => _appFilter = value);
          _loadStats(silent: true);
        }
      },
    );
  }

  Widget _buildKpiGrid() {
    final total = _summary['totalMessages'] ?? 0;
    final contacts = _summary['totalContacts'] ?? 0;
    final media = _summary['mediaMessages'] ?? 0;
    final unread = _summary['unreadMessages'] ?? 0;
    final calls = _summary['callRecordingsCount'] ?? 0;

    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _buildKpiCard(
                title: 'Messages',
                value: _formatCount(total),
                icon: Icons.chat_bubble_outline_rounded,
                color: Colors.deepPurpleAccent,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildKpiCard(
                title: 'Active Chats',
                value: _formatCount(contacts),
                icon: Icons.people_outline_rounded,
                color: Colors.tealAccent,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _buildKpiCard(
                title: 'Captured Media',
                value: _formatCount(media),
                icon: Icons.photo_library_outlined,
                color: Colors.amberAccent,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildKpiCard(
                title: 'Unread',
                value: _formatCount(unread),
                icon: Icons.mark_chat_unread_outlined,
                color: unread > 0 ? Colors.greenAccent : Colors.grey.shade400,
              ),
            ),
          ],
        ),
        if (_appFilter == null && calls > 0) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.grey.shade900.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: Colors.tealAccent.withValues(alpha: 0.25),
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.phone_in_talk,
                  size: 18,
                  color: Colors.tealAccent,
                ),
                const SizedBox(width: 10),
                Text(
                  'Saved Call Recordings',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.grey.shade300,
                  ),
                ),
                const Spacer(),
                Text(
                  _formatCount(calls),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                    color: Colors.tealAccent,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildKpiCard({
    required String title,
    required String value,
    required IconData icon,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: color, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  value,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey.shade400,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessagesPerDayCard() {
    final rangeTotal = _messagesPerDay.fold<int>(
      0,
      (sum, d) => sum + (d['total'] as int? ?? 0),
    );
    final avgPerDay =
        _messagesPerDay.isEmpty ? 0.0 : rangeTotal / _messagesPerDay.length;

    int maxCount = 0;
    for (final bucket in _messagesPerDay) {
      final total = bucket['total'] as int? ?? 0;
      if (total > maxCount) maxCount = total;
    }

    final double interval = maxCount <= 0
        ? 1.0
        : ((maxCount / 4).ceil()).clamp(1, 1000000).toDouble();
    final double maxY = maxCount <= 0 ? 4.0 : interval * 4;

    final double barWidth = _selectedDays <= 7
        ? 18
        : (_selectedDays <= 14 ? 11 : 6.5);

    final int labelStep = _selectedDays <= 7
        ? 1
        : (_selectedDays <= 14 ? 2 : 5);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade800),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.bar_chart_rounded,
                color: Colors.tealAccent,
                size: 20,
              ),
              const SizedBox(width: 8),
              const Text(
                'Messages Per Day',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const Spacer(),
              Text(
                '${_formatCount(rangeTotal)} • ${avgPerDay.toStringAsFixed(1)}/day',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
              ),
            ],
          ),
          if (_appFilter == null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                _buildLegendDot(Colors.green, 'WhatsApp'),
                const SizedBox(width: 14),
                _buildLegendDot(Colors.pinkAccent, 'Instagram'),
              ],
            ),
          ],
          const SizedBox(height: 16),
          if (_messagesPerDay.isEmpty || rangeTotal == 0)
            SizedBox(
              height: 180,
              child: Center(
                child: Text(
                  'No messages recorded in the last $_selectedDays days',
                  style: TextStyle(color: Colors.grey.shade500, fontSize: 13),
                ),
              ),
            )
          else
            SizedBox(
              height: 210,
              child: BarChart(
                BarChartData(
                  maxY: maxY,
                  minY: 0,
                  alignment: BarChartAlignment.spaceAround,
                  gridData: FlGridData(
                    show: true,
                    drawVerticalLine: false,
                    horizontalInterval: interval,
                    getDrawingHorizontalLine: (value) => FlLine(
                      color: Colors.grey.shade800.withValues(alpha: 0.6),
                      strokeWidth: 1,
                    ),
                  ),
                  borderData: FlBorderData(
                    show: true,
                    border: Border(
                      bottom: BorderSide(color: Colors.grey.shade700, width: 1),
                      left: BorderSide(color: Colors.grey.shade800, width: 1),
                    ),
                  ),
                  barTouchData: BarTouchData(
                    enabled: true,
                    touchTooltipData: BarTouchTooltipData(
                      getTooltipColor: (_) => Colors.grey.shade800,
                      fitInsideHorizontally: true,
                      fitInsideVertically: true,
                      getTooltipItem: (group, groupIndex, rod, rodIndex) {
                        if (groupIndex < 0 || groupIndex >= _messagesPerDay.length) {
                          return null;
                        }
                        final bucket = _messagesPerDay[groupIndex];
                        final date = bucket['date'] as DateTime;
                        final total = bucket['total'] as int? ?? 0;
                        final wa = bucket['whatsapp'] as int? ?? 0;
                        final ig = bucket['instagram'] as int? ?? 0;
                        final dateStr = DateFormat('EEE, MMM d').format(date);

                        final details = (_appFilter == null && wa > 0 && ig > 0)
                            ? '\nWA: $wa • IG: $ig'
                            : '';

                        return BarTooltipItem(
                          '$dateStr\n',
                          TextStyle(
                            color: Colors.grey.shade300,
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                          ),
                          children: [
                            TextSpan(
                              text: '$total msg${total == 1 ? '' : 's'}$details',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    rightTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    leftTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 40,
                        interval: interval,
                        getTitlesWidget: (value, meta) {
                          if (value < 0 || value > maxY) {
                            return const SizedBox.shrink();
                          }
                          if (value != value.roundToDouble() ||
                              value % interval != 0) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: Text(
                              value.toInt().toString(),
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 11,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 28,
                        getTitlesWidget: (value, meta) {
                          final idx = value.toInt();
                          if (idx < 0 || idx >= _messagesPerDay.length) {
                            return const SizedBox.shrink();
                          }
                          if (idx % labelStep != 0 &&
                              idx != _messagesPerDay.length - 1) {
                            return const SizedBox.shrink();
                          }
                          final date = _messagesPerDay[idx]['date'] as DateTime;
                          final label = _selectedDays <= 7
                              ? DateFormat('EEE').format(date)
                              : DateFormat('d/MMM').format(date);
                          return Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              label,
                              style: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 10,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  barGroups: List.generate(_messagesPerDay.length, (i) {
                    final bucket = _messagesPerDay[i];
                    final total = (bucket['total'] as int? ?? 0).toDouble();
                    final wa = (bucket['whatsapp'] as int? ?? 0).toDouble();
                    final ig = (bucket['instagram'] as int? ?? 0).toDouble();

                    final Color baseColor = _appFilter == 'whatsapp'
                        ? Colors.green
                        : (_appFilter == 'instagram'
                            ? Colors.pinkAccent
                            : Colors.tealAccent);

                    final stackItems = <BarChartRodStackItem>[];
                    if (_appFilter == null && total > 0) {
                      double cursor = 0;
                      if (wa > 0) {
                        stackItems.add(
                          BarChartRodStackItem(cursor, cursor + wa, Colors.green),
                        );
                        cursor += wa;
                      }
                      if (ig > 0) {
                        stackItems.add(
                          BarChartRodStackItem(
                            cursor,
                            cursor + ig,
                            Colors.pinkAccent,
                          ),
                        );
                        cursor += ig;
                      }
                      if (cursor < total) {
                        stackItems.add(
                          BarChartRodStackItem(cursor, total, Colors.tealAccent),
                        );
                      }
                    }

                    return BarChartGroupData(
                      x: i,
                      barRods: [
                        BarChartRodData(
                          toY: total,
                          width: barWidth,
                          color: baseColor,
                          rodStackItems: stackItems,
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(4),
                          ),
                          backDrawRodData: BackgroundBarChartRodData(
                            show: true,
                            toY: maxY,
                            color: Colors.grey.shade800.withValues(alpha: 0.25),
                          ),
                        ),
                      ],
                    );
                  }),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLegendDot(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(fontSize: 11, color: Colors.grey.shade400),
        ),
      ],
    );
  }

  Widget _buildPlatformSplitCard() {
    final wa = _summary['whatsappCount'] ?? 0;
    final ig = _summary['instagramCount'] ?? 0;
    final combined = wa + ig;
    if (combined <= 0) return const SizedBox.shrink();

    final waPct = (wa / combined * 100).round();
    final igPct = 100 - waPct;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade800),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            height: 96,
            child: PieChart(
              PieChartData(
                centerSpaceRadius: 24,
                sectionsSpace: 2,
                sections: [
                  if (wa > 0)
                    PieChartSectionData(
                      value: wa.toDouble(),
                      color: Colors.green,
                      radius: 20,
                      showTitle: false,
                    ),
                  if (ig > 0)
                    PieChartSectionData(
                      value: ig.toDouble(),
                      color: Colors.pinkAccent,
                      radius: 20,
                      showTitle: false,
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 18),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Platform Share',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 10),
                _buildPlatformStatRow(
                  icon: FontAwesomeIcons.whatsapp,
                  color: Colors.green,
                  label: 'WhatsApp',
                  count: wa,
                  pct: waPct,
                ),
                const SizedBox(height: 6),
                _buildPlatformStatRow(
                  icon: FontAwesomeIcons.instagram,
                  color: Colors.pinkAccent,
                  label: 'Instagram',
                  count: ig,
                  pct: igPct,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlatformStatRow({
    required FaIconData icon,
    required Color color,
    required String label,
    required int count,
    required int pct,
  }) {
    return Row(
      children: [
        FaIcon(icon, size: 15, color: color),
        const SizedBox(width: 8),
        Text(label, style: TextStyle(fontSize: 13, color: Colors.grey.shade300)),
        const Spacer(),
        Text(
          '${_formatCount(count)} ($pct%)',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }

  Widget _buildPeakHoursCard() {
    int peakHour = 0;
    int peakCount = 0;
    int totalHourly = 0;
    for (int h = 0; h < _hourlyDistribution.length; h++) {
      final c = _hourlyDistribution[h];
      totalHourly += c;
      if (c > peakCount) {
        peakCount = c;
        peakHour = h;
      }
    }
    if (totalHourly == 0) return const SizedBox.shrink();

    final double maxY = (peakCount <= 0 ? 5 : peakCount * 1.15).toDouble();

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade800),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.schedule_rounded, color: Colors.amberAccent, size: 20),
              const SizedBox(width: 8),
              const Text(
                'Peak Activity Hours',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
              const Spacer(),
              Text(
                'Peak: ${_formatHourLabel(peakHour)} ($peakCount)',
                style: TextStyle(fontSize: 12, color: Colors.amberAccent.shade100),
              ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 110,
            child: BarChart(
              BarChartData(
                maxY: maxY,
                minY: 0,
                alignment: BarChartAlignment.spaceBetween,
                gridData: const FlGridData(show: false),
                borderData: FlBorderData(
                  show: true,
                  border: Border(
                    bottom: BorderSide(color: Colors.grey.shade700, width: 1),
                  ),
                ),
                barTouchData: BarTouchData(
                  enabled: true,
                  touchTooltipData: BarTouchTooltipData(
                    getTooltipColor: (_) => Colors.grey.shade800,
                    fitInsideHorizontally: true,
                    fitInsideVertically: true,
                    getTooltipItem: (group, groupIndex, rod, rodIndex) {
                      final hr = group.x;
                      final cnt = rod.toY.toInt();
                      return BarTooltipItem(
                        '${_formatHourLabel(hr)}\n$cnt msgs',
                        const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      );
                    },
                  ),
                ),
                titlesData: FlTitlesData(
                  topTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  leftTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  rightTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  bottomTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 22,
                      getTitlesWidget: (value, meta) {
                        final hr = value.toInt();
                        if (hr % 6 != 0) return const SizedBox.shrink();
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            _formatHourLabel(hr),
                            style: TextStyle(
                              color: Colors.grey.shade400,
                              fontSize: 10,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                barGroups: List.generate(24, (h) {
                  final val = _hourlyDistribution[h].toDouble();
                  final isPeak = h == peakHour && peakCount > 0;
                  return BarChartGroupData(
                    x: h,
                    barRods: [
                      BarChartRodData(
                        toY: val,
                        width: 6,
                        color: isPeak
                            ? Colors.amberAccent
                            : Colors.deepPurpleAccent.withValues(alpha: 0.7),
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(3),
                        ),
                      ),
                    ],
                  );
                }),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopContactsCard() {
    final maxCount = _topContacts.isNotEmpty
        ? ((_topContacts.first['messageCount'] as int? ?? 1).clamp(1, 1 << 30))
        : 1;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade800),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.leaderboard_rounded, color: Colors.deepPurpleAccent, size: 20),
              const SizedBox(width: 8),
              const Text(
                'Top Contacts',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const Spacer(),
              Text(
                'Top ${_topContacts.length}',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_topContacts.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: Text(
                  'No conversations recorded yet',
                  style: TextStyle(color: Colors.grey.shade500, fontSize: 13),
                ),
              ),
            )
          else
            Column(
              children: List.generate(_topContacts.length, (index) {
                final contact = _topContacts[index];
                return _buildTopContactRow(index, contact, maxCount);
              }),
            ),
        ],
      ),
    );
  }

  Widget _buildTopContactRow(
    int index,
    Map<String, dynamic> contact,
    int maxCount,
  ) {
    final rawSender = contact['sender'] as String? ?? '';
    final sender = sanitizeText(rawSender.isNotEmpty ? rawSender : 'Unknown');
    final app = contact['app'] as String? ?? '';
    final count = contact['messageCount'] as int? ?? 0;
    final mediaCount = contact['mediaCount'] as int? ?? 0;
    final unreadCount = contact['unreadCount'] as int? ?? 0;
    final isGroup = contact['isGroupChat'] == true;
    final avatarPath = contact['avatarPath'] as String?;
    final hasAvatar = isValidImageFile(avatarPath);

    final isWa = app.toLowerCase().contains('whatsapp');
    final isIg = app.toLowerCase().contains('instagram');
    final appColor = isWa
        ? Colors.green
        : (isIg ? Colors.pinkAccent : Colors.blueGrey);

    final Color rankColor = switch (index) {
      0 => Colors.amberAccent,
      1 => Colors.grey.shade300,
      2 => Colors.deepOrangeAccent.shade100,
      _ => Colors.grey.shade500,
    };

    final double ratio = (count / maxCount).clamp(0.0, 1.0);

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => ConversationScreen(
              sender: rawSender.isNotEmpty ? rawSender : 'Unknown',
              app: app,
              initialAvatarPath: hasAvatar ? avatarPath : null,
            ),
          ),
        ).then((_) => _loadStats(silent: true));
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        child: Row(
          children: [
            SizedBox(
              width: 28,
              child: Text(
                '#${index + 1}',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: rankColor,
                ),
              ),
            ),
            Stack(
              clipBehavior: Clip.none,
              children: [
                CircleAvatar(
                  radius: 19,
                  backgroundColor: appColor.withValues(alpha: 0.2),
                  backgroundImage:
                      hasAvatar ? FileImage(File(avatarPath!)) : null,
                  onBackgroundImageError:
                      hasAvatar ? (_, _) {} : null,
                  child: !hasAvatar
                      ? Text(
                          sender.isNotEmpty
                              ? sender.characters.first.toUpperCase()
                              : '?',
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        )
                      : null,
                ),
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade900,
                      shape: BoxShape.circle,
                    ),
                    child: isWa
                        ? FaIcon(
                            FontAwesomeIcons.whatsapp,
                            size: 10,
                            color: appColor,
                          )
                        : (isIg
                            ? FaIcon(
                                FontAwesomeIcons.instagram,
                                size: 10,
                                color: appColor,
                              )
                            : Icon(
                                Icons.notifications,
                                size: 10,
                                color: appColor,
                              )),
                  ),
                ),
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (isGroup) ...[
                        Icon(
                          Icons.group,
                          size: 13,
                          color: Colors.grey.shade400,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: Text(
                          sender,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (unreadCount > 0) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.green.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '$unreadCount new',
                            style: const TextStyle(
                              fontSize: 10,
                              color: Colors.greenAccent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      if (mediaCount > 0) ...[
                        Text(
                          '$mediaCount media',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade400,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Text(
                        _formatCount(count),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: ratio,
                      minHeight: 5,
                      backgroundColor: Colors.grey.shade800,
                      valueColor: AlwaysStoppedAnimation<Color>(appColor),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
