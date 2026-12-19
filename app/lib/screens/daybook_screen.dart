import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/business_profile_store.dart';
import '../core/export/reports.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/export_sheet.dart';
import '../widgets/ui_kit.dart';

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String longDate(DateTime d) => '${_weekdays[d.weekday - 1]}, ${d.day} ${_months[d.month - 1]} ${d.year}';

/// One day's book, as the reference: a date strip, the day's real totals
/// from `GET /v1/dashboard/summary`, then the entries made on that date.
///
/// The totals and every entry — sales, udhaar, payments, opening balances —
/// are the server's (`GET /v1/transactions` for that business date), so the
/// book is the same after an app restart and on every device, and its entries
/// add up to its header (both are read from the same ledger lines). The only
/// local entries are bill types with no backend yet, shown with a LOCAL chip.
class DaybookScreen extends StatefulWidget {
  const DaybookScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.activityStore,
    required this.onBack,
    this.isOwner = true,
    this.profile,
  });

  /// The shop's details, for the top of the PDF / Excel file.
  final BusinessProfileStore? profile;

  /// A helper's Daybook is their own entries of today (counter view, D-053):
  /// no day totals, no other days -- the server returns only those entries.
  final bool isOwner;

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final RecentActivityStore activityStore;
  final VoidCallback onBack;

  @override
  State<DaybookScreen> createState() => _DaybookScreenState();
}

/// The most entries one day's book asks for (the server's cap). The header
/// totals always cover the whole day, so a longer day is said to be cut short
/// rather than shown as a list that silently does not add up.
const _dayLimit = 500;

class _DaybookScreenState extends State<DaybookScreen> {
  late final DateTime _today = istCalendarToday();
  late DateTime _date = _today;
  late Future<DashboardSummary> _summary = _load();
  late Future<List<TransactionRecord>> _entries = _loadEntries();

  Future<DashboardSummary> _load() =>
      widget.ledgerRepository.dashboardSummary(widget.accessToken, formatBusinessDate(_date));

  Future<List<TransactionRecord>> _loadEntries() {
    final day = formatBusinessDate(_date);
    return widget.ledgerRepository.listTransactions(widget.accessToken, from: day, to: day, limit: _dayLimit);
  }

