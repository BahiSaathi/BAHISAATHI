import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';
import '../widgets/bahi_stat_card.dart';

/// Today's summary: the three real stat cards from the existing
/// `GET /v1/dashboard/summary` call (unchanged backend, just restyled),
/// plus this session's locally-recorded bill entries for the same business
/// date below — matching the reference app's Daybook layout.
class DaybookScreen extends StatefulWidget {
  const DaybookScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.activityStore,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final RecentActivityStore activityStore;
  final VoidCallback onBack;

  @override
  State<DaybookScreen> createState() => _DaybookScreenState();
}

class _DaybookScreenState extends State<DaybookScreen> {
  late final Future<DashboardSummary> _summary;
  late final String _businessDate;

  @override
  void initState() {
    super.initState();
    _businessDate = businessDateNowIst();
    _summary = widget.ledgerRepository.dashboardSummary(widget.accessToken, _businessDate);
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.activityStore.forBusinessDate(_businessDate);
    return Scaffold(
      appBar: BahiBackAppBar(title: 'Daybook — $_businessDate', onBack: widget.onBack),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        children: [
          FutureBuilder<DashboardSummary>(
            future: _summary,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const SizedBox(height: 88, child: Center(child: CircularProgressIndicator()));
              }
              if (snapshot.hasError) {
                return Text(
                  'Aaj ka hisaab nahi mil paya.\n${snapshot.error}',
                  style: const TextStyle(color: BahiColors.moneyOut, fontSize: 14),
                );
              }
              final summary = snapshot.data!;
              return Row(
                children: [
                  Expanded(
                    child: BahiStatCard(label: 'Total', paise: summary.totalPaise, color: BahiColors.brand),
                  ),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(
                    child: BahiStatCard(
                      label: 'Money In',
                      paise: summary.moneyInPaise,
                      color: BahiColors.moneyIn,
                    ),
                  ),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(
                    child: BahiStatCard(
                      label: 'Money Out',
                      paise: summary.moneyOutPaise,
                      color: BahiColors.moneyOut,
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: BahiSpacing.lg),
          Text('Aaj ki entries', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: BahiSpacing.sm),
          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: BahiSpacing.md),
              child: Text(
                'Is session mein aaj koi bill nahi bana.',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            )
          else
            for (final entry in entries) ...[
              Card(
                child: ListTile(
                  title: Text('${entry.kind} — ${entry.partyName}'),
                  subtitle: Text(entry.note ?? ''),
                  trailing: Text(
                    '₹${formatPaiseAsRupees(entry.amountPaise)}',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(height: BahiSpacing.sm),
            ],
        ],
      ),
    );
  }
}
