import 'package:material_ui/material_ui.dart';

import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/create_bill_sheet.dart';

String _kindLabel(String kind) {
  switch (kind) {
    case 'SALE':
      return 'Sale';
    case 'SALE_ORDER':
      return 'Sale Order';
    case 'SALE_RETURN':
      return 'Sale Return';
    case 'QUOTATION':
      return 'Quotation';
    case 'PURCHASE':
      return 'Purchase';
    case 'PURCHASE_ORDER':
      return 'Purchase Order';
    case 'PURCHASE_RETURN':
      return 'Purchase Return';
    case 'PAYMENT_IN':
      return 'Payment In';
    case 'PAYMENT_OUT':
      return 'Payment Out';
    case 'EXPENSE':
      return 'Expense';
    case 'DELIVERY_CHALLAN':
      return 'Delivery Challan';
    default:
      return kind;
  }
}

/// The Bills tab: a "Create New Bill" entry point (the SALES/PURCHASE/OTHER
/// bottom sheet) plus this session's created bills, newest first, read from
/// [RecentActivityStore]. "Posted" tags the two bill types that actually
/// reached the real backend ledger (Sale, Payment In) — everything else is
/// honestly session-local only.
class BillsTab extends StatefulWidget {
  const BillsTab({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.activityStore,
    required this.onSaleReport,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final RecentActivityStore activityStore;
  final VoidCallback onSaleReport;

  @override
  State<BillsTab> createState() => _BillsTabState();
}

class _BillsTabState extends State<BillsTab> {
  @override
  void initState() {
    super.initState();
    widget.activityStore.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.activityStore.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() => setState(() {});

  void _openCreateBillSheet() {
    showCreateBillSheet(
      context,
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      activityStore: widget.activityStore,
      onCompleted: () {},
    );
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.activityStore.entries;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Bills'),
        actions: [
          TextButton(onPressed: widget.onSaleReport, child: const Text('Sale Report')),
        ],
      ),
      body: entries.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Text(
                  'Abhi koi bill nahi hai.\n+ dabayein naya bill banane ke liye.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(
                BahiSpacing.md,
                BahiSpacing.md,
                BahiSpacing.md,
                BahiSpacing.xl * 2,
              ),
              itemCount: entries.length,
              separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
              itemBuilder: (context, index) {
                final entry = entries[index];
                return Card(
                  child: ListTile(
                    title: Text('${_kindLabel(entry.kind)} — ${entry.partyName}'),
                    subtitle: Text(entry.note ?? entry.businessDate),
                    trailing: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '₹${formatPaiseAsRupees(entry.amountPaise)}',
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                        Text(
                          entry.postedToLedger ? 'Posted' : 'Local only',
                          style: TextStyle(
                            fontSize: 11,
                            color: entry.postedToLedger ? BahiColors.moneyIn : Colors.black54,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _openCreateBillSheet,
        icon: const Icon(Icons.add),
        label: const Text('Create New Bill'),
      ),
    );
  }
}
