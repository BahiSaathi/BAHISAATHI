import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/supplier_store.dart';
import 'customer_list_screen.dart';
import 'suppliers_tab.dart';

/// The Parties tab: Customers (real, backend-wired) and Suppliers (UI-only,
/// in-memory — no supplier backend exists yet) as two sub-tabs, matching
/// the reference app's layout.
class PartiesTab extends StatelessWidget {
  const PartiesTab({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.supplierStore,
    required this.onSelectCustomer,
    required this.onAddCustomer,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final SupplierStore supplierStore;
  final void Function(CustomerSummary customer) onSelectCustomer;
  final VoidCallback onAddCustomer;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Parties'),
          bottom: const TabBar(
            tabs: [Tab(text: 'Customers'), Tab(text: 'Suppliers')],
          ),
        ),
        body: TabBarView(
          children: [
            CustomerListScreen(
              ledgerRepository: ledgerRepository,
              accessToken: accessToken,
              onSelectCustomer: onSelectCustomer,
              onAddCustomer: onAddCustomer,
              embedded: true,
            ),
            SuppliersTab(supplierStore: supplierStore),
          ],
        ),
      ),
    );
  }
}
