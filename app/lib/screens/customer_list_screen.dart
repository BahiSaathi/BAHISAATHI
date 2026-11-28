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
    required this.onBack,
    this.title = 'Customers',
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final void Function(CustomerSummary customer) onSelectCustomer;
  final VoidCallback onAddCustomer;
  final VoidCallback onBack;
  final String title;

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
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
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
                'Customers load nahi hue.\n${snapshot.error}',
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
              final positive = customer.balancePaise > 0;
              final zero = customer.balancePaise == 0;
              final color = zero
                  ? Colors.black54
                  : (positive ? BahiColors.moneyIn : BahiColors.moneyOut);
              return Card(
                child: ListTile(
                  title: Text(customer.name),
                  subtitle: customer.phone != null ? Text(customer.phone!) : null,
                  trailing: Text(
                    '₹${formatPaiseAsRupees(customer.balancePaise.abs())}',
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
