import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// Record an expense paid now (F5): ONE `POST /v1/expenses`.
///
/// Owner only (decision D-051) — enforced by the server whatever this screen
/// shows; a helper is told so here rather than handed a form that would only
/// be refused. Read back before saving; the attempt (key and clock) is frozen
/// so a retry after a lost response is replayed, never spent twice.
class ExpenseScreen extends StatefulWidget {
  const ExpenseScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.isOwner,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final bool isOwner;
  final void Function(ExpenseRecord expense) onSaved;
  final VoidCallback onBack;

  @override
  State<ExpenseScreen> createState() => _ExpenseScreenState();
}

/// The latest date an expense may carry: today in IST. Past dates are fine
/// (rent paid for last month is recorded on the day it was paid).
DateTime _todayIst() {
  final t = istCalendarToday();
  return DateTime(t.year, t.month, t.day);
}

String _ymd(DateTime d) =>
    formatBusinessDate(DateTime.utc(d.year, d.month, d.day));

/// Owns its controller, so it is disposed with the dialog — after the closing
/// animation, not while the field is still on screen.
class _NewCategoryDialog extends StatefulWidget {
  const _NewCategoryDialog();

  @override
  State<_NewCategoryDialog> createState() => _NewCategoryDialogState();
}

class _NewCategoryDialogState extends State<_NewCategoryDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Naya category'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 60,
        decoration: const InputDecoration(hintText: 'Jaise: Chai-paani, Safai'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Rehne dein'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: const Text('Jodein'),
        ),
      ],
    );
  }
}

class _ExpenseScreenState extends State<ExpenseScreen> {
  List<ExpenseCategoryRecord>? _categories;
  Object? _loadError;
  ExpenseCategoryRecord? _category;
  final _amount = TextEditingController();
  final _note = TextEditingController();
  final _reference = TextEditingController();
  String _method = 'CASH';
  late DateTime _date = _todayIst();
  String? _error;
  bool _saving = false;
  String? _frozen;
  String? _key;
  DateTime? _occurredAt;

  /// Set when a save failed with no answer from the server (network): it may
  /// or may not have been recorded. Until it is resolved the form is locked,
  /// so the only way forward is to re-send the SAME attempt (same key — the
  /// server replays it rather than recording it twice). Editing first would
  /// mint a new key and could post a duplicate (independent review, F5).
  bool _uncertain = false;

