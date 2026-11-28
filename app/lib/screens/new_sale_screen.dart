import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';
import '../widgets/bahi_error_block.dart';
import '../widgets/bahi_preview_card.dart';
import '../widgets/bahi_spinner_button.dart';
import 'add_customer_screen.dart';
import 'customer_list_screen.dart';

enum _Step { entry, preview }

enum _Method { cash, digital }

class _LineItem {
  _LineItem({String? description, int qty = 1, int ratePaise = 0})
      : descriptionController = TextEditingController(text: description),
        qtyController = TextEditingController(text: qty.toString()),
        rateController =
            TextEditingController(text: ratePaise == 0 ? '' : formatPaiseAsRupees(ratePaise));

  final TextEditingController descriptionController;
  final TextEditingController qtyController;
  final TextEditingController rateController;

  String get description => descriptionController.text.trim();

  int get qty {
    final parsed = int.tryParse(qtyController.text.trim());
    return (parsed == null || parsed < 0) ? 0 : parsed;
  }

  int get ratePaise {
    final text = rateController.text.trim();
    if (text.isEmpty) return 0;
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return 0;
    }
  }

  int get lineTotalPaise => qty * ratePaise;

  bool get isValid => description.isNotEmpty && qty > 0;

  void dispose() {
    descriptionController.dispose();
    qtyController.dispose();
    rateController.dispose();
  }
}

/// One frozen New Sale attempt. Unlike the single-call writes elsewhere,
/// this freezes **two** idempotency keys — the Save button here can post up
/// to two real transactions (the sale, then the payment received against
/// it) — so a retry after a lost response must resend only whichever call
/// never confirmed, each with its own stable key.
class _PendingSale {
  _PendingSale({
    required this.customerId,
    required this.customerName,
    required this.lineSummaries,
    required this.totalPaise,
    required this.receivedPaise,
    required this.method,
    required this.note,
    required this.occurredAt,
    required this.businessDate,
    required this.udhaarIdempotencyKey,
    required this.paymentIdempotencyKey,
  });

  final String customerId;
  final String customerName;
  final List<String> lineSummaries;
  final int totalPaise;
  final int receivedPaise;
  final String method;
  final String? note;
  final DateTime occurredAt;
  final String businessDate;
  final String udhaarIdempotencyKey;
  final String paymentIdempotencyKey;

  int get balanceDuePaise => totalPaise - receivedPaise;

  bool matches({
    required String customerId,
    required List<String> lineSummaries,
    required int totalPaise,
    required int receivedPaise,
    required String method,
    required String? note,
  }) =>
      this.customerId == customerId &&
      this.lineSummaries.length == lineSummaries.length &&
      this.lineSummaries.asMap().entries.every((e) => lineSummaries[e.key] == e.value) &&
      this.totalPaise == totalPaise &&
      this.receivedPaise == receivedPaise &&
      this.method == method &&
      this.note == note;
}

/// The "New Sale" multi-item bill form, matching the reference app's manual
/// entry screen. No Items/product backend exists, so each line is a
/// free-text description + integer qty + rate — the same convention the
/// ledger's own `note` field already uses server-side.
///
/// Save composes two of the app's existing real money primitives rather
/// than inventing a new backend call: it always posts the sale
/// (`recordUdhaar(total)`), then — only if something was received — posts
/// the payment too (`recordPayment(received)`). A fully-paid cash sale nets
/// to a zero balance change, but both ledger sides are genuinely written, so
/// the customer's ledger and the balance-due shown here always agree.
class NewSaleScreen extends StatefulWidget {
  const NewSaleScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.activityStore,
    required this.onSaved,
    required this.onBack,
    this.voiceFallbackNote = false,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final RecentActivityStore activityStore;

  /// Called after both real writes (the sale, and the payment if any was
  /// received) have confirmed — carries what was just saved so the caller
  /// can show the invoice preview without re-fetching it.
  final void Function(String customerName, List<String> lineSummaries, int totalPaise) onSaved;
  final VoidCallback onBack;

