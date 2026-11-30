import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_preview_card.dart';
import '../widgets/ui_kit.dart';
import '../widgets/voice_fill_sheet.dart';

enum _BalanceDirection { youllGet, youllGive }

enum _Step { entry, preview }

enum _PartyType { customer, supplier }

/// What will be written, frozen at the read-back step (or, when there is
/// nothing to read back, frozen the moment it is built) so the user confirms
/// exactly the payload that is then sent — not a re-read of the controllers.
class _PendingCustomer {
  _PendingCustomer({
    required this.name,
    required this.phone,
    required this.openingBalancePaise,
    required this.idempotencyKey,
    this.isSupplier = false,
  });

  final String name;
  final String? phone;

  /// Signed: positive means the customer owes the shop ("aapko milega").
  final int openingBalancePaise;

  /// `CreateCustomerIn.idempotency_key` is required unconditionally by the
  /// server, even when `openingBalancePaise` is 0 and no transaction is
  /// posted — matching `RecordUdhaarIn`/`RecordPaymentIn` exactly rather
  /// than inventing a fourth convention.
  final String idempotencyKey;

  /// A supplier (F4, `POST /v1/suppliers`) rather than a customer.
  final bool isSupplier;

  /// Whether this attempt is still the one the user is looking at. False
  /// means they materially changed the entry, so a fresh key is owed — same
  /// reuse-vs-remint rule `RecordUdhaarScreen`/`RecordPaymentScreen` use.
  bool matches({
    required String name,
    required String? phone,
    required int openingBalancePaise,
    required bool isSupplier,
  }) =>
      this.isSupplier == isSupplier &&
      this.name == name &&
      this.phone == phone &&
      this.openingBalancePaise == openingBalancePaise;
}

/// Add Customer, laid out as the reference: a Customer / Supplier switch,
/// name and phone, an opening balance with You'll Get / You'll Give, and a
/// Speak / Save bar.
///
/// A customer is `POST /v1/customers`. **A non-zero opening balance is a
/// real financial posting** — the server writes an `OPENING` transaction and
/// an AR ledger line, and the ledger is append-only — so CLAUDE.md rule 5
/// applies in full and this screen shows a read-back step before it sends
/// anything. With a zero balance only a customer row is written, so a single
/// tap saves. See D-042 in `docs/DECISIONS.md`.
///
/// With [allowSupplier], a Customer / Supplier switch is offered; a supplier
/// is saved on the server (F4, `POST /v1/suppliers`) with the same opening-
/// balance read-back rule as a customer.
class AddCustomerScreen extends StatefulWidget {
  const AddCustomerScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onBack,
    this.allowSupplier = false,
    this.startAsSupplier = false,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSaved;
  final VoidCallback onBack;
  final bool allowSupplier;
  final bool startAsSupplier;

  @override
  State<AddCustomerScreen> createState() => _AddCustomerScreenState();
}

