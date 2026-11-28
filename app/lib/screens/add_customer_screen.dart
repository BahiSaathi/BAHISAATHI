import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';

enum _BalanceDirection { youllGet, youllGive }

enum _Step { entry, preview }

/// What will be written, frozen at the read-back step (or, when there is
/// nothing to read back, frozen the moment it is built) so the user confirms
/// exactly the payload that is then sent — not a re-read of the controllers.
class _PendingCustomer {
  _PendingCustomer({
    required this.name,
    required this.phone,
    required this.openingBalancePaise,
    required this.idempotencyKey,
  });

  final String name;
  final String? phone;

  /// Signed: positive means the customer owes the shop ("aapko milega").
  final int openingBalancePaise;

  /// `CreateCustomerIn.idempotency_key` is required unconditionally by the
  /// server, even when `openingBalancePaise` is 0 and no transaction is
  /// posted — matching `RecordUdhaarIn`/`RecordPaymentIn` exactly rather
  /// than inventing a fourth convention. A retry of a zero-balance create is
  /// a data-quality concern rather than a money-safety one (no txn to
  /// replay), but the field still has to be sent either way.
  final String idempotencyKey;

  /// Whether this attempt is still the one the user is looking at. False
  /// means they materially changed the entry, so a fresh key is owed — same
  /// reuse-vs-remint rule `RecordUdhaarScreen`/`RecordPaymentScreen` already
  /// use.
  bool matches({
    required String name,
    required String? phone,
    required int openingBalancePaise,
  }) =>
      this.name == name &&
      this.phone == phone &&
      this.openingBalancePaise == openingBalancePaise;
}

/// `POST /v1/customers`. Name is required; phone and opening balance are
/// optional. The opening balance's sign is decided by the "You will get" /
/// "You will give" toggle, not typed by the user — this screen is the only
/// place that decides whether the entered rupee amount becomes positive or
/// negative `opening_balance_paise`.
///
/// **A non-zero opening balance is a real financial posting**: the server
/// writes an `OPENING` transaction and an AR ledger line for it
/// (`ledger/service.py`, `create_customer`), and the ledger is append-only,
/// so it cannot later be edited away. CLAUDE.md rule 5 therefore applies in
/// full, and this screen shows the same read-back-then-confirm step the
/// udhaar and payment screens use before it sends anything. When the opening
/// balance is zero no transaction is written at all — only a customer row —
/// so a single-tap Save is correct there and the preview step is skipped.
/// See D-042 in `docs/DECISIONS.md`.
class AddCustomerScreen extends StatefulWidget {
  const AddCustomerScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<AddCustomerScreen> createState() => _AddCustomerScreenState();
}

