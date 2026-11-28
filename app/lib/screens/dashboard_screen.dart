import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
import '../widgets/bahi_stat_card.dart';

/// The Home tab's content: a real shop name and role from
/// `GET /v1/bootstrap`, today's totals from `GET /v1/dashboard/summary`,
/// quick actions, and the customers who currently owe (or are owed) money —
/// each fetched and shown independently, so one slow or failing endpoint
/// never blanks the whole screen, only its own section.
///
/// Hosted inside [AppShell] as the Home tab's body — no `Scaffold`/`AppBar`
/// of its own (the shell owns the persistent chrome), and no sign-out button
/// (that lives in the More tab now).
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.authRepository,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onAddCustomer,
    required this.onRecordUdhaarNoCustomerSelected,
    required this.onViewAllCustomers,
    required this.onSelectCustomer,
    required this.onNewSale,
    required this.onVoiceBill,
    required this.onDaybook,
  });

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onAddCustomer;

  /// "Record Udhaar" tapped with no customer already in hand — the caller
  /// is expected to route through the customer list first.
  final VoidCallback onRecordUdhaarNoCustomerSelected;
  final VoidCallback onViewAllCustomers;

  /// A due-customer tile was tapped — opens that customer's ledger directly.
  final void Function(CustomerSummary customer) onSelectCustomer;

  final VoidCallback onNewSale;
  final VoidCallback onVoiceBill;
  final VoidCallback onDaybook;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  late final Future<Map<String, dynamic>> _bootstrap;

  @override
  void initState() {
    super.initState();
    _bootstrap = widget.authRepository.bootstrap(widget.accessToken);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Map<String, dynamic>>(
      future: _bootstrap,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            child: Text(
              'Shop ki jaankari nahi mil payi.\n${snapshot.error}',
              style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
            ),
          );
        }

        final data = snapshot.data!;
        final shop = data['shop'] as Map<String, dynamic>;
        final users = (data['users'] as List).cast<Map<String, dynamic>>();
        final role = users.isNotEmpty ? users.first['role'] as String? : null;

        return ListView(
          padding: const EdgeInsets.all(BahiSpacing.lg),
          children: [
            Text(
              shop['name'] as String,
              style: Theme.of(context).textTheme.headlineLarge?.copyWith(fontSize: 28),
            ),
            if (role != null) ...[
              const SizedBox(height: BahiSpacing.xs),
              Text(role, style: const TextStyle(fontSize: 16, color: Colors.black54)),
            ],
            const SizedBox(height: BahiSpacing.lg),
            _DashboardSummarySection(
              ledgerRepository: widget.ledgerRepository,
              accessToken: widget.accessToken,
            ),
            const SizedBox(height: BahiSpacing.lg),
            ElevatedButton.icon(
              onPressed: widget.onVoiceBill,
              icon: const Icon(Icons.mic),
              label: const Text('Voice se Bill Banayein'),
            ),
            const SizedBox(height: BahiSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: widget.onNewSale,
                    child: const Text('New Sale'),
                  ),
                ),
                const SizedBox(width: BahiSpacing.sm),
                Expanded(
                  child: OutlinedButton(
                    onPressed: widget.onAddCustomer,
                    child: const Text('Add Customer'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: widget.onRecordUdhaarNoCustomerSelected,
                    child: const Text('Record Udhaar'),
                  ),
                ),
                const SizedBox(width: BahiSpacing.sm),
                Expanded(
                  child: OutlinedButton(
                    onPressed: widget.onDaybook,
                    child: const Text('Daybook'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.lg),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('Udhaar wale customers', style: Theme.of(context).textTheme.titleLarge),
                TextButton(
                  onPressed: widget.onViewAllCustomers,
                  child: const Text('Sab dekhein'),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.sm),
            _CustomerDueSection(
              ledgerRepository: widget.ledgerRepository,
              accessToken: widget.accessToken,
              onSelectCustomer: widget.onSelectCustomer,
            ),
          ],
        );
      },
    );
  }
}

class _DashboardSummarySection extends StatefulWidget {
  const _DashboardSummarySection({
    required this.ledgerRepository,
    required this.accessToken,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  @override
  State<_DashboardSummarySection> createState() => _DashboardSummarySectionState();
}

class _DashboardSummarySectionState extends State<_DashboardSummarySection> {
  late final Future<DashboardSummary> _summary;

  @override
  void initState() {
    super.initState();
    _summary = widget.ledgerRepository.dashboardSummary(
      widget.accessToken,
      businessDateNowIst(),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<DashboardSummary>(
      future: _summary,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const SizedBox(
            height: 88,
            child: Center(child: CircularProgressIndicator()),
          );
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
    );
  }
}

class _CustomerDueSection extends StatefulWidget {
  const _CustomerDueSection({
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSelectCustomer,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final void Function(CustomerSummary customer) onSelectCustomer;

  @override
  State<_CustomerDueSection> createState() => _CustomerDueSectionState();
}

class _CustomerDueSectionState extends State<_CustomerDueSection> {
  late final Future<List<CustomerSummary>> _customers;

  @override
  void initState() {
    super.initState();
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<CustomerSummary>>(
      future: _customers,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: BahiSpacing.md),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasError) {
          return Text(
            'Customers load nahi hue.\n${snapshot.error}',
            style: const TextStyle(color: BahiColors.moneyOut, fontSize: 14),
          );
        }
        final due = snapshot.data!.where((c) => c.balancePaise != 0).toList()
          ..sort((a, b) => b.balancePaise.abs().compareTo(a.balancePaise.abs()));
        final top = due.take(5).toList();
        if (top.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: BahiSpacing.md),
            child: Text(
              'Koi udhaar baki nahi hai.',
              style: TextStyle(fontSize: 16, color: Colors.black54),
            ),
          );
        }
        return Column(
          children: [
            for (final customer in top) ...[
              BahiEntityRow(
                title: customer.name,
                subtitle: customer.phone,
                amountPaise: customer.balancePaise,
                positiveLabel: 'Aapko milega',
                negativeLabel: 'Aapko dena hoga',
                onTap: () => widget.onSelectCustomer(customer),
              ),
              const SizedBox(height: BahiSpacing.sm),
            ],
          ],
        );
      },
    );
  }
}