class _AddCustomerScreenState extends State<AddCustomerScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();

  /// Voice V2: speak the name (and number); the fields fill, the shopkeeper saves.
  Future<void> _speak() async {
    final f = await showVoiceFill(
      context,
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      form: 'CUSTOMER',
      example: 'Ramesh Kumar, 98765 43210',
    );
    if (f == null || !mounted) return;
    setState(() {
      if (f['name'] is String) _nameController.text = f['name'] as String;
      if (f['phone'] is String) _phoneController.text = f['phone'] as String;
    });
  }
  final _phoneController = TextEditingController();
  final _balanceController = TextEditingController();

  late _PartyType _type =
      (widget.startAsSupplier && widget.allowSupplier) ? _PartyType.supplier : _PartyType.customer;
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

  bool get _isSupplier => _type == _PartyType.supplier;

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
  /// mobile data, and the retry that follows must resend the same key.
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
              isSupplier: _isSupplier,
            ))
        ? existing
        : _PendingCustomer(
            name: name,
            phone: phoneOrNull,
            openingBalancePaise: signedOpeningBalancePaise,
            idempotencyKey: newIdempotencyKey(),
            isSupplier: _isSupplier,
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
      if (pending.isSupplier) {
        // "You will give" means the shop owes the supplier: that is positive
        // dues on the server, the opposite sign of a customer's balance.
        await widget.ledgerRepository.createSupplier(
          accessToken: widget.accessToken,
          name: pending.name,
          phone: pending.phone,
          openingBalancePaise: -pending.openingBalancePaise,
          idempotencyKey: pending.idempotencyKey,
        );
      } else {
        await widget.ledgerRepository.createCustomer(
          accessToken: widget.accessToken,
          name: pending.name,
          phone: pending.phone,
          openingBalancePaise: pending.openingBalancePaise,
          idempotencyKey: pending.idempotencyKey,
        );
      }
      widget.onSaved();
    } on ApiException catch (e) {
      setState(() => _errorMessage = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessage = 'Server se baat nahi ho payi. ($e)');
    } catch (e) {
      // A dropped connection, not a modelled error. Caught so Save
      // re-enables instead of the failure propagating out of this future.
      // The retry this error invites resends the same `pending` (key
      // included) and the server replays the stored result instead of
      // creating a second customer row.
      setState(() => _errorMessage = 'Network se baat nahi ho payi. Dobara Save dabayein — '
          'yahi entry phir se jayegi, do baar nahi banegi.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = _step == _Step.preview;
    final primaryLabel = preview ? 'Save' : (_showsPreviewNext ? 'Aage Dekhein' : 'Save');
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(
          icon: Icons.arrow_back_ios_new_rounded,
          busy: _submitting,
          onBack: preview ? () => setState(() => _step = _Step.entry) : widget.onBack,
        ),
        title: Text(_isSupplier ? 'Add Supplier' : 'Add Customer'),
      ),
      body: preview ? _previewStep(context) : _entryStep(context),
      bottomNavigationBar: BahiBottomActions(
        secondary: OutlinedButton(
          onPressed: preview
              ? () => setState(() => _step = _Step.entry)
              : _speak,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(preview ? Icons.edit_outlined : Icons.mic_none_rounded),
              const SizedBox(width: 8),
              Text(preview ? 'Badlein' : 'Speak'),
            ],
          ),
        ),
        primary: ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: BahiColors.brand, foregroundColor: Colors.white),
          onPressed: _submitting ? null : (preview ? () => _submit(_pending!) : _onEntryPressed),
          child: _submitting
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (primaryLabel == 'Save') ...[const Icon(Icons.check_rounded), const SizedBox(width: 8)],
                    Text(primaryLabel),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _directionButton(_BalanceDirection direction, IconData icon, String label, Color color) {
    final selected = _direction == direction;
    return Expanded(
      child: Material(
        color: selected ? color.withValues(alpha: 0.10) : BahiColors.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: selected ? color : BahiColors.cardBorder, width: selected ? 2 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => setState(() => _direction = direction),
          child: SizedBox(
            height: kMinTouchTarget,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 20, color: selected ? color : BahiColors.muted),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? color : BahiColors.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _entryStep(BuildContext context) {
    return Form(
      key: _formKey,
      child: ListView(
        children: [
          Container(
            color: BahiColors.card,
            padding: const EdgeInsets.all(BahiSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.allowSupplier) ...[
                  BahiSegmentedPills<_PartyType>(
                    options: const {_PartyType.customer: 'Customer', _PartyType.supplier: 'Supplier'},
                    selected: _type,
                    onChanged: (t) => setState(() {
                      _type = t;
                      _errorMessage = null;
                    }),
                  ),
                  const SizedBox(height: BahiSpacing.md),
                ],
                TextFormField(
                  controller: _nameController,
                  decoration: const InputDecoration(labelText: 'Naam'),
                  textCapitalization: TextCapitalization.words,
                  validator: (v) => (v == null || v.trim().isEmpty)
                      ? (_isSupplier ? 'Supplier ka naam likhein' : 'Customer ka naam likhein')
                      : null,
                ),
                const SizedBox(height: BahiSpacing.md),
                TextFormField(
                  controller: _phoneController,
                  decoration: const InputDecoration(labelText: 'Mobile number (optional)'),
                  keyboardType: TextInputType.phone,
                  maxLength: 10,
                ),
              ],
            ),
          ),
          Container(height: 10, color: BahiColors.brandTint.withValues(alpha: 0.6)),
          Container(
              color: BahiColors.card,
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextFormField(
                    controller: _balanceController,
                    decoration: const InputDecoration(
                      labelText: 'Rashi (₹)',
                      hintText: 'Opening balance (optional)',
                    ),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    validator: _validateBalance,
                  ),
                  const SizedBox(height: BahiSpacing.sm),
                  const Text(
                    'App shuru karne se pehle ka baaki paisa',
                    style: TextStyle(fontSize: 15, color: BahiColors.muted),
                  ),
                  const SizedBox(height: BahiSpacing.md),
                  Row(
                    children: [
                      _directionButton(
                        _BalanceDirection.youllGet,
                        Icons.south_west_rounded,
                        'You will get',
                        BahiColors.moneyIn,
                      ),
                      const SizedBox(width: BahiSpacing.md),
                      _directionButton(
                        _BalanceDirection.youllGive,
                        Icons.north_east_rounded,
                        'You will give',
                        BahiColors.moneyOut,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (_errorMessage != null)
            Padding(
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: Text(
                _errorMessage!,
                style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
              ),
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

    return ListView(
      padding: const EdgeInsets.all(BahiSpacing.md),
      children: [
        BahiPreviewCard(
          lines: [
            Text(
              '${pending.name} naye ${pending.isSupplier ? 'supplier' : 'customer'} ke roop mein add honge.',
              style: const TextStyle(fontSize: 18),
            ),
            if (pending.phone != null)
              Text(
                'Mobile: ${pending.phone}',
                style: const TextStyle(fontSize: 16, color: BahiColors.muted),
              ),
            Text(
              'Opening balance: ₹${formatPaiseAsRupees(balance.abs())}$directionLabel',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: balance > 0 ? BahiColors.moneyIn : BahiColors.moneyOut,
              ),
            ),
          ],
          footnote: 'Opening balance khate mein pakki entry ban jayegi — baad mein '
              'badla nahi ja sakta, sirf nayi entry se sudhara ja sakta hai.',
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: BahiSpacing.md),
          Text(
            _errorMessage!,
            style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
          ),
        ],
      ],
    );
  }
}
