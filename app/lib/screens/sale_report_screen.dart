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
import 'daybook_screen.dart' show longDate;

const _shortMonths = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _shortDate(DateTime t) => '${t.day} ${_shortMonths[t.month - 1]}, ${t.year % 100}';

/// One bill in a list, as the reference cards it: party, number, date, type
/// chip, Total and Balance, then share / PDF / more.
class BillCard extends StatelessWidget {
  const BillCard({super.key, required this.entry, required this.onShare, this.onOpen});

  final ActivityEntry entry;

  /// Shares, saves or prints it as a PDF (D-074).
  final VoidCallback onShare;

  /// Opens the invoice. Null for bill types that have no invoice view.
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final e = entry;
    Widget column(String label, String value) => Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
              const SizedBox(height: 4),
              Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            ],
          ),
        );

    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(BahiSpacing.md + 4, BahiSpacing.md + 2, BahiSpacing.sm, BahiSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          e.partyName,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          children: [
                            BahiChip(activityLabel(e)),
                            if (!e.postedToLedger) const BahiChip('LOCAL', color: BahiColors.muted),
                          ],
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: BahiSpacing.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (e.invoiceNo != null)
                          Text('#${e.invoiceNo}', style: const TextStyle(fontSize: 16, color: BahiColors.muted)),
                        const SizedBox(height: 4),
                        Text(_shortDate(e.createdAt), style: const TextStyle(fontSize: 16, color: BahiColors.muted)),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: BahiSpacing.md),
              Row(
                children: [
                  column('Total', '₹${formatPaiseAsRupees(e.amountPaise)}'),
                  column(
                    'Balance',
                    '₹${formatPaiseAsRupees(entryBalance(e))}',
                  ),
                  IconButton(
                    tooltip: 'Share',
                    icon: const Icon(Icons.share_outlined, color: BahiColors.muted),
                    onPressed: onShare,
                  ),
                  if (onOpen != null)
                    Material(
                      color: const Color(0xFFD93025),
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: onOpen,
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: Text(
                            'Pdf',
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 16),
                          ),
                        ),
                      ),
                    ),
                  PopupMenuButton<String>(
                    tooltip: 'Aur',
                    onSelected: (action) {
                      if (action == 'open') onOpen?.call();
                      if (action == 'share') onShare();
                    },
                    itemBuilder: (_) => [
                      if (onOpen != null) const PopupMenuItem(value: 'open', child: Text('Invoice dekhein')),
                      const PopupMenuItem(value: 'share', child: Text('Share karein')),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Every sale on the server, newest first, with party search and a date
/// filter — the reference's Sale Report, read from `GET /v1/sales`.
///
/// Includes udhaar recorded without an itemised bill: those are sales too
/// (D-043), they just have no lines to print, so they open no invoice.
class SaleReportScreen extends StatefulWidget {
  const SaleReportScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onOpenSale,
    required this.onShare,
    required this.onBack,
    this.profile,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Opens the invoice for a sale with lines, by its txn id.
  final void Function(String txnId) onOpenSale;
  final ValueChanged<ActivityEntry> onShare;

  /// The shop's details, for the top of the PDF / Excel file.
  final BusinessProfileStore? profile;
  final VoidCallback onBack;

  @override
  State<SaleReportScreen> createState() => _SaleReportScreenState();
}

/// The most the report asks for in one go (the server caps at 500).
const _reportLimit = 500;

class _SaleReportScreenState extends State<SaleReportScreen> {
  String _query = '';
  DateTime? _date;
  late Future<List<SaleRecord>> _sales = _load();

  Future<List<SaleRecord>> _load() {
    final day = _date == null ? null : formatBusinessDate(_date!);
    return widget.ledgerRepository.listSales(
      widget.accessToken,
      from: day,
      to: day,
      limit: _reportLimit,
    );
  }

  // A block body: an arrow here would return the Future from setState's
  // callback, which Flutter rejects.
  void _reload() => setState(() {
        _sales = _load();
      });

  Future<void> _pickDate() async {
    final today = istCalendarToday();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date ?? today,
      firstDate: DateTime.utc(2024),
      lastDate: today,
    );
    if (picked == null) return;
    _date = DateTime.utc(picked.year, picked.month, picked.day);
    _reload();
  }

  /// The file holds exactly what is on screen: the same search and date.
  void _export(List<SaleRecord> sales, {required int? newestOnly, required bool excel}) {
    if (sales.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Export karne ke liye koi sale nahi hai.')),
      );
      return;
    }
    exportReport(
      context,
      salesReport(
        sales,
        widget.profile,
        date: _date == null ? null : formatBusinessDate(_date!),
        search: _query.trim(),
        newestOnly: newestOnly,
      ),
      excel: excel,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<SaleRecord>>(
      future: _sales,
      builder: (context, snapshot) => _scaffold(context, snapshot),
    );
  }

  Widget _scaffold(BuildContext context, AsyncSnapshot<List<SaleRecord>> snapshot) {
    final q = _query.trim().toLowerCase();
    final loaded = snapshot.data ?? const <SaleRecord>[];
    final sales = [
      for (final s in loaded)
        if (q.isEmpty || (s.customerName ?? 'cash sale').toLowerCase().contains(q)) s,
    ];
    final totalPaise = sales.fold(0, (sum, s) => sum + s.totalPaise);
    final ready = snapshot.connectionState == ConnectionState.done && snapshot.hasData;
    void export(bool excel) => _export(sales, newestOnly: loaded.length >= _reportLimit ? loaded.length : null, excel: excel);

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new_rounded), tooltip: 'Back', onPressed: widget.onBack),
        title: const Text('Sale Report'),
        actions: [
          ExportButtons(onPdf: ready ? () => export(false) : null, onExcel: ready ? () => export(true) : null),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          Row(
            children: [
              Expanded(
                child: BahiSearchField(hint: 'Search for parties', onChanged: (v) => setState(() => _query = v)),
              ),
              const SizedBox(width: BahiSpacing.sm),
              BahiCircleButton(
                icon: Icons.calendar_month_outlined,
                tooltip: 'Date chunein',
                onPressed: _pickDate,
              ),
            ],
          ),
          if (_date != null) ...[
            const SizedBox(height: BahiSpacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: InputChip(
                label: Text(longDate(_date!)),
                onDeleted: () {
                  _date = null;
                  _reload();
                },
              ),
            ),
          ],
          const SizedBox(height: BahiSpacing.sm),
          if (snapshot.connectionState != ConnectionState.done)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: BahiSpacing.xl),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (snapshot.hasError)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: BahiSpacing.lg),
              child: Column(
                children: [
                  const Text(
                    'Sales load nahi hui.',
                    style: TextStyle(fontSize: 17, color: BahiColors.moneyOut, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: BahiSpacing.sm),
                  OutlinedButton(onPressed: _reload, child: const Text('Dobara koshish karein')),
                ],
              ),
            )
          else ...[
          if (sales.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: BahiSpacing.sm),
              child: Text(
                '${sales.length} sale${sales.length == 1 ? '' : 's'}  ·  ₹${formatPaiseAsRupees(totalPaise)}'
                '${loaded.length >= _reportLimit ? '  (sabse naye $_reportLimit)' : ''}',
                style: const TextStyle(fontSize: 16, color: BahiColors.muted, fontWeight: FontWeight.w600),
              ),
            ),
          if (sales.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: BahiSpacing.xl),
              child: Text(
                'Koi sale nahi mili.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, color: BahiColors.muted),
              ),
            )
          else
            for (final s in sales) ...[
              BillCard(
                entry: ActivityEntry.fromSale(s),
                onShare: () => widget.onShare(ActivityEntry.fromSale(s)),
                onOpen: s.hasLines ? () => widget.onOpenSale(s.txnId) : null,
              ),
              const SizedBox(height: BahiSpacing.sm + 4),
            ],
          ],
        ],
      ),
    );
  }
}