  @override
  void initState() {
    super.initState();
    if (widget.isOwner) _loadCategories();
  }

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    _reference.dispose();
    super.dispose();
  }

  Future<void> _loadCategories() async {
    setState(() => _loadError = null);
    try {
      final list = await widget.ledgerRepository.listExpenseCategories(
        widget.accessToken,
      );
      if (mounted) setState(() => _categories = list);
    } catch (e) {
      if (mounted) setState(() => _loadError = e);
    }
  }

  Future<void> _addCategory() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NewCategoryDialog(),
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      final added = await widget.ledgerRepository.createExpenseCategory(
        accessToken: widget.accessToken,
        name: name,
      );
      if (!mounted) return;
      setState(() {
        final list = [...?_categories];
        if (!list.any((c) => c.id == added.id)) list.add(added);
        _categories = list;
        _category = added;
        _error = null;
      });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Category nahi jud payi — network check karke dobara koshish karein.',
        );
      }
    }
  }

  Future<void> _pickDate() async {
    final today = _todayIst();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: today.subtract(const Duration(days: 366)),
      lastDate: today,
    );
    if (picked != null && mounted) setState(() => _date = picked);
  }

  Future<void> _save() async {
    int? amount;
    try {
      amount = parseRupeesToPaise(_amount.text.trim());
    } on MoneyError {
      amount = null;
    }
    String? error;
    if (_category == null) {
      error = 'Kis cheez ka kharcha — category chunein';
    } else if (amount == null || amount <= 0) {
      error = 'Sahi rashi likhein, jaise 500 ya 500.50';
    } else if (_date.isAfter(_todayIst())) {
      error = 'Aage ki tareekh ka kharcha nahi likh sakte';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    final note = _note.text.trim();
    final reference = _reference.text.trim();
    final businessDate = _ymd(_date);
    final snapshot =
        '${_category!.id}|$amount|$_method|$businessDate|$note|$reference';
    if (snapshot != _frozen) {
      _frozen = snapshot;
      _key = newIdempotencyKey();
      _occurredAt = DateTime.now();
    }
    final isToday = businessDate == businessDateNowIst();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Yeh kharcha save hoga'),
        content: Text(
          '${_category!.name}: ₹${formatPaiseAsRupees(amount!)}\n'
          '${_method == 'CASH' ? 'Cash se diya' : 'Digital / UPI se diya'}\n'
          'Tareekh: ${isToday ? 'Aaj' : businessDate}'
          '${note.isEmpty ? '' : '\nNote: $note'}'
          '${reference.isEmpty ? '' : '\nReference: $reference'}',
          style: const TextStyle(fontSize: 17, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Badlein'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Confirm & Save'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.ledgerRepository.createExpense(
        accessToken: widget.accessToken,
        categoryId: _category!.id,
        amountPaise: amount!,
        method: _method,
        note: note.isEmpty ? null : note,
        reference: reference.isEmpty ? null : reference,
        occurredAt: _occurredAt!,
        businessDate: businessDate,
        idempotencyKey: _key!,
      );
      if (mounted) widget.onSaved(saved);
    } on ApiException catch (e) {
      // The server answered: nothing was recorded, so editing is safe again.
      if (mounted) {
        setState(() {
          _uncertain = false;
          _error = e.messageHi;
        });
      }
    } on PendingMoneyWriteRecovered<ExpenseRecord> catch (e) {
      if (mounted) widget.onSaved(e.result);
    } on PendingMoneyWriteBlocked catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(() {
          _uncertain = true;
          _error =
              'Network se baat nahi ho payi — pata nahi kharcha save hua ya nahi. '
              'Dobara Save dabayein: wahi kharcha bheja jayega, do baar nahi judega. '
              'Kuch badalna ho to pehle Kharche list mein dekh lein.';
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _categoryPicker() {
    if (_loadError != null) {
      return Row(
        children: [
          const Expanded(
            child: Text(
              'Categories load nahi hui.',
              style: TextStyle(fontSize: 16),
            ),
          ),
          TextButton(onPressed: _loadCategories, child: const Text('Dobara')),
        ],
      );
    }
    final categories = _categories;
    if (categories == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final c in categories)
          ChoiceChip(
            label: Text(c.name),
            selected: _category?.id == c.id,
            onSelected: _uncertain
                ? null
                : (_) => setState(() {
                    _category = c;
                    _error = null;
                  }),
          ),
        ActionChip(
          avatar: const Icon(Icons.add_rounded, size: 18),
          label: const Text('Naya'),
          onPressed: _uncertain ? null : _addCategory,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final businessDate = _ymd(_date);
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(
          icon: Icons.arrow_back_ios_new_rounded,
          busy: _saving,
          onBack: widget.onBack,
        ),
        title: const Text('Expense'),
      ),
      body: !widget.isOwner
          ? const Padding(
              padding: EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Kharcha sirf owner likh sakte hain.',
                style: TextStyle(fontSize: 17),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(BahiSpacing.md),
              children: [
                const BahiSectionLabel('Kis cheez ka kharcha'),
                const SizedBox(height: BahiSpacing.sm),
                _categoryPicker(),
                const SizedBox(height: BahiSpacing.md),
                TextField(
                  controller: _amount,
                  readOnly: _uncertain,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: 'Rashi (₹)'),
                ),
                const SizedBox(height: BahiSpacing.sm),
                BahiSegmentedPills<String>(
                  options: const {'CASH': 'Cash', 'DIGITAL': 'Digital / UPI'},
                  selected: _method,
                  onChanged: (m) {
                    if (!_uncertain) setState(() => _method = m);
                  },
                ),
                const SizedBox(height: BahiSpacing.sm),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.event_outlined),
                  title: Text(
                    businessDate == businessDateNowIst()
                        ? 'Aaj ($businessDate)'
                        : businessDate,
                    style: const TextStyle(fontSize: 17),
                  ),
                  trailing: TextButton(
                    onPressed: _uncertain ? null : _pickDate,
                    child: const Text('Tareekh badlein'),
                  ),
                ),
                TextField(
                  controller: _note,
                  readOnly: _uncertain,
                  maxLength: 500,
                  decoration: const InputDecoration(
                    labelText: 'Description — optional',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: BahiSpacing.sm),
                TextField(
                  controller: _reference,
                  readOnly: _uncertain,
                  maxLength: 60,
                  decoration: const InputDecoration(
                    labelText: 'Reference / bill no. — optional',
                    counterText: '',
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: BahiSpacing.sm),
                  Text(
                    _error!,
                    style: const TextStyle(
                      color: BahiColors.moneyOut,
                      fontSize: 15,
                    ),
                  ),
                ],
              ],
            ),
      bottomNavigationBar: !widget.isOwner
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.md),
                child: _saving
                    ? const Center(
                        heightFactor: 1.5,
                        child: CircularProgressIndicator(),
                      )
                    : BahiPill(
                        label: 'Save',
                        icon: Icons.check_rounded,
                        style: BahiPillStyle.filled,
                        expand: true,
                        onPressed: _save,
                      ),
              ),
            ),
    );
  }
}
