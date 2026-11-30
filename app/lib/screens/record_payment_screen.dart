import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

enum _Step { entry, preview }

enum _Method { cash, digital }

/// One frozen write attempt: the exact payload that will be sent, plus the
/// idempotency key that identifies it. See `_PendingUdhaar` in
/// `record_udhaar_screen.dart` — same contract, with `method` added because
/// the server hashes that into `content_hash` too.
class _PendingPayment {
  _PendingPayment({
    required this.customerId,
    required this.amountPaise,
    required this.method,
    required this.note,
    required this.occurredAt,
    required this.businessDate,
    required this.idempotencyKey,
  });

  final String customerId;
  final int amountPaise;

  /// Already the wire value, "CASH" or "DIGITAL".
  final String method;
  final String? note;
  final DateTime occurredAt;
  final String businessDate;
  final String idempotencyKey;

  /// Whether this attempt is still the one the user is looking at. False
  /// means they materially changed the entry, so a fresh key is owed.
  bool matches({
    required String customerId,
    required int amountPaise,
    required String method,
    required String? note,
  }) =>
      this.customerId == customerId &&
      this.amountPaise == amountPaise &&
      this.method == method &&
      this.note == note;
}

/// Records a payment received (`POST /v1/customers/{id}/payments`) for one
/// customer. Same read-back-before-save shape as [RecordUdhaarScreen] —
/// see that screen's doc comment for why there is no Save button until the
/// preview step, and for why the idempotency key is frozen into a
/// [_PendingPayment] at preview time and reused on every retry rather than
/// re-minted per request.
class RecordPaymentScreen extends StatefulWidget {
  const RecordPaymentScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.customerId,
    required this.customerName,
    required this.currentBalancePaise,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final String customerId;
  final String customerName;

  /// See [RecordUdhaarScreen.currentBalancePaise] — same preview-only caveat.
  final int currentBalancePaise;

  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<RecordPaymentScreen> createState() => _RecordPaymentScreenState();
}

class _RecordPaymentScreenState extends State<RecordPaymentScreen> {
  final _amountController = TextEditingController();
  final _noteController = TextEditingController();

  _Step _step = _Step.entry;
  _Method _method = _Method.cash;

  /// The frozen attempt for the preview step. Non-null exactly while
  /// [_step] is [_Step.preview].
  _PendingPayment? _pending;

  bool _submitting = false;
  String? _errorMessageHi;
  String? _errorMessageEn;