  void _setDate(DateTime date) {
    if (date.isAfter(_today)) return;
    setState(() {
      _date = date;
      _summary = _load();
      _entries = _loadEntries();
    });
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime.utc(2024),
      lastDate: _today,
    );
    if (picked != null) _setDate(DateTime.utc(picked.year, picked.month, picked.day));
  }

  // Only bill types with no backend yet; everything real comes from `_entries`.
  Iterable<ActivityEntry> get _localEntries =>
      widget.activityStore.forBusinessDate(formatBusinessDate(_date)).where((e) => !e.postedToLedger);

  List<ActivityEntry> _allEntries(List<TransactionRecord> server) => [
        for (final t in server) ActivityEntry.fromTransaction(t),
        ..._localEntries,
      ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  /// That day's entries and the server's totals. A day that did not load is
  /// refused: a file with missing entries would look like a finished book.
  Future<void> _export({required bool excel}) async {
    final messenger = ScaffoldMessenger.of(context);
    final day = formatBusinessDate(_date);
    final List<TransactionRecord> server;
    final DashboardSummary? summary;
    try {
      server = await _entries;
      summary = widget.isOwner ? await _summary : null;
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Is din ka hisaab load nahi hua. ${loadErrorWords(e)}')));
      return;
    }
    // Another day was opened meanwhile: that press was for the earlier one.
    if (!mounted || day != formatBusinessDate(_date)) return;
    final entries = _allEntries(server);
    if (entries.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('Is din ki koi entry nahi hai.')));
      return;
    }
    await exportReport(
      context,
      daybookReport(entries, summary, widget.profile, date: day, truncated: server.length >= _dayLimit),
      excel: excel,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isToday = _date == _today;
    final localEntries = _localEntries;

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back), tooltip: 'Back', onPressed: widget.onBack),
        title: Text(widget.isOwner ? 'Daybook' : 'Aaj ki meri entries'),
        actions: [
          ExportButtons(onPdf: () => _export(excel: false), onExcel: () => _export(excel: true)),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          if (!widget.isOwner)
            const Padding(
              padding: EdgeInsets.only(bottom: BahiSpacing.md),
              child: Text(
                'Yahan sirf aapki aaj ki entries hain. Dukaan ka poora hisaab maalik dekhte hain.',
                style: TextStyle(fontSize: 16, color: BahiColors.muted),
              ),
            )
          else ...[
          Row(
            children: [
              _NavBox(
                icon: Icons.chevron_left,
                tooltip: 'Pichhla din',
                onTap: () => _setDate(_date.subtract(const Duration(days: 1))),
              ),
              Expanded(
                child: Column(
                  children: [
                    Text(
                      switch (_today.difference(_date).inDays) {
                        0 => 'Today',
                        1 => 'Yesterday',
                        final n => '$n days ago',
                      },
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                    ),
                    Text(longDate(_date), style: const TextStyle(fontSize: 16, color: BahiColors.muted)),
                  ],
                ),
              ),
              _NavBox(
                icon: Icons.chevron_right,
                tooltip: 'Agla din',
                onTap: isToday ? null : () => _setDate(_date.add(const Duration(days: 1))),
              ),
              const SizedBox(width: BahiSpacing.sm),
              _NavBox(icon: Icons.calendar_month_rounded, tooltip: 'Date chunein', filled: true, onTap: _pickDate),
            ],
          ),
          const SizedBox(height: BahiSpacing.md),
          FutureBuilder<DashboardSummary>(
            future: _summary,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Text(
                  'Is din ka hisaab nahi mil paya.\n${loadErrorWords(snapshot.error)}',
                  style: const TextStyle(color: BahiColors.moneyOut),
                );
              }
              final s = snapshot.data;
              String value(int Function(DashboardSummary) f) => s == null ? '…' : '₹${formatPaiseAsRupees(f(s))}';
              return Row(
                children: [
                  Expanded(child: _StatTile('Sales', value((d) => d.totalPaise), BahiColors.ink)),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(child: _StatTile('Money In', value((d) => d.moneyInPaise), BahiColors.moneyIn)),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(child: _StatTile('Money Out', value((d) => d.moneyOutPaise), BahiColors.moneyOut)),
                ],
              );
            },
          ),
          const SizedBox(height: BahiSpacing.md),
          ],
          FutureBuilder<List<TransactionRecord>>(
            future: _entries,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: BahiSpacing.lg),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final entries = _allEntries(snapshot.data ?? const []);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (snapshot.hasError)
                    const Padding(
                      padding: EdgeInsets.only(bottom: BahiSpacing.md),
                      child: Text(
                        'Is din ki entries load nahi hui.',
                        style: TextStyle(color: BahiColors.moneyOut),
                      ),
                    ),
                  if (entries.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: BahiSpacing.xl),
                      child: Text(
                        'Is din ki koi entry nahi mili.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 16, color: BahiColors.muted),
                      ),
                    )
                  else
                    for (final e in entries) ...[
                      _EntryCard(entry: e),
                      const SizedBox(height: BahiSpacing.sm + 4),
                    ],
                  Text(
                    'Totals aur entries server se hain.'
                    '${(snapshot.data?.length ?? 0) >= _dayLimit ? ' List mein sabse naye $_dayLimit entries dikh rahi hain — din mein aur bhi ho sakti hain; upar ke totals poore din ke hain.' : ''}'
                    '${localEntries.isEmpty ? '' : ' LOCAL wale bill abhi sirf is phone par hain.'}',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: BahiColors.muted),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _NavBox extends StatelessWidget {
  const _NavBox({required this.icon, required this.tooltip, required this.onTap, this.filled = false});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: filled ? BahiColors.brand : BahiColors.cardBorder.withValues(alpha: enabled ? 0.9 : 0.45),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: SizedBox(
            width: 56,
            height: 56,
            child: Icon(
              icon,
              size: 28,
              color: filled ? Colors.white : (enabled ? BahiColors.ink : BahiColors.muted.withValues(alpha: 0.5)),
            ),
          ),
        ),
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile(this.label, this.value, this.color);
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(value, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: color)),
            ),
          ],
        ),
      ),
    );
  }
}

class _EntryCard extends StatelessWidget {
  const _EntryCard({required this.entry});
  final ActivityEntry entry;

  @override
  Widget build(BuildContext context) {
    final e = entry;
    final moneyIn = entryMoneyIn(e);
    final moneyOut = entryMoneyOut(e);
    Widget column(String label, String value, {Color? color, CrossAxisAlignment align = CrossAxisAlignment.start}) =>
        Expanded(
          child: Column(
            crossAxisAlignment: align,
            children: [
              Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
              const SizedBox(height: 4),
              Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: color)),
            ],
          ),
        );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md + 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                BahiChip(
                  activityLabel(e),
                  color: moneyOut != null ? BahiColors.moneyOut : BahiColors.moneyIn,
                ),
                const SizedBox(width: BahiSpacing.sm),
                Expanded(
                  child: Text(
                    e.partyName,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 15, color: BahiColors.muted),
                  ),
                ),
                if (!e.postedToLedger) const BahiChip('LOCAL', color: BahiColors.muted),
              ],
            ),
            const SizedBox(height: BahiSpacing.md),
            Row(
              children: [
                column('Total', '₹${formatPaiseAsRupees(e.amountPaise)}'),
                column(
                  'Money In',
                  moneyIn == null ? '---' : '₹${formatPaiseAsRupees(moneyIn)}',
                  color: moneyIn == null ? null : BahiColors.moneyIn,
                  align: CrossAxisAlignment.center,
                ),
                column(
                  'Money Out',
                  moneyOut == null ? '---' : '₹${formatPaiseAsRupees(moneyOut)}',
                  color: moneyOut == null ? null : BahiColors.moneyOut,
                  align: CrossAxisAlignment.end,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
