import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

enum _Period { today, week, month, all }

/// The owner's expense list (F5): filters by period, category and method,
/// pages through `GET /v1/expenses`, and shows the server's summary of the
/// WHOLE filter — so the total is right however few rows are loaded.
class ExpensesScreen extends StatefulWidget {
  const ExpensesScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.dataVersion,
    required this.onAddExpense,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Bumped after a write; the list re-fetches when it changes.
  final ValueListenable<int> dataVersion;
  final VoidCallback onAddExpense;
  final VoidCallback onBack;

  @override
  State<ExpensesScreen> createState() => _ExpensesScreenState();
}

class _ExpensesScreenState extends State<ExpensesScreen> {
  _Period _period = _Period.month;
  String? _categoryId;
  String? _method;
  List<ExpenseCategoryRecord> _categories = const [];

  final List<ExpenseRecord> _items = [];
  ExpenseSummary? _summary;
  String? _nextCursor;
  bool _loading = false;
  Object? _error;

  /// Increments on every fresh load, so a slow response for an old filter
  /// can never overwrite the list for the current one.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    widget.dataVersion.addListener(_reload);
    widget.ledgerRepository.listExpenseCategories(widget.accessToken).then((c) {
      if (mounted) setState(() => _categories = c);
    }, onError: (_) {});
    _reload();
  }

  @override
  void dispose() {
    widget.dataVersion.removeListener(_reload);
    super.dispose();
  }

  (String?, String?) _range() {
    final today = istCalendarToday();
    return switch (_period) {
      _Period.today => (formatBusinessDate(today), formatBusinessDate(today)),
      _Period.week => (formatBusinessDate(today.subtract(const Duration(days: 6))), formatBusinessDate(today)),
      _Period.month => (formatBusinessDate(DateTime.utc(today.year, today.month, 1)), formatBusinessDate(today)),
      _Period.all => (null, null),
    };
  }

  void _reload() {
    _generation++;
    setState(() {
      _items.clear();
      _summary = null;
      _nextCursor = null;
      _error = null;
    });
    _fetch(cursor: null);
  }

  Future<void> _fetch({required String? cursor}) async {
    final generation = _generation;
    final (from, to) = _range();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.ledgerRepository.listExpenses(
        widget.accessToken,
        from: from,
        to: to,
        categoryId: _categoryId,
        method: _method,
        cursor: cursor,
        limit: 50,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _items.addAll(page.items);
        _summary = page.summary;
        _nextCursor = page.nextCursor;
      });
    } catch (e) {
      if (mounted && generation == _generation) setState(() => _error = e);
    } finally {
      if (mounted && generation == _generation) setState(() => _loading = false);
    }
  }

  Widget _filters() {
    const periods = {
      _Period.today: 'Aaj',
      _Period.week: '7 din',
      _Period.month: 'Is mahine',
      _Period.all: 'Sab',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          children: [
            for (final entry in periods.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: _period == entry.key,
                onSelected: (_) {
                  _period = entry.key;
                  _reload();
                },
              ),
          ],
        ),
        const SizedBox(height: BahiSpacing.sm),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String?>(
                initialValue: _categoryId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Category'),
                items: [
                  const DropdownMenuItem<String?>(value: null, child: Text('Sab categories')),
                  for (final c in _categories) DropdownMenuItem<String?>(value: c.id, child: Text(c.name)),
                ],
                onChanged: (id) {
                  _categoryId = id;
                  _reload();
                },
              ),
            ),
            const SizedBox(width: BahiSpacing.sm),
            Expanded(
              child: DropdownButtonFormField<String?>(
                initialValue: _method,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Kaise diya'),
                items: const [
                  DropdownMenuItem<String?>(value: null, child: Text('Sab')),
                  DropdownMenuItem<String?>(value: 'CASH', child: Text('Cash')),
                  DropdownMenuItem<String?>(value: 'DIGITAL', child: Text('Digital / UPI')),
                ],
                onChanged: (m) {
                  _method = m;
                  _reload();
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _summaryCard(ExpenseSummary s) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Kul kharcha', style: TextStyle(fontSize: 15, color: BahiColors.muted)),
            Text(
              '₹${formatPaiseAsRupees(s.totalPaise)}',
              key: const Key('expense-total'),
              style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w700, color: BahiColors.moneyOut),
            ),
            Text(
              '${s.count} entries · Cash ₹${formatPaiseAsRupees(s.cashPaise)} · '
              'Digital ₹${formatPaiseAsRupees(s.digitalPaise)}',
              style: const TextStyle(fontSize: 15, color: BahiColors.muted),
            ),
            if (s.byCategory.length > 1) ...[
              const SizedBox(height: BahiSpacing.sm),
              for (final c in s.byCategory.take(5))
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    children: [
                      Expanded(child: Text(c.name, style: const TextStyle(fontSize: 15))),
                      Text('₹${formatPaiseAsRupees(c.totalPaise)}', style: const TextStyle(fontSize: 15)),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _row(ExpenseRecord e) {
    final detail = [
      e.businessDate,
      e.method == 'CASH' ? 'Cash' : 'Digital',
      if (e.reference != null) 'Ref ${e.reference}',
    ].join(' · ');
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: BahiSpacing.sm),
      leading: const BahiIconTile(icon: Icons.account_balance_wallet_outlined, tint: BahiColors.moneyOut, size: 44),
      title: Text(e.categoryName, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      subtitle: Text(e.note == null ? detail : '${e.note}\n$detail'),
      isThreeLine: e.note != null,
      trailing: Text(
        '₹${formatPaiseAsRupees(e.amountPaise)}',
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: BahiColors.moneyOut),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = _summary;
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(icon: Icons.arrow_back_ios_new_rounded, onBack: widget.onBack),
        title: const Text('Kharche (Expenses)'),
      ),
      body: RefreshIndicator(
        onRefresh: () async => _reload(),
        child: ListView(
          padding: const EdgeInsets.all(BahiSpacing.md),
          children: [
            _filters(),
            const SizedBox(height: BahiSpacing.md),
            if (summary != null) _summaryCard(summary),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: BahiSpacing.md),
                child: Column(
                  children: [
                    Text(
                      _error is ApiException ? (_error as ApiException).messageHi : 'Kharche load nahi hue.',
                      style: const TextStyle(fontSize: 16, color: BahiColors.moneyOut),
                    ),
                    TextButton(
                      onPressed: () => _items.isEmpty ? _reload() : _fetch(cursor: _nextCursor),
                      child: const Text('Dobara koshish karein'),
                    ),
                  ],
                ),
              ),
            if (summary != null && _items.isEmpty && _error == null)
              const Padding(
                padding: EdgeInsets.all(BahiSpacing.lg),
                child: Text('Is filter mein koi kharcha nahi.', textAlign: TextAlign.center, style: TextStyle(fontSize: 16)),
              ),
            for (final e in _items) _row(e),
            if (_loading)
              const Padding(padding: EdgeInsets.all(BahiSpacing.md), child: Center(child: CircularProgressIndicator()))
            else if (_nextCursor != null && _error == null)
              Center(
                child: TextButton(
                  onPressed: () => _fetch(cursor: _nextCursor),
                  child: Text('Aur dikhayein (${_items.length} / ${summary?.count ?? '?'})'),
                ),
              ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: widget.onAddExpense,
        icon: const Icon(Icons.add_rounded),
        label: const Text('Naya kharcha'),
      ),
    );
  }
}