  /// True when reached via the voice-recording screen's "Done" — there is
  /// no real transcription, so this shows an honest note that the fields
  /// below are empty and need typing, rather than silently looking like a
  /// bill that failed to fill in.
  final bool voiceFallbackNote;

  @override
  State<NewSaleScreen> createState() => _NewSaleScreenState();
}

class _NewSaleScreenState extends State<NewSaleScreen> {
  String? _customerId;
  String? _customerName;

  final List<_LineItem> _lines = [_LineItem()];
  final _discountController = TextEditingController();
  final _chargeController = TextEditingController();
  final _receivedController = TextEditingController();
  final _noteController = TextEditingController();

  _Method _method = _Method.cash;
  _Step _step = _Step.entry;
  _PendingSale? _pending;
  bool _udhaarPosted = false;
  bool _paymentPosted = false;

  bool _submitting = false;
  String? _errorMessageHi;
  String? _errorMessageEn;

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _discountController.dispose();
    _chargeController.dispose();
    _receivedController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  int get _lineTotalPaise => _lines.fold(0, (sum, l) => sum + l.lineTotalPaise);

  int _parsedAmount(TextEditingController controller) {
    final text = controller.text.trim();
    if (text.isEmpty) return 0;
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return 0;
    }
  }

  int get _totalPaise {
    final raw = _lineTotalPaise - _parsedAmount(_discountController) + _parsedAmount(_chargeController);
    return raw < 0 ? 0 : raw;
  }

  Future<void> _pickParty() async {
    final selected = await Navigator.of(context).push<CustomerSummary>(
      MaterialPageRoute(
        builder: (_) => CustomerListScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          title: 'Party chunein',
          onSelectCustomer: (customer) => Navigator.pop(context, customer),
          onAddCustomer: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => AddCustomerScreen(
                ledgerRepository: widget.ledgerRepository,
                accessToken: widget.accessToken,
                onSaved: () => Navigator.pop(context),
                onBack: () => Navigator.pop(context),
              ),
            ),
          ),
          onBack: () => Navigator.pop(context),
        ),
      ),
    );
    if (selected != null) {
      setState(() {
        _customerId = selected.id;
        _customerName = selected.name;
      });
    }
  }

  void _addLine() => setState(() => _lines.add(_LineItem()));

  void _removeLine(int index) {
    setState(() {
      _lines[index].dispose();
      _lines.removeAt(index);
    });
  }

  void _goToPreview() {
    final customerId = _customerId;
    final customerName = _customerName;
    if (customerId == null || customerName == null) {
      setState(() {
        _errorMessageHi = 'Party chunein';
        _errorMessageEn = null;
      });
      return;
    }
    final validLines = _lines.where((l) => l.isValid).toList();
    if (validLines.isEmpty) {
      setState(() {
        _errorMessageHi = 'Kam se kam ek item likhein (naam aur quantity)';
        _errorMessageEn = null;
      });
      return;
    }
    final total = _totalPaise;
    final received = _parsedAmount(_receivedController);
    if (received > total) {
      setState(() {
        _errorMessageHi = 'Received rashi total se zyada nahi ho sakti';
        _errorMessageEn = null;
      });
      return;
    }

    final lineSummaries = [for (final l in validLines) '${l.qty}x ${l.description}'];
    final method = _method == _Method.cash ? 'CASH' : 'DIGITAL';
    final noteText = _noteController.text.trim();
    final note = noteText.isEmpty ? null : noteText;

    final existing = _pending;
    final reused = existing != null &&
        existing.matches(
          customerId: customerId,
          lineSummaries: lineSummaries,
          totalPaise: total,
          receivedPaise: received,
          method: method,
          note: note,
        );

    final pending = reused
        ? existing
        : _PendingSale(
            customerId: customerId,
            customerName: customerName,
            lineSummaries: lineSummaries,
            totalPaise: total,
            receivedPaise: received,
            method: method,
            note: note,
            occurredAt: DateTime.now(),
            businessDate: businessDateNowIst(),
            udhaarIdempotencyKey: newIdempotencyKey(),
            paymentIdempotencyKey: newIdempotencyKey(),
          );

    setState(() {
      _pending = pending;
      if (!reused) {
        _udhaarPosted = false;
        _paymentPosted = false;
      }
      _errorMessageHi = null;
      _errorMessageEn = null;
      _step = _Step.preview;
    });
  }

  Future<void> _save() async {
    final pending = _pending!;
    final itemsNote = pending.lineSummaries.join(', ');
    final note = pending.note != null ? '$itemsNote — ${pending.note}' : itemsNote;

    setState(() {
      _submitting = true;
      _errorMessageHi = null;
      _errorMessageEn = null;
    });
    try {
      if (!_udhaarPosted) {
        await widget.ledgerRepository.recordUdhaar(
          accessToken: widget.accessToken,
          customerId: pending.customerId,
          amountPaise: pending.totalPaise,
          note: note,
          occurredAt: pending.occurredAt,
          businessDate: pending.businessDate,
          idempotencyKey: pending.udhaarIdempotencyKey,
        );
        if (mounted) setState(() => _udhaarPosted = true);
      }
      if (pending.receivedPaise > 0 && !_paymentPosted) {
        await widget.ledgerRepository.recordPayment(
          accessToken: widget.accessToken,
          customerId: pending.customerId,
          amountPaise: pending.receivedPaise,
          method: pending.method,
          note: note,
          occurredAt: pending.occurredAt,
          businessDate: pending.businessDate,
          idempotencyKey: pending.paymentIdempotencyKey,
        );
        if (mounted) setState(() => _paymentPosted = true);
      }

      widget.activityStore.add(ActivityEntry(
        id: pending.udhaarIdempotencyKey,
        kind: 'SALE',
        partyName: pending.customerName,
        amountPaise: pending.totalPaise,
        note: note,
        businessDate: pending.businessDate,
        createdAt: pending.occurredAt,
        postedToLedger: true,
      ));
      widget.onSaved(pending.customerName, pending.lineSummaries, pending.totalPaise);
    } on ApiException catch (e) {
      setState(() {
        _errorMessageHi = e.code == 'IDEMPOTENCY_CONFLICT'
            ? 'Yeh entry pehle se alag jaankari ke saath save hai. Dobara koshish karein.'
            : e.messageHi;
        _errorMessageEn = e.messageEn;
      });
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessageHi = 'Server se baat nahi ho payi. ($e)');
    } catch (e) {
      setState(() {
        _errorMessageHi = 'Network se baat nahi ho payi. Dobara Save dabayein — '
            'jo part save ho gaya hai woh dobara nahi jayega.';
        _errorMessageEn = '$e';
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(
        title: 'New Sale',
        onBack: _step == _Step.preview ? () => setState(() => _step = _Step.entry) : widget.onBack,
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
      if (widget.voiceFallbackNote)
        Padding(
          padding: const EdgeInsets.only(bottom: BahiSpacing.md),
          child: Container(
            padding: const EdgeInsets.all(BahiSpacing.md),
            decoration: BoxDecoration(
              color: BahiColors.attention.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Text(
              'Voice se bill nahi bana — abhi awaaz se likhna available nahi hai. '
              'Neeche fields khud bharein.',
              style: TextStyle(fontSize: 14, color: BahiColors.attention),
            ),
          ),
        ),
      Text('Party', style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: BahiSpacing.sm),
      OutlinedButton(
        onPressed: _pickParty,
        child: Text(_customerName ?? 'Party chunein'),
      ),
      const SizedBox(height: BahiSpacing.lg),
      Text('Items', style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: BahiSpacing.sm),
      for (var i = 0; i < _lines.length; i++) _lineItemRow(i),
      TextButton.icon(
        onPressed: _addLine,
        icon: const Icon(Icons.add),
        label: const Text('Item jodein'),
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _discountController,
        decoration: const InputDecoration(labelText: 'Discount (₹, optional)'),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) => setState(() {}),
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _chargeController,
        decoration: const InputDecoration(labelText: 'Additional charge (₹, optional)'),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) => setState(() {}),
      ),
      const SizedBox(height: BahiSpacing.md),
      Text(
        'Total: ₹${formatPaiseAsRupees(_totalPaise)}',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _receivedController,
        decoration: const InputDecoration(labelText: 'Received (₹, optional)'),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) => setState(() {}),
      ),
      const SizedBox(height: BahiSpacing.sm),
      Text(
        'Balance due: ₹${formatPaiseAsRupees((_totalPaise - _parsedAmount(_receivedController)).clamp(0, _totalPaise))}',
        style: const TextStyle(fontSize: 16, color: Colors.black54),
      ),
      const SizedBox(height: BahiSpacing.md),
      SegmentedButton<_Method>(
        segments: const [
          ButtonSegment(value: _Method.cash, label: Text('Cash')),
          ButtonSegment(value: _Method.digital, label: Text('Digital')),
        ],
        selected: {_method},
        onSelectionChanged: (selection) => setState(() => _method = selection.first),
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _noteController,
        decoration: const InputDecoration(labelText: 'Note (optional)'),
      ),
      if (_errorMessageHi != null) BahiErrorBlock(messageHi: _errorMessageHi!, messageEn: _errorMessageEn),
      const SizedBox(height: BahiSpacing.lg),
      ElevatedButton(onPressed: _goToPreview, child: const Text('Aage Dekhein')),
    ];
  }

  Widget _lineItemRow(int index) {
    final line = _lines[index];
    return Padding(
      padding: const EdgeInsets.only(bottom: BahiSpacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 3,
            child: TextField(
              controller: line.descriptionController,
              decoration: const InputDecoration(labelText: 'Item'),
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: BahiSpacing.sm),
          Expanded(
            child: TextField(
              controller: line.qtyController,
              decoration: const InputDecoration(labelText: 'Qty'),
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: BahiSpacing.sm),
          Expanded(
            flex: 2,
            child: TextField(
              controller: line.rateController,
              decoration: const InputDecoration(labelText: 'Rate (₹)'),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => setState(() {}),
            ),
          ),
          if (_lines.length > 1)
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: 'Hatayein',
              onPressed: () => _removeLine(index),
            ),
        ],
      ),
    );
  }

  List<Widget> _previewStep() {
    final pending = _pending!;
    return [
      BahiPreviewCard(
        lines: [
          Text(
            '₹${formatPaiseAsRupees(pending.totalPaise)} ki sale ${pending.customerName} ke '
            'naam par likhi jayegi.',
            style: const TextStyle(fontSize: 18),
          ),
          Text(pending.lineSummaries.join(', '), style: const TextStyle(fontSize: 16, color: Colors.black54)),
          if (pending.receivedPaise > 0)
            Text(
              '₹${formatPaiseAsRupees(pending.receivedPaise)} (${pending.method == 'CASH' ? 'Cash' : 'Digital'}) '
              'abhi mila hua record hoga.',
              style: const TextStyle(fontSize: 16),
            ),
          Text(
            'Balance due: ₹${formatPaiseAsRupees(pending.balanceDuePaise)}',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
        ],
      ),
      if (_errorMessageHi != null) BahiErrorBlock(messageHi: _errorMessageHi!, messageEn: _errorMessageEn),
      const SizedBox(height: BahiSpacing.lg),
      BahiSpinnerButton(label: 'Save', submitting: _submitting, onPressed: _save),
    ];
  }
}
