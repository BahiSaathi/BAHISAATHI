import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
import '../widgets/ui_kit.dart';

enum PartyKind { customer, supplier }

/// The Parties tab, as the reference: Customers (`GET /v1/customers`) and
/// Suppliers (`GET /v1/suppliers`, F4) behind two pills, with search and a
/// summary. Both lists are the server's and re-fetch after any write.
class PartiesTab extends StatefulWidget {
  const PartiesTab({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.dataVersion,
    required this.onSelectCustomer,
    required this.onSelectSupplier,
    required this.onAddParty,
    required this.onAddNewSale,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final ValueListenable<int> dataVersion;
  final void Function(CustomerSummary customer) onSelectCustomer;

  /// Opens Payment Out for the supplier (owner only; the screen says so).
  final void Function(SupplierRecord supplier) onSelectSupplier;
  final void Function(PartyKind kind) onAddParty;
  final VoidCallback onAddNewSale;

  @override
  State<PartiesTab> createState() => _PartiesTabState();
}

class _PartiesTabState extends State<PartiesTab> {
  late Future<List<CustomerSummary>> _customers;
  late Future<List<SupplierRecord>> _suppliers;
  PartyKind _kind = PartyKind.customer;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    _suppliers = _loadSuppliers();
    widget.dataVersion.addListener(_refresh);
  }

  @override
  void dispose() {
    widget.dataVersion.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    // A block body: an arrow would return the Future from setState's callback.
    setState(() {
      _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
      _suppliers = _loadSuppliers();
    });
  }

  /// Loads suppliers and keeps the Suppliers badge's count in step.
  Future<List<SupplierRecord>> _loadSuppliers() {
    final future = widget.ledgerRepository.listSuppliers(widget.accessToken);
    future.then((list) {
      if (mounted && list.length != _supplierCount) setState(() => _supplierCount = list.length);
    }, onError: (Object _) {});
    return future;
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
                      // Shown once the list has loaded; the count is the server's.
                      PartyKind.supplier: _supplierCount,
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
    // A helper's list carries no balances (counter view, F7.4): no totals then.
    final withDues = all.any((c) => c.balancePaise != null);
    final willGet = all.fold(0, (s, c) => s + ((c.balancePaise ?? 0) > 0 ? c.balancePaise! : 0));
    final willGive = all.fold(0, (s, c) => s - ((c.balancePaise ?? 0) < 0 ? c.balancePaise! : 0));
    final shown = all.where((c) => _matches(c.name, c.phone)).toList();

    return RefreshIndicator(
      onRefresh: () async => _refresh(),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 120),
        children: [
          if (withDues) _summary('YOU WILL GET', willGet, BahiColors.moneyIn),
          if (withDues && willGive > 0) ...[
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

  int _supplierCount = 0;

  Widget _supplierList() {
    return FutureBuilder<List<SupplierRecord>>(
      future: _suppliers,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _empty('Suppliers load nahi hue.'),
              OutlinedButton(onPressed: _refresh, child: const Text('Dobara koshish karein')),
            ],
          );
        }
        final all = snapshot.data!;
        final shown = all.where((s) => _matches(s.name, null)).toList();
        final withDues = all.any((s) => s.balancePaise != null); // owner only (F7.4)
        final owed = all.fold(0, (sum, s) => sum + ((s.balancePaise ?? 0) > 0 ? s.balancePaise! : 0));
        return ListView(
          padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 120),
          children: [
            if (all.isNotEmpty && withDues) ...[
              _summary('YOU WILL GIVE', owed, BahiColors.moneyOut),
              const SizedBox(height: BahiSpacing.sm),
            ],
            if (all.isEmpty)
              _empty('Abhi koi supplier nahi hai.\n"Add Supplier" dabakar jodein.')
            else if (shown.isEmpty)
              _empty('"$_query" naam ka koi supplier nahi mila.')
            else
              for (final s in shown) ...[
                BahiEntityRow(
                  title: s.name,
                  // A supplier's positive balance is money the shop owes, so it
                  // is shown on the "out" side: red, "You'll Give".
                  amountPaise: s.balancePaise == null ? null : -s.balancePaise!,
                  positiveLabel: "You'll Get",
                  negativeLabel: "You'll Give",
                  zeroLabel: 'Settled',
                  onTap: () => widget.onSelectSupplier(s),
                ),
                const SizedBox(height: BahiSpacing.sm),
              ],
          ],
        );
      },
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
