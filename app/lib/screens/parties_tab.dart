import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/supplier_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
import '../widgets/ui_kit.dart';

enum PartyKind { customer, supplier }

/// The Parties tab, as the reference: Customers (real, from
/// `GET /v1/customers`) and Suppliers (session-local — no supplier backend
/// exists yet) behind two pills, with search and a "you will get" summary.
class PartiesTab extends StatefulWidget {
  const PartiesTab({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.supplierStore,
    required this.dataVersion,
    required this.onSelectCustomer,
    required this.onAddParty,
    required this.onAddNewSale,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final SupplierStore supplierStore;
  final ValueListenable<int> dataVersion;
  final void Function(CustomerSummary customer) onSelectCustomer;
  final void Function(PartyKind kind) onAddParty;
  final VoidCallback onAddNewSale;

  @override
  State<PartiesTab> createState() => _PartiesTabState();
}

class _PartiesTabState extends State<PartiesTab> {
  late Future<List<CustomerSummary>> _customers;
  PartyKind _kind = PartyKind.customer;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    widget.dataVersion.addListener(_refresh);
    widget.supplierStore.addListener(_onSuppliers);
  }

  @override
  void dispose() {
    widget.dataVersion.removeListener(_refresh);
    widget.supplierStore.removeListener(_onSuppliers);
    super.dispose();
  }

  void _onSuppliers() => setState(() {});

  void _refresh() {
    if (!mounted) return;
    // A block body: an arrow would return the Future from setState's callback.
    setState(() {
      _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    });
  }

  bool _matches(String name, String? phone) {
    final q = _query.trim().toLowerCase();
    return q.isEmpty || name.toLowerCase().contains(q) || (phone ?? '').contains(q);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: FutureBuilder<List<CustomerSummary>>(
          future: _customers,
          builder: (context, snapshot) {
            final customerCount = snapshot.data?.length ?? 0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.md, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text('Parties', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
                      ),
                      BahiPill(
                        label: _kind == PartyKind.customer ? 'Add Customer' : 'Add Supplier',
                        icon: Icons.add,
                        dense: true,
                        onPressed: () => widget.onAddParty(_kind),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.md, BahiSpacing.md, BahiSpacing.sm),
                  child: BahiSegmentedPills<PartyKind>(
                    options: const {PartyKind.customer: 'Customers', PartyKind.supplier: 'Suppliers'},
                    selected: _kind,
                    badges: {
                      PartyKind.customer: customerCount,
                      PartyKind.supplier: widget.supplierStore.suppliers.length,
                    },
                    onChanged: (k) => setState(() => _kind = k),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.md),
                  child: BahiSearchField(
                    hint: _kind == PartyKind.customer ? 'Search customers' : 'Search suppliers',
                    onChanged: (q) => setState(() => _query = q),
                  ),
                ),
                const SizedBox(height: BahiSpacing.sm),
                Expanded(
                  child: _kind == PartyKind.customer ? _customerList(snapshot) : _supplierList(),
                ),
              ],
            );
          },
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.photo_camera_outlined,
        circleTooltip: 'Bill scan karein',
        onCircle: () => showComingSoon(context, 'Bill scan karna'),
        pillIcon: Icons.mic_none_rounded,
        pillLabel: 'Add New Sale',
        onPill: widget.onAddNewSale,
      ),
    );
  }

  Widget _summary(String label, int paise, Color color) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg, vertical: BahiSpacing.md + 2),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: const TextStyle(fontSize: 15, letterSpacing: 1.4, fontWeight: FontWeight.w600),
              ),
            ),
            Text(
              '₹${formatPaiseAsRupees(paise)}',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: color),
            ),
          ],
        ),
      ),
    );
  }

  Widget _customerList(AsyncSnapshot<List<CustomerSummary>> snapshot) {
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
    final all = snapshot.data!;
    final willGet = all.where((c) => c.balancePaise > 0).fold(0, (s, c) => s + c.balancePaise);
    final willGive = all.where((c) => c.balancePaise < 0).fold(0, (s, c) => s - c.balancePaise);
    final shown = all.where((c) => _matches(c.name, c.phone)).toList();

    return RefreshIndicator(
      onRefresh: () async => _refresh(),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 120),
        children: [
          _summary('YOU WILL GET', willGet, BahiColors.moneyIn),
          if (willGive > 0) ...[
            const SizedBox(height: BahiSpacing.sm),
            _summary('YOU WILL GIVE', willGive, BahiColors.moneyOut),
          ],
          const SizedBox(height: BahiSpacing.md),
          if (all.isEmpty)
            _empty('Abhi koi customer nahi hai.\n"Add Customer" dabakar pehla customer jodein.')
          else if (shown.isEmpty)
            _empty('"$_query" naam ka koi customer nahi mila.')
          else
            for (final c in shown) ...[
              BahiEntityRow(
                title: c.name,
                subtitle: c.phone,
                amountPaise: c.balancePaise,
                positiveLabel: "You'll Get",
                negativeLabel: "You'll Give",
                zeroLabel: 'Settled',
                onTap: () => widget.onSelectCustomer(c),
              ),
              const SizedBox(height: BahiSpacing.sm),
            ],
        ],
      ),
    );
  }

  Widget _supplierList() {
    final all = widget.supplierStore.suppliers;
    final shown = all.where((s) => _matches(s.name, s.phone)).toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 120),
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: BahiSpacing.sm),
          child: Text(
            'Suppliers abhi sirf is device par rehte hain — server par sync jald.',
            style: TextStyle(fontSize: 13, color: BahiColors.muted),
          ),
        ),
        if (all.isEmpty)
          _empty('Abhi koi supplier nahi hai.\n"Add Supplier" dabakar jodein.')
        else if (shown.isEmpty)
          _empty('"$_query" naam ka koi supplier nahi mila.')
        else
          for (final s in shown) ...[
            BahiEntityRow(
              title: s.name,
              subtitle: s.phone,
              // A supplier's positive balance is money the shop owes, so it
              // is shown on the "out" side: red, "You'll Give".
              amountPaise: -s.balancePaise,
              positiveLabel: "You'll Get",
              negativeLabel: "You'll Give",
              zeroLabel: 'Settled',
            ),
            const SizedBox(height: BahiSpacing.sm),
          ],
      ],
    );
  }

  Widget _empty(String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: BahiSpacing.xl),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 16, color: BahiColors.muted, height: 1.4),
        ),
      );
}
