import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
import '../widgets/pin_check.dart';
import '../widgets/ui_kit.dart';

enum PartyKind { customer, supplier }

/// The Parties tab, as the reference: Customers (`GET /v1/customers`) and
/// Suppliers (`GET /v1/suppliers`, F4) behind two pills, with search and a
/// summary. Both lists are the server's and re-fetch after any write.
///
/// D-072: the owner can tap "Chunein", tick parties and take them off the list
/// (read-back, then the PIN). Only a party with nothing owed either way can go,
/// nothing is deleted, and "Hataye gaye dikhayein" brings them back.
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
    this.isOwner = false,
    this.onScanBill,
    this.onChanged,
  });

  /// Choosing parties is offered to the owner only; the server enforces it.
  final bool isOwner;

  /// Reads a photographed bill into New Sale, as on Home.
  final VoidCallback? onScanBill;

  /// Parties were taken off the list or brought back.
  final VoidCallback? onChanged;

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

  /// Choosing parties, and the ticked ones (id → name).
  bool _selecting = false;
  final Map<String, String> _selected = {};

  /// Also list the parties taken off the list.
  bool _showArchived = false;
  bool _busy = false;

  void _stopSelecting() {
    _selecting = false;
    _selected.clear();
  }

  void _toggle(String id, String name) => setState(() {
        if (_selected.remove(id) == null) _selected[id] = name;
      });

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// Read-back, then the PIN, then one call for all of them.
  Future<void> _archive(Map<String, String> parties, {required bool archived}) async {
    if (parties.isEmpty || _busy) return;
    final suppliers = _kind == PartyKind.supplier;
    final who = suppliers ? 'supplier' : 'customer';
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(archived ? '${parties.length} $who list se hatayein?' : '$who wapas laayein?'),
        content: SingleChildScrollView(
          child: Text(
            '${parties.values.join('\n')}\n\n'
            '${archived ? 'Purana hisaab mitega nahi. "Hataye gaye dikhayein" se wapas laa sakte hain.' : 'List mein phir se dikhega, purane hisaab ke saath.'}',
            style: const TextStyle(fontSize: 17),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Nahi')),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(archived ? 'Haan, hatayein' : 'Haan, wapas laayein'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final done = await runWithPin<bool>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        action: () async {
          await widget.ledgerRepository.archiveParties(
            accessToken: widget.accessToken,
            suppliers: suppliers,
            ids: parties.keys.toList(),
            archived: archived,
          );
          return true;
        },
      );
      if (done == null || !mounted) return; // PIN cancelled: nothing changed
      setState(_stopSelecting);
      _say(archived ? '${parties.length} $who list se hata diye.' : '${parties.values.first} wapas aa gaye.');
      _refresh();
      widget.onChanged?.call();
    } on ApiException catch (e) {
      _say(e.details['reason'] == 'balance_not_zero'
          ? 'Inme se kisi ka hisaab baaki hai. Pehle hisaab barabar karein.'
          : e.messageHi);
      _refresh();
    } catch (_) {
      _say('Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// One row: tap to open, or a tick while choosing. One that still has a
  /// balance cannot be ticked, and says why.
  Widget _row({
    required String id,
    required String name,
    required bool archived,
    required int? balancePaise,
    required BahiEntityRow row,
  }) {
    if (_selecting) {
      final clear = balancePaise == 0;
      return Card(
        child: CheckboxListTile(
          value: _selected.containsKey(id),
          onChanged: clear && !archived ? (_) => _toggle(id, name) : null,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(name),
          subtitle: Text(archived
              ? 'Pehle se hataya hua'
              : clear
                  ? 'Hisaab barabar'
                  : 'Hisaab baaki hai (₹${formatPaiseAsRupees((balancePaise ?? 0).abs())}) — abhi nahi hat sakta'),
        ),
      );
    }
    if (!archived) return row;
    return Card(
      child: ListTile(
        title: Text(name, style: const TextStyle(color: BahiColors.muted)),
        subtitle: const Text('List se hataya hua'),
        trailing: TextButton(
          onPressed: _busy ? null : () => _archive({id: name}, archived: false),
          child: const Text('Wapas laayein'),
        ),
      ),
    );
  }

  Widget _archivedSwitch() => SwitchListTile(
        value: _showArchived,
        onChanged: (v) {
          _showArchived = v;
          _refresh();
        },
        title: const Text('Hataye gaye dikhayein'),
      );

  Future<List<CustomerSummary>> _loadCustomers() =>
      widget.ledgerRepository.listCustomers(widget.accessToken, includeArchived: _showArchived);

  @override
  void initState() {
    super.initState();
    _customers = _loadCustomers();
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
      _customers = _loadCustomers();
      _suppliers = _loadSuppliers();
    });
  }

  /// Loads suppliers and keeps the Suppliers badge's count in step.
  Future<List<SupplierRecord>> _loadSuppliers() {
    final future = widget.ledgerRepository.listSuppliers(widget.accessToken, includeArchived: _showArchived);
    future.then((list) {
      final count = list.where((s) => !s.archived).length;
      if (mounted && count != _supplierCount) setState(() => _supplierCount = count);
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
            final customerCount = snapshot.data?.where((c) => !c.archived).length ?? 0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.md, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _selecting ? '${_selected.length} chune' : 'Parties',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (_selecting)
                        TextButton(onPressed: () => setState(_stopSelecting), child: const Text('Rehne dein')),
                    ],
                  ),
                ),
                // Their own line: beside the title they do not fit a small phone.
                if (!_selecting)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 0),
                    child: Row(
                      children: [
                        if (widget.isOwner) ...[
                          Expanded(
                            child: BahiPill(
                              label: 'Chunein',
                              icon: Icons.checklist_rounded,
                              dense: true,
                              expand: true,
                              onPressed: () => setState(() => _selecting = true),
                            ),
                          ),
                          const SizedBox(width: BahiSpacing.sm),
                        ],
                        Expanded(
                          flex: 2,
                          child: BahiPill(
                            label: _kind == PartyKind.customer ? 'Add Customer' : 'Add Supplier',
                            icon: Icons.add,
                            dense: true,
                            expand: true,
                            onPressed: () => widget.onAddParty(_kind),
                          ),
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
                    onChanged: (k) => setState(() {
                      _kind = k;
                      _stopSelecting();
                    }),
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
      floatingActionButton: _selecting
          ? FilledButton(
              style: FilledButton.styleFrom(backgroundColor: BahiColors.moneyOut, minimumSize: const Size(240, 56)),
              onPressed: _selected.isEmpty || _busy ? null : () => _archive(Map.of(_selected), archived: true),
              child: Text(_busy ? 'Hata rahe hain…' : 'List se hatayein (${_selected.length})'),
            )
          : BahiActionRow(
        circleIcon: Icons.photo_camera_outlined,
        circleTooltip: 'Bill scan karein',
        onCircle: widget.onScanBill ?? widget.onAddNewSale,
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
          'Customers load nahi hue.\n${loadErrorWords(snapshot.error)}',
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
              _row(
                id: c.id,
                name: c.name,
                archived: c.archived,
                balancePaise: c.balancePaise,
                row: BahiEntityRow(
                  title: c.name,
                  subtitle: c.phone,
                  amountPaise: c.balancePaise,
                  positiveLabel: "You'll Get",
                  negativeLabel: "You'll Give",
                  zeroLabel: 'Settled',
                  onTap: () => widget.onSelectCustomer(c),
                ),
              ),
              const SizedBox(height: BahiSpacing.sm),
            ],
          if (widget.isOwner && !_selecting) _archivedSwitch(),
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
                _row(
                  id: s.id,
                  name: s.name,
                  archived: s.archived,
                  balancePaise: s.balancePaise,
                  row: BahiEntityRow(
                  title: s.name,
                  // A supplier's positive balance is money the shop owes, so it
                  // is shown on the "out" side: red, "You'll Give".
                  amountPaise: s.balancePaise == null ? null : -s.balancePaise!,
                  positiveLabel: "You'll Get",
                  negativeLabel: "You'll Give",
                  zeroLabel: 'Settled',
                  onTap: () => widget.onSelectSupplier(s),
                  ),
                ),
                const SizedBox(height: BahiSpacing.sm),
              ],
            if (widget.isOwner && !_selecting) _archivedSwitch(),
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
