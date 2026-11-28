import 'package:material_ui/material_ui.dart';

import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';

/// A list of every Sale created this session (filters [RecentActivityStore]
/// to `kind == 'SALE'`), matching the reference app's Sale Report screen.
/// Session-local for this UI-only phase — a real report backed by the
/// server's sale history is future work.
class SaleReportScreen extends StatelessWidget {
  const SaleReportScreen({super.key, required this.activityStore, required this.onBack});

  final RecentActivityStore activityStore;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final sales = activityStore.entries.where((e) => e.kind == 'SALE').toList();
    final totalPaise = sales.fold(0, (sum, e) => sum + e.amountPaise);

    return Scaffold(
      appBar: BahiBackAppBar(title: 'Sale Report', onBack: onBack),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('${sales.length} sales', style: Theme.of(context).textTheme.titleLarge),
                Text(
                  '₹${formatPaiseAsRupees(totalPaise)}',
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: BahiColors.moneyIn),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: sales.isEmpty
                ? Center(
                    child: Text(
                      'Is session mein abhi koi sale nahi hui.',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(BahiSpacing.md),
                    itemCount: sales.length,
                    separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
                    itemBuilder: (context, index) {
                      final entry = sales[index];
                      return Card(
                        child: ListTile(
                          title: Text(entry.partyName),
                          subtitle: Text(entry.note ?? entry.businessDate),
                          trailing: Text(
                            '₹${formatPaiseAsRupees(entry.amountPaise)}',
                            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
