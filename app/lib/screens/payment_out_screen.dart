import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// Pay a supplier's dues from the till (F4): ONE `POST /v1/suppliers/{id}/payments`.
///
/// Owner only (decision D-050) — enforced by the server whatever this screen
/// shows; a helper is told so here rather than handed a form that would only
/// be refused. Read back before saving; the attempt (key and clock) is frozen
/// so a retry after a lost response is replayed, never paid twice. Paying
/// more than is owed is allowed and recorded as an advance.
class PaymentOutScreen extends StatefulWidget {
  const PaymentOutScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.isOwner,
    this.supplier,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final bool isOwner;

  /// Preselected when opened from a supplier's row; otherwise picked here.
  final SupplierRecord? supplier;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<PaymentOutScreen> createState() => _PaymentOutScreenState();
}

class _PaymentOutScreenState extends State<PaymentOutScreen> {
  late final Future<List<SupplierRecord>> _suppliers = widget.ledgerRepository
      .listSuppliers(widget.accessToken);
  late SupplierRecord? _supplier = widget.supplier;
  final _amount = TextEditingController();
  final _note = TextEditingController();
  String _method = 'CASH';
  String? _error;
  bool _saving = false;
  String? _frozen;
  String? _key;
  DateTime? _occurredAt;
  String? _businessDate;

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    int? amount;
    try {
      amount = parseRupeesToPaise(_amount.text.trim());
    } on MoneyError {
      amount = null;
    }
    String? error;
    if (_supplier == null) {
      error = 'Supplier chunein';
    } else if (amount == null || amount <= 0) {
      error = 'Sahi rashi likhein, jaise 500 ya 500.50';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    final note = _note.text.trim();
    final snapshot = '${_supplier!.id}|$amount|$_method|$note';
    if (snapshot != _frozen) {
      _frozen = snapshot;
      _key = newIdempotencyKey();
      _occurredAt = DateTime.now();
      _businessDate = businessDateNowIst();
    }
    // Payment Out is owner only, and the owner's supplier list always carries
    // the balance (only a helper's is null, F7.4).
    final after = (_supplier!.balancePaise ?? 0) - amount!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Yeh save hoga'),
        content: Text(
          '₹${formatPaiseAsRupees(amount!)} (${_method == 'CASH' ? 'Cash' : 'Digital'}) '
          '${_supplier!.name} ko diya.\n'
          '${after >= 0 ? 'Dena baaki: ₹${formatPaiseAsRupees(after)}' : 'Advance: ₹${formatPaiseAsRupees(-after)}'}',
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
      await widget.ledgerRepository.payOut(
        accessToken: widget.accessToken,
        supplierId: _supplier!.id,
        amountPaise: amount,
        method: _method,
        note: note.isEmpty ? null : note,
        occurredAt: _occurredAt!,
        businessDate: _businessDate!,
        idempotencyKey: _key!,
      );
      if (mounted) widget.onSaved();
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } on PendingMoneyWriteRecovered<RecordTxnResult> {
      if (mounted) widget.onSaved();
    } on PendingMoneyWriteBlocked catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Network se baat nahi ho payi. Dobara Save dabayein — '
              'agar payment save ho chuka hai to dobara nahi jayega.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(
          icon: Icons.arrow_back_ios_new_rounded,
          busy: _saving,
          onBack: widget.onBack,
        ),
        title: const Text('Payment Out'),
      ),
      body: !widget.isOwner
          ? const Padding(
              padding: EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Supplier ka baaki chukana sirf owner kar sakte hain. '
                'Maal aane par turant diya gaya paisa Purchase mein likhein.',
                style: TextStyle(fontSize: 17),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(BahiSpacing.md),
              children: [
                FutureBuilder<List<SupplierRecord>>(
                  future: _suppliers,
                  builder: (context, snapshot) {
                    final suppliers = snapshot.data ?? const <SupplierRecord>[];
                    final picked = _supplier;
                    // The preselected supplier first, then the rest, each once.
                    final seen = <String>{};
                    final items = <DropdownMenuItem<String>>[
                      for (final s in [?picked, ...suppliers])
                        if (seen.add(s.id))
                          DropdownMenuItem(value: s.id, child: Text(s.name)),
                    ];
                    return DropdownButtonFormField<String>(
                      initialValue: picked?.id,
                      decoration: const InputDecoration(labelText: 'Supplier'),
                      items: items,
                      onChanged: (id) => setState(() {
                        _supplier =
                            suppliers.where((s) => s.id == id).firstOrNull ??
                            _supplier;
                        _error = null;
                      }),
                    );
                  },
                ),
                if (_supplier?.balancePaise case final balance?)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      balance >= 0
                          ? 'Dena baaki: ₹${formatPaiseAsRupees(balance)}'
                          : 'Advance diya hua: ₹${formatPaiseAsRupees(-balance)}',
                      style: const TextStyle(
                        fontSize: 15,
                        color: BahiColors.muted,
                      ),
                    ),
                  ),
                const SizedBox(height: BahiSpacing.md),
                TextField(
                  controller: _amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: 'Rashi (₹)'),
                ),
                const SizedBox(height: BahiSpacing.sm),
                BahiSegmentedPills<String>(
                  options: const {'CASH': 'Cash', 'DIGITAL': 'Digital / UPI'},
                  selected: _method,
                  onChanged: (m) => setState(() => _method = m),
                ),
                const SizedBox(height: BahiSpacing.sm),
                TextField(
                  controller: _note,
                  maxLength: 500,
                  decoration: const InputDecoration(
                    labelText: 'Note — optional',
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
