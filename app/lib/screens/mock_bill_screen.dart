import 'package:material_ui/material_ui.dart';

import '../core/business_date.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';

/// A generic form for every "Create New Bill" tile that is **not** Sale or
/// Payment In. Those two touch the real backend ledger
/// (`new_sale_screen.dart`, the existing `RecordPaymentScreen`); everything
/// else here — Sale Order, Sale Return, Purchase, Purchase Order, Purchase
/// Return, Quotation, Payment Out, Expense, Delivery Challan — is not a real
/// debt or a real cash movement against a customer's account, so it is
/// deliberately never wired to `recordUdhaar`/`recordPayment`. It is, rather
/// than a dead placeholder, a fully working form that records into the
/// session-local [RecentActivityStore] for Daybook/Sale Report to show,
/// matching the owner's choice to make every tile interactive in this phase.
class MockBillScreen extends StatefulWidget {
  const MockBillScreen({
    super.key,
    required this.kind,
    required this.title,
    required this.partyLabel,
    required this.activityStore,
    required this.onSaved,
    required this.onBack,
  });

  final String kind;
  final String title;
  final String partyLabel;
  final RecentActivityStore activityStore;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<MockBillScreen> createState() => _MockBillScreenState();
}

class _MockBillScreenState extends State<MockBillScreen> {
  final _formKey = GlobalKey<FormState>();
  final _partyController = TextEditingController();
  final _amountController = TextEditingController();
  final _noteController = TextEditingController();
  bool _submitting = false;

  @override
  void dispose() {
    _partyController.dispose();
    _amountController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _submitting = true);

    final amountPaise = parseRupeesToPaise(_amountController.text.trim());
    final note = _noteController.text.trim();

    // Not a real network call — this bill type has no backend. A tiny,
    // honest delay stands in for "saving" so the button's spinner means
    // something rather than flashing instantly.
    await Future<void>.delayed(const Duration(milliseconds: 300));

    widget.activityStore.add(ActivityEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      kind: widget.kind,
      partyName: _partyController.text.trim(),
      amountPaise: amountPaise,
      note: note.isEmpty ? null : note,
      businessDate: businessDateNowIst(),
      createdAt: DateTime.now(),
      postedToLedger: false,
    ));

    if (mounted) {
      setState(() => _submitting = false);
      widget.onSaved();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(title: widget.title, onBack: widget.onBack),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _partyController,
                decoration: InputDecoration(labelText: widget.partyLabel),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? '${widget.partyLabel} likhein' : null,
              ),
              const SizedBox(height: BahiSpacing.md),
              TextFormField(
                controller: _amountController,
                decoration: const InputDecoration(labelText: 'Rashi (₹)'),
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                validator: (v) {
                  final text = (v ?? '').trim();
                  if (text.isEmpty) return 'Rashi likhein';
                  try {
                    final paise = parseRupeesToPaise(text);
                    if (paise <= 0) return 'Rashi 0 se zyada honi chahiye';
                  } on MoneyError {
                    return 'Sahi rashi likhein, jaise 500 ya 500.50';
                  }
                  return null;
                },
              ),
              const SizedBox(height: BahiSpacing.md),
              TextFormField(
                controller: _noteController,
                decoration: const InputDecoration(labelText: 'Note (optional)'),
              ),
              const SizedBox(height: BahiSpacing.md),
              Text(
                'Yeh bill type abhi sirf is session mein dikhega — real khate '
                'mein nahi jayega.',
                style: const TextStyle(fontSize: 13, color: Colors.black54),
              ),
              const SizedBox(height: BahiSpacing.lg),
              ElevatedButton(
                onPressed: _submitting ? null : _save,
                child: _submitting
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Save'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