  @override
  void dispose() {
    _amountController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  void _goToPreview() {
    final text = _amountController.text.trim();
    int paise;
    try {
      paise = parseRupeesToPaise(text);
    } on MoneyError {
      setState(() {
        _errorMessageHi = 'Sahi rashi likhein, jaise 500 ya 500.50';
        _errorMessageEn = null;
      });
      return;
    }
    if (paise <= 0) {
      setState(() {
        _errorMessageHi = 'Rashi 0 se zyada honi chahiye';
        _errorMessageEn = null;
      });
      return;
    }

    final noteText = _noteController.text.trim();
    final note = noteText.isEmpty ? null : noteText;
    final method = _method == _Method.cash ? 'CASH' : 'DIGITAL';
    final existing = _pending;

    // Reuse the attempt — key, clock reading and all — when nothing
    // material changed. Re-minting would reopen the duplicate-charge hole:
    // an earlier attempt may have committed server-side with its response
    // lost on the way back.
    final pending =
        (existing != null &&
            existing.matches(
              customerId: widget.customerId,
              amountPaise: paise,
              method: method,
              note: note,
            ))
        ? existing
        : _PendingPayment(
            customerId: widget.customerId,
            amountPaise: paise,
            method: method,
            note: note,
            occurredAt: DateTime.now(),
            businessDate: businessDateNowIst(),
            idempotencyKey: newIdempotencyKey(),
          );

    setState(() {
      _pending = pending;
      _errorMessageHi = null;
      _errorMessageEn = null;
      _step = _Step.preview;
    });
  }

  Future<void> _save() async {
    final pending = _pending!;
    setState(() {
      _submitting = true;
      _errorMessageHi = null;
      _errorMessageEn = null;
    });
    try {
      await widget.ledgerRepository.recordPayment(
        accessToken: widget.accessToken,
        customerId: pending.customerId,
        amountPaise: pending.amountPaise,
        method: pending.method,
        note: pending.note,
        occurredAt: pending.occurredAt,
        businessDate: pending.businessDate,
        idempotencyKey: pending.idempotencyKey,
      );
      widget.onSaved();
    } on ApiException catch (e) {
      setState(() {
        _errorMessageHi = e.code == 'IDEMPOTENCY_CONFLICT'
            ? 'Yeh entry pehle se alag jaankari ke saath save hai. Dobara koshish karein.'
            : e.messageHi;
        _errorMessageEn = e.messageEn;
      });
    } on PendingMoneyWriteRecovered<RecordTxnResult> {
      widget.onSaved();
    } on PendingMoneyWriteBlocked catch (e) {
      setState(() => _errorMessageHi = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessageHi = 'Server se baat nahi ho payi. ($e)');
    } catch (e) {
      // See [RecordUdhaarScreen]'s `_save` — a dropped connection is the
      // case the frozen idempotency key exists for, so it has to re-enable
      // Save rather than propagate.
      setState(() {
        _errorMessageHi =
            'Network se baat nahi ho payi. Dobara Save dabayein — '
            'yahi entry phir se jayegi, do baar nahi likhegi.';
        _errorMessageEn = '$e';
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(
          busy: _submitting,
          onBack: _step == _Step.preview
              ? () => setState(() => _step = _Step.entry)
              : widget.onBack,
        ),
        title: const Text('Payment Likhein'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _step == _Step.entry ? _entryStep() : _previewStep(),
        ),
      ),
    );
  }

  List<Widget> _entryStep() {
    return [
      Text(
        '${widget.customerName} se payment',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _amountController,
        decoration: const InputDecoration(labelText: 'Rashi (₹)'),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        autofocus: true,
      ),
      const SizedBox(height: BahiSpacing.md),
      SegmentedButton<_Method>(
        segments: const [
          ButtonSegment(value: _Method.cash, label: Text('Cash')),
          ButtonSegment(value: _Method.digital, label: Text('Digital')),
        ],
        selected: {_method},
        onSelectionChanged: (selection) =>
            setState(() => _method = selection.first),
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _noteController,
        decoration: const InputDecoration(labelText: 'Note (optional)'),
      ),
      if (_errorMessageHi != null) ..._errorView(),
      const SizedBox(height: BahiSpacing.lg),
      ElevatedButton(
        onPressed: _goToPreview,
        child: const Text('Aage Dekhein'),
      ),
    ];
  }

  List<Widget> _previewStep() {
    final pending = _pending!;
    final amount = pending.amountPaise;
    final note = pending.note ?? '';
    final newBalance = widget.currentBalancePaise - amount;
    final newBalanceLabel = newBalance == 0
        ? ''
        : (newBalance > 0 ? ' (aapko milega)' : ' (aapko dena hoga)');
    final methodLabel = pending.method == 'CASH' ? 'Cash' : 'Digital';

    return [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Yeh save hoga',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: BahiSpacing.sm),
              Text(
                '₹${formatPaiseAsRupees(amount)} ($methodLabel) payment '
                '${widget.customerName} se mila, record hoga.',
                style: const TextStyle(fontSize: 18),
              ),
              if (note.isNotEmpty) ...[
                const SizedBox(height: BahiSpacing.sm),
                Text(
                  'Note: $note',
                  style: const TextStyle(fontSize: 16, color: Colors.black54),
                ),
              ],
              const SizedBox(height: BahiSpacing.sm),
              Text(
                'Naya balance: ₹${formatPaiseAsRupees(newBalance.abs())}$newBalanceLabel',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
      if (_errorMessageHi != null) ..._errorView(),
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
    ];
  }

  List<Widget> _errorView() => [
    const SizedBox(height: BahiSpacing.md),
    Text(
      _errorMessageHi!,
      style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
    ),
    if (_errorMessageEn != null) ...[
      const SizedBox(height: BahiSpacing.xs),
      Text(
        _errorMessageEn!,
        style: const TextStyle(color: Colors.black54, fontSize: 13),
      ),
    ],
  ];
}
