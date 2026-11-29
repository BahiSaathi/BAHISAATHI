import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';
import 'sale_report_screen.dart' show BillCard;

enum _BillFilter { all, sales, purchase, other }

const _salesKinds = {'SALE', 'PAYMENT_IN', 'SALE_RETURN', 'DELIVERY_CHALLAN', 'ESTIMATE', 'SALE_ORDER'};
const _purchaseKinds = {'PURCHASE', 'PAYMENT_OUT', 'PURCHASE_RETURN', 'PURCHASE_ORDER'};

/// How many recent sales the tab shows; Sale Report has the full history.
const _recentSalesLimit = 100;

/// The Bills tab, newest first, filterable by group, with "Create New Bill"
/// as the main action.
///
/// Sales come from the server (`GET /v1/sales`) and open as invoices. Bill
/// types with no backend yet, and payments until the Daybook reads the
/// server ledger, come from this session's [RecentActivityStore] and carry
/// a LOCAL chip where they are not real records.
class BillsTab extends StatefulWidget {
  const BillsTab({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.dataVersion,
    required this.activityStore,
    required this.onCreateBill,
    required this.onOpenSale,
    required this.onSaleReport,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Bumped after any server write, so the sales list re-fetches.
  final ValueListenable<int> dataVersion;
  final RecentActivityStore activityStore;
  final VoidCallback onCreateBill;
  final void Function(String txnId) onOpenSale;
  final VoidCallback onSaleReport;

  @override
  State<BillsTab> createState() => _BillsTabState();
}

class _BillsTabState extends State<BillsTab> {
  _BillFilter _filter = _BillFilter.all;
  late Future<List<SaleRecord>> _sales = _load();

  Future<List<SaleRecord>> _load() =>
      widget.ledgerRepository.listSales(widget.accessToken, limit: _recentSalesLimit);

  @override
  void initState() {
    super.initState();
    widget.activityStore.addListener(_onChanged);
    widget.dataVersion.addListener(_reload);
  }

  @override
  void dispose() {
    widget.activityStore.removeListener(_onChanged);
    widget.dataVersion.removeListener(_reload);
    super.dispose();
  }

  void _onChanged() => setState(() {});

  void _reload() => setState(() => _sales = _load());

  bool _include(ActivityEntry e) => switch (_filter) {
        _BillFilter.all => true,
        _BillFilter.sales => _salesKinds.contains(e.kind),
        _BillFilter.purchase => _purchaseKinds.contains(e.kind),
        _BillFilter.other => !_salesKinds.contains(e.kind) && !_purchaseKinds.contains(e.kind),
      };

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<SaleRecord>>(
      future: _sales,
      builder: (context, snapshot) => _scaffold(context, snapshot),
    );
  }

  Widget _scaffold(BuildContext context, AsyncSnapshot<List<SaleRecord>> snapshot) {
    final serverSales = snapshot.data ?? const <SaleRecord>[];
    final sales = {for (final s in serverSales) s.txnId: s};
    // Sales are the server's; the local store contributes only what has no
    // server list yet, so nothing is counted twice.
    final all = [
      for (final s in serverSales) ActivityEntry.fromSale(s),
      ...widget.activityStore.entries.where((e) => e.kind != 'SALE'),
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final shown = all.where(_include).toList();
    final today = businessDateNowIst();
    final salesToday =
        serverSales.where((s) => s.businessDate == today).fold(0, (sum, s) => sum + s.totalPaise);
    final loading = snapshot.connectionState != ConnectionState.done;

    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.md, BahiSpacing.md, 120),
          children: [
            Row(
              children: [
                const Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(left: BahiSpacing.sm),
                    child: Text('Bills', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
                  ),
                ),
                BahiPill(
                  label: 'Sale Report',
                  icon: Icons.bar_chart_rounded,
                  dense: true,
                  onPressed: widget.onSaleReport,
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.md),
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg, vertical: BahiSpacing.md + 2),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        "TODAY'S SALES",
                        style: TextStyle(fontSize: 15, letterSpacing: 1.2, fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(
                      loading || snapshot.hasError ? '…' : '₹${formatPaiseAsRupees(salesToday)}',
                      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: BahiColors.brand),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final entry in const {
                    _BillFilter.all: 'All',
                    _BillFilter.sales: 'Sales',
                    _BillFilter.purchase: 'Purchase',
                    _BillFilter.other: 'Other',
                  }.entries)
                    Padding(
                      padding: const EdgeInsets.only(right: BahiSpacing.sm),
                      child: ChoiceChip(
                        label: Text(entry.value),
                        selected: _filter == entry.key,
                        onSelected: (_) => setState(() => _filter = entry.key),
                        selectedColor: BahiColors.brandTint,
                        labelStyle: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: _filter == entry.key ? BahiColors.brand : BahiColors.ink,
                        ),
                        shape: const StadiumBorder(side: BorderSide(color: BahiColors.cardBorder)),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            if (loading) const LinearProgressIndicator(),
            if (snapshot.hasError)
              Padding(
                padding: const EdgeInsets.only(bottom: BahiSpacing.md),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Sales load nahi hui — neeche sirf is session ki entries hain.',
                        style: TextStyle(fontSize: 15, color: BahiColors.moneyOut),
                      ),
                    ),
                    TextButton(onPressed: _reload, child: const Text('Dobara')),
                  ],
                ),
              ),
            if (shown.isEmpty && !loading)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: BahiSpacing.xl),
                child: Column(
                  children: [
                    const BahiIconTile(icon: Icons.receipt_long_outlined, tint: BahiColors.brand, size: 72),
                    const SizedBox(height: BahiSpacing.md),
                    Text(
                      all.isEmpty ? 'Abhi koi bill nahi bana' : 'Is group mein koi bill nahi',
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: BahiSpacing.sm),
                    const Text(
                      '"Create New Bill" dabakar pehla bill banaiye.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 16, color: BahiColors.muted),
                    ),
                  ],
                ),
              )
            else
              for (final e in shown) ...[
                BillCard(
                  entry: e,
                  onOpen: (sales[e.id]?.hasLines ?? false) ? () => widget.onOpenSale(e.id) : null,
                ),
                const SizedBox(height: BahiSpacing.sm + 4),
              ],
          ],
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.photo_camera_outlined,
        circleTooltip: 'Bill scan karein',
        onCircle: () => showComingSoon(context, 'Bill scan karna'),
        pillIcon: Icons.add_rounded,
        pillLabel: 'Create New Bill',
        onPill: widget.onCreateBill,
      ),
    );
  }
}
