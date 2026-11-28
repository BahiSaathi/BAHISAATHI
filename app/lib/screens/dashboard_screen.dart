import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';

/// What sign-in now leads to: a real shop name and role from
/// `GET /v1/bootstrap`, today's totals from `GET /v1/dashboard/summary`,
/// and the customers who currently owe (or are owed) money — each fetched
/// and shown independently, so one slow or failing endpoint never blanks
/// the whole screen, only its own section.
///
/// Replaces the old placeholder `SignedInScreen`: the ledger backend this
/// screen depends on is being built in parallel against the written
/// contract, not waited on here.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.authRepository,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSignOut,
    required this.onAddCustomer,
    required this.onRecordUdhaarNoCustomerSelected,
    required this.onViewAllCustomers,
  });

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSignOut;
  final VoidCallback onAddCustomer;

  /// "Record Udhaar" tapped with no customer already in hand — the caller
  /// is expected to route through the customer list first.
  final VoidCallback onRecordUdhaarNoCustomerSelected;
  final VoidCallback onViewAllCustomers;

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
    return Scaffold(
      appBar: AppBar(
        title: const Text('BahiSaathi'),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Sign out',
            onPressed: () async {
              await widget.authRepository.signOut();
              widget.onSignOut();
            },
          ),
        ],
      ),
      body: FutureBuilder<Map<String, dynamic>>(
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
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: widget.onAddCustomer,
                      child: const Text('Add Customer'),
                    ),
                  ),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: widget.onRecordUdhaarNoCustomerSelected,
                      child: const Text('Record Udhaar'),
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
              ),
            ],
          );
        },
      ),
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
              child: _StatCard(label: 'Total', paise: summary.totalPaise, color: BahiColors.brand),
            ),
            const SizedBox(width: BahiSpacing.sm),
            Expanded(
              child: _StatCard(
                label: 'Money In',
                paise: summary.moneyInPaise,
                color: BahiColors.moneyIn,
              ),
            ),
            const SizedBox(width: BahiSpacing.sm),
            Expanded(
              child: _StatCard(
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

class _StatCard extends StatelessWidget {
  const _StatCard({required this.label, required this.paise, required this.color});

  final String label;
  final int paise;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: const TextStyle(fontSize: 13, color: Colors.black54)),
            const SizedBox(height: BahiSpacing.xs),
            Text(
              '₹${formatPaiseAsRupees(paise)}',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color),
            ),
          ],
        ),
      ),
    );
  }
}

class _CustomerDueSection extends StatefulWidget {
  const _CustomerDueSection({
    required this.ledgerRepository,
    required this.accessToken,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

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
              _CustomerBalanceTile(customer: customer),
              const SizedBox(height: BahiSpacing.sm),
            ],
          ],
        );
      },
    );
  }
}

class _CustomerBalanceTile extends StatelessWidget {
  const _CustomerBalanceTile({required this.customer});

  final CustomerSummary customer;

  @override
  Widget build(BuildContext context) {
    final positive = customer.balancePaise > 0;
    final color = positive ? BahiColors.moneyIn : BahiColors.moneyOut;
    final label = positive ? 'Aapko milega' : 'Aapko dena hoga';
    return Card(
      child: ListTile(
        title: Text(customer.name),
        subtitle: customer.phone != null ? Text(customer.phone!) : null,
        trailing: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '₹${formatPaiseAsRupees(customer.balancePaise.abs())}',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: color),
            ),
            Text(label, style: TextStyle(fontSize: 12, color: color)),
          ],
        ),
      ),
    );
  }
}
