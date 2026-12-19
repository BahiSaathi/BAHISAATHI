import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';

/// `GET /v1/customers`, as a plain list. Used both to browse (tap ->
/// customer ledger) and, when the caller passed a different purpose into
/// [title]/[onSelectCustomer], to pick a customer before recording udhaar
/// from the dashboard — the caller in `app.dart` decides which, this
/// screen just reports the tap.
class CustomerListScreen extends StatefulWidget {
  const CustomerListScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSelectCustomer,
    required this.onAddCustomer,
    this.onBack,
    this.title = 'Customers',
    this.embedded = false,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final void Function(CustomerSummary customer) onSelectCustomer;
  final VoidCallback onAddCustomer;

  /// Null when this screen is a tab root (inside [AppShell]) rather than a
  /// pushed screen — hides the back button instead of requiring a no-op
  /// callback.
  final VoidCallback? onBack;
  final String title;

  /// True when hosted as the Customers sub-tab of `parties_tab.dart` —
  /// drops this screen's own `AppBar` entirely, since the parent tab already
  /// supplies one (a `TabBar`), and two stacked app bars would be wrong.
  final bool embedded;

  @override
  State<CustomerListScreen> createState() => _CustomerListScreenState();
}

class _CustomerListScreenState extends State<CustomerListScreen> {
  late final Future<List<CustomerSummary>> _customers;

  @override
  void initState() {
    super.initState();
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
              leading: widget.onBack != null
                  ? IconButton(
                      icon: const Icon(Icons.arrow_back),
                      tooltip: 'Back',
                      onPressed: widget.onBack,
                    )
                  : null,
              title: Text(widget.title),
            ),
      body: FutureBuilder<List<CustomerSummary>>(
        future: _customers,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Padding(
              padding: const EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Customers load nahi hue.\n${loadErrorWords(snapshot.error)}',
                style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
              ),
            );
          }
          final customers = snapshot.data!;
          if (customers.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Text(
                  'Abhi koi customer nahi hai.',
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(
              BahiSpacing.md,
              BahiSpacing.md,
              BahiSpacing.md,
              BahiSpacing.xl * 2,
            ),
            itemCount: customers.length,
            separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
            itemBuilder: (context, index) {
              final customer = customers[index];
              // Null for a helper (counter view, F7.4): no amount shown at all.
              final balance = customer.balancePaise;
              final positive = (balance ?? 0) > 0;
              final zero = balance == 0;
              final color = zero
                  ? Colors.black54
                  : (positive ? BahiColors.moneyIn : BahiColors.moneyOut);
              return Card(
                child: ListTile(
                  title: Text(customer.name),
                  subtitle: customer.phone != null ? Text(customer.phone!) : null,
                  trailing: balance == null
                      ? const Icon(Icons.chevron_right, color: BahiColors.muted)
                      : Text(
                          '₹${formatPaiseAsRupees(balance.abs())}',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color),
                        ),
                  onTap: () => widget.onSelectCustomer(customer),
                ),
              );
            },
          );
        },
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: widget.onAddCustomer,
        tooltip: 'Add Customer',
        child: const Icon(Icons.person_add),
      ),
    );
  }
}