class _AddCustomerScreenState extends State<AddCustomerScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _balanceController = TextEditingController();

  _BalanceDirection _direction = _BalanceDirection.youllGet;
  _Step _step = _Step.entry;

  /// Non-null exactly while [_step] is [_Step.preview].
  _PendingCustomer? _pending;

  bool _submitting = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    // The primary button's label has to say truthfully what the next tap
    // does — "Aage Dekhein" when a financial posting is about to be read
    // back, "Save" when there is nothing to read back.
    _balanceController.addListener(_onBalanceChanged);
  }

  @override
  void dispose() {
    _balanceController.removeListener(_onBalanceChanged);
    _nameController.dispose();
    _phoneController.dispose();
    _balanceController.dispose();
    super.dispose();
  }

  void _onBalanceChanged() {
    final hasBalance = _parsedBalanceMagnitudePaise() != 0;
    if (hasBalance != _showsPreviewNext) {
      setState(() => _showsPreviewNext = hasBalance);
    }
  }

  /// Whether the entry step's button leads to the read-back rather than
  /// straight to a write. Mirrors `_parsedBalanceMagnitudePaise() != 0`,
  /// cached only so `build` does not re-parse on every frame.
  bool _showsPreviewNext = false;

  /// The magnitude in integer paise of whatever is currently typed, or 0 for
  /// an empty or unparseable field. Never a double (CLAUDE.md rule 2).
  int _parsedBalanceMagnitudePaise() {
    final text = _balanceController.text.trim();
    if (text.isEmpty) return 0;
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return 0;
    }
  }

  String? _validateBalance(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return null; // optional, defaults to 0
    int paise;
    try {
      paise = parseRupeesToPaise(text);
    } on MoneyError {
      return 'Sahi rashi likhein, jaise 500 ya 500.50';
    }
    if (paise < 0) return 'Rashi 0 ya usse zyada likhein';
    return null;
  }

  /// The entry step's button. Validates, then either goes to the read-back
  /// step (non-zero opening balance: a real `OPENING` posting is about to be
  /// written) or saves straight away (zero: a customer row only).
  ///
  /// Either way, the idempotency key is minted (or reused) here, the moment
  /// `_PendingCustomer` is built — not only on the non-zero path — because a
  /// zero-balance create can still have its *response* lost on patchy
  /// mobile data, and the retry that follows must resend the same key, same
  /// as the money-writing screens.
  Future<void> _onEntryPressed() async {
    if (!_formKey.currentState!.validate()) return;

    final name = _nameController.text.trim();
    final phone = _phoneController.text.trim();
    final phoneOrNull = phone.isEmpty ? null : phone;
    final magnitudePaise = _parsedBalanceMagnitudePaise();
    final signedOpeningBalancePaise =
        _direction == _BalanceDirection.youllGet ? magnitudePaise : -magnitudePaise;

    final existing = _pending;
    final pending = (existing != null &&
            existing.matches(
              name: name,
              phone: phoneOrNull,
              openingBalancePaise: signedOpeningBalancePaise,
            ))
        ? existing
        : _PendingCustomer(
            name: name,
            phone: phoneOrNull,
            openingBalancePaise: signedOpeningBalancePaise,
            idempotencyKey: newIdempotencyKey(),
          );

    setState(() {
      _pending = pending;
      _errorMessage = null;
    });

    if (signedOpeningBalancePaise == 0) {
      await _submit(pending);
      return;
    }
    setState(() => _step = _Step.preview);
  }

  Future<void> _submit(_PendingCustomer pending) async {
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });
    try {
      await widget.ledgerRepository.createCustomer(
        accessToken: widget.accessToken,
        name: pending.name,
        phone: pending.phone,
        openingBalancePaise: pending.openingBalancePaise,
        idempotencyKey: pending.idempotencyKey,
      );
      widget.onSaved();
    } on ApiException catch (e) {
      setState(() => _errorMessage = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessage = 'Server se baat nahi ho payi. ($e)');
    } catch (e) {
      // A dropped connection, not a modelled error. Caught so Save
      // re-enables instead of the failure propagating out of this future.
      // `POST /v1/customers` now carries an idempotency key like the
      // udhaar/payment writes do, so the retry this error invites resends
      // the same `pending` (key included) and the server replays the
      // stored result instead of creating a second customer row.
      setState(() => _errorMessage = 'Network se baat nahi ho payi. Dobara Save dabayein — '
          'yahi entry phir se jayegi, do baar nahi banegi.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: _step == _Step.preview
              ? () => setState(() => _step = _Step.entry)
              : widget.onBack,
        ),
        title: const Text('Naya Customer'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: _step == _Step.entry ? _entryStep(context) : _previewStep(context),
      ),
    );
  }

  Widget _entryStep(BuildContext context) {
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: _nameController,
            decoration: const InputDecoration(labelText: 'Naam'),
            textCapitalization: TextCapitalization.words,
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? 'Customer ka naam likhein' : null,
          ),
          const SizedBox(height: BahiSpacing.md),
          TextFormField(
            controller: _phoneController,
            decoration: const InputDecoration(labelText: 'Mobile number (optional)'),
            keyboardType: TextInputType.phone,
            maxLength: 10,
          ),
          const SizedBox(height: BahiSpacing.md),
          Text('Opening Balance (optional)', style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: BahiSpacing.sm),
          SegmentedButton<_BalanceDirection>(
            segments: const [
              ButtonSegment(
                value: _BalanceDirection.youllGet,
                label: Text('You will get'),
              ),
              ButtonSegment(
                value: _BalanceDirection.youllGive,
                label: Text('You will give'),
              ),
            ],
            selected: {_direction},
            onSelectionChanged: (selection) =>
                setState(() => _direction = selection.first),
          ),
          const SizedBox(height: BahiSpacing.md),
          TextFormField(
            controller: _balanceController,
            decoration: const InputDecoration(labelText: 'Rashi (₹)'),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            validator: _validateBalance,
          ),
          if (_errorMessage != null) ...[
            const SizedBox(height: BahiSpacing.md),
            Text(
              _errorMessage!,
              style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
            ),
          ],
          const SizedBox(height: BahiSpacing.lg),
          ElevatedButton(
            onPressed: _submitting ? null : _onEntryPressed,
            child: _submitting
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                // "Aage Dekhein" whenever the next tap leads to the
                // read-back instead of to a write, so the label never
                // promises a save that isn't about to happen.
                : Text(_showsPreviewNext ? 'Aage Dekhein' : 'Save'),
          ),
        ],
      ),
    );
  }

  /// The read-back. Reached only when a non-zero opening balance is about to
  /// post an `OPENING` transaction, and showing exactly the frozen payload
  /// that [_submit] will then send.
  Widget _previewStep(BuildContext context) {
    final pending = _pending!;
    final balance = pending.openingBalancePaise;
    final directionLabel = balance > 0 ? ' (aapko milega)' : ' (aapko dena hoga)';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(BahiSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Yeh save hoga', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: BahiSpacing.sm),
                Text(
                  '${pending.name} naye customer ke roop mein add honge.',
                  style: const TextStyle(fontSize: 18),
                ),
                if (pending.phone != null) ...[
                  const SizedBox(height: BahiSpacing.sm),
                  Text(
                    'Mobile: ${pending.phone}',
                    style: const TextStyle(fontSize: 16, color: Colors.black54),
                  ),
                ],
                const SizedBox(height: BahiSpacing.sm),
                Text(
                  'Opening balance: ₹${formatPaiseAsRupees(balance.abs())}$directionLabel',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: BahiSpacing.sm),
                Text(
                  'Opening balance khate mein pakki entry ban jayegi — baad mein '
                  'badla nahi ja sakta, sirf nayi entry se sudhara ja sakta hai.',
                  style: const TextStyle(fontSize: 14, color: Colors.black54),
                ),
              ],
            ),
          ),
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: BahiSpacing.md),
          Text(
            _errorMessage!,
            style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
          ),
        ],
        const SizedBox(height: BahiSpacing.lg),
        ElevatedButton(
          onPressed: _submitting ? null : () => _submit(pending),
          child: _submitting
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}
