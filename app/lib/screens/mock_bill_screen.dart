import 'package:material_ui/material_ui.dart';

import '../core/business_date.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/create_bill_sheet.dart';
import '../widgets/ui_kit.dart';

/// The form behind every "Create New Bill" tile that is **not** Sale or
/// Payment In — Sale Return, Delivery Challan, Estimate, Sale Order,
/// Purchase Return, Purchase Order. (Purchase, Payment Out — F4 — and
/// Expense — F5 — have their own server-backed screens.)
///
/// None of these is a debt or a payment on a customer's account, so none
/// may touch `recordUdhaar` / `recordPayment`, and no backend exists for
/// them yet. The form is real and records into the session-local
/// [RecentActivityStore] (Daybook, Bills), and it says plainly that the bill
/// is not in the khata.
class MockBillScreen extends StatefulWidget {
  const MockBillScreen({
    super.key,
    required this.billType,
    required this.activityStore,
    required this.onSaved,
    required this.onBack,
  });

  final BillType billType;
  final RecentActivityStore activityStore;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<MockBillScreen> createState() => _MockBillScreenState();
}

class _MockBillScreenState extends State<MockBillScreen> {
  final _party = TextEditingController();
  final _amount = TextEditingController();
  final _note = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _party.dispose();
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  void _save() {
    final party = _party.text.trim();
    int? amount;
    try {
      amount = parseRupeesToPaise(_amount.text.trim());
    } on MoneyError {
      amount = null;
    }
    if (party.isEmpty) {
      setState(() => _error = '${widget.billType.partyLabel} likhein');
      return;
    }
    if (amount == null || amount <= 0) {
      setState(() => _error = 'Sahi rashi likhein, jaise 500 ya 500.50');
      return;
    }
    final note = _note.text.trim();
    widget.activityStore.add(ActivityEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      kind: widget.billType.kind,
      partyName: party,
      amountPaise: amount,
      note: note.isEmpty ? null : note,
      businessDate: businessDateNowIst(),
      createdAt: DateTime.now(),
      postedToLedger: false,
    ));
    widget.onSaved();
  }

  @override
  Widget build(BuildContext context) {
    const gap = SizedBox(height: BahiSpacing.sm + 4);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
        title: Text(widget.billType.label),
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          Container(
            padding: const EdgeInsets.all(BahiSpacing.md),
            decoration: BoxDecoration(
              color: BahiColors.attention.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Text(
              'Yeh bill abhi sirf is device par, is session ke liye rehta hai — khate mein '
              'nahi jata, aur app band karne par hat jayega.',
              style: TextStyle(fontSize: 14, color: BahiColors.ink),
            ),
          ),
          const SizedBox(height: BahiSpacing.md),
          BahiLabeledField(label: widget.billType.partyLabel, controller: _party),
          gap,
          BahiLabeledField(
            label: 'Rashi (₹)',
            controller: _amount,
            hint: '0.00',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(label: 'Note', controller: _note, hint: 'Optional', maxLines: 3),
          if (_error != null) ...[
            const SizedBox(height: BahiSpacing.md),
            Text(_error!, style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16)),
          ],
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.md),
          child: BahiPill(label: 'Save', icon: Icons.check_rounded, style: BahiPillStyle.filled, expand: true, onPressed: _save),
        ),
      ),
    );
  }
}
