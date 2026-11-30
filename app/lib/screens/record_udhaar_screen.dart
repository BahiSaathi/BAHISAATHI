import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

enum _Step { entry, preview }

/// One frozen write attempt: the exact payload that will be sent, plus the
/// idempotency key that identifies it.
///
/// Every field here is hashed by the server into the envelope's
/// `content_hash` (`backend/src/bahisaathi/ledger/service.py`), so a retry
/// must resend all of them unchanged along with [idempotencyKey] — a retry
/// that re-read the clock would be a 409 `IDEMPOTENCY_CONFLICT` instead of
/// the idempotent replay that protects the customer from being charged
/// twice.
class _PendingUdhaar {
  _PendingUdhaar({
    required this.customerId,
    required this.amountPaise,
    required this.note,
    required this.occurredAt,
    required this.businessDate,
    required this.idempotencyKey,
  });

  final String customerId;
  final int amountPaise;
  final String? note;
  final DateTime occurredAt;
  final String businessDate;
  final String idempotencyKey;

  /// Whether this attempt is still the one the user is looking at. False
  /// means they materially changed the entry, so a fresh key is owed.
  bool matches({
    required String customerId,
    required int amountPaise,
    required String? note,
  }) =>
      this.customerId == customerId &&
      this.amountPaise == amountPaise &&
      this.note == note;
}

/// Records udhaar (`POST /v1/customers/{id}/udhaar`) for one customer.
///
/// CLAUDE.md rule 5 ("nothing is saved without read-back") is the whole
/// shape of this screen: there is no Save button at all on [_Step.entry] —
/// only after the amount is validated and the preview step is shown does a
/// Save button exist, and tapping it disables the button immediately and
/// shows a spinner until the request resolves.
///
/// Duplicate-submission safety is the other half. The disabled Save button
/// only covers a double-tap while one request is in flight. The dangerous
/// case is the request that *committed* on the server but whose response was
/// lost — the user sees an error, Save re-enables, and they tap again. So
/// the whole payload, idempotency key included, is frozen into a
/// [_PendingUdhaar] when the preview step is reached and reused verbatim on
/// every retry; a new key is minted only when the user goes back and
/// materially changes the entry.
class RecordUdhaarScreen extends StatefulWidget {
  const RecordUdhaarScreen({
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

  /// The customer's balance as of when this screen was opened — used only
  /// to compute the read-back preview's predicted new balance. The actual
  /// new balance saved and returned by the server may differ if another
  /// write happened in between; this is a preview, not a guarantee.
  final int currentBalancePaise;

  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<RecordUdhaarScreen> createState() => _RecordUdhaarScreenState();
}

class _RecordUdhaarScreenState extends State<RecordUdhaarScreen> {
  final _amountController = TextEditingController();
  final _noteController = TextEditingController();

  _Step _step = _Step.entry;

  /// The frozen attempt for the preview step. Non-null exactly while
  /// [_step] is [_Step.preview].
  _PendingUdhaar? _pending;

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
    final existing = _pending;

    // Reuse the attempt — key, clock reading and all — when the user came
    // back to the entry step and returned without materially changing
    // anything. Re-minting here would reopen exactly the duplicate-charge
    // hole this state exists to close, because an earlier attempt may have
    // committed on the server without the response ever arriving.
    final pending =
        (existing != null &&
            existing.matches(
              customerId: widget.customerId,
              amountPaise: paise,
              note: note,
            ))
        ? existing
        : _PendingUdhaar(
            customerId: widget.customerId,
            amountPaise: paise,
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
      await widget.ledgerRepository.recordUdhaar(
        accessToken: widget.accessToken,
        customerId: pending.customerId,
        amountPaise: pending.amountPaise,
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
      // A transport-level failure — a timeout or a dropped connection on
      // patchy mobile data — is the exact case the frozen idempotency key
      // exists for: the write may already have committed server-side with
      // only the reply lost. Caught here (rather than left to propagate)
      // so that Save re-enables and the retry resends the *same* key and
      // payload, which the server replays instead of recording a second
      // transaction.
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
        title: const Text('Udhaar Likhein'),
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
        '${widget.customerName} ke liye udhaar',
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
    final newBalance = widget.currentBalancePaise + amount;
    final newBalanceLabel = newBalance == 0
        ? ''
        : (newBalance > 0 ? ' (aapko milega)' : ' (aapko dena hoga)');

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
                '₹${formatPaiseAsRupees(amount)} udhaar ${widget.customerName} ke liye jama hoga.',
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
