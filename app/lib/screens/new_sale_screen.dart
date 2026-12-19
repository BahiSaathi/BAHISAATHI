import 'package:material_ui/material_ui.dart';

import 'dart:convert';

import 'package:image_picker/image_picker.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../core/recent_activity_store.dart';
import '../core/units.dart';
import '../theme/app_theme.dart';
import '../widgets/barcode_scanner.dart';
import '../widgets/ui_kit.dart';
import '../widgets/voice_fill_sheet.dart';

/// Description of the line an "Additional charge" becomes. The server has no
/// separate charge field, so a charge is sent as a real line: stored,
/// printed on the invoice and counted in the bill total, never lost.
const kAdditionalChargeLine = 'Additional charge';

/// One frozen New Sale attempt: everything `POST /v1/sales` will hash into
/// its `content_hash`, plus the one idempotency key for this attempt. A
/// retry after a lost response resends exactly this, so the server replays
/// the stored sale instead of recording a second one.
class _PendingSale {
  _PendingSale({
    required this.customerId,
    required this.customerName,
    required this.lines,
    required this.discountPaise,
    required this.chargePaise,
    required this.totalPaise,
    required this.receivedPaise,
    required this.method,
    required this.note,
    required this.occurredAt,
    required this.businessDate,
    required this.idempotencyKey,
  });

  final String customerId;
  final String customerName;
  final List<SaleLine> lines;
  final int discountPaise;
  final int chargePaise;

  /// A preview only, computed with the server's own rounding rule. The
  /// server recomputes it and its figure is what gets shown after saving.
  final int totalPaise;
  final int receivedPaise;
  final String method;
  final String? note;
  final DateTime occurredAt;
  final String businessDate;
  final String idempotencyKey;

  int get balanceDuePaise => totalPaise - receivedPaise;

  int get cashPaise => method == 'CASH' ? receivedPaise : 0;

  int get digitalPaise => method == 'DIGITAL' ? receivedPaise : 0;

  /// The lines exactly as sent, the charge included as its own line.
  List<SaleLineInput> get wireLines => [
    for (final l in lines) l.toInput(),
    if (chargePaise > 0)
      SaleLine(
        name: kAdditionalChargeLine,
        qtyMilli: kMilliPerUnit,
        unit: '',
        ratePaise: chargePaise,
      ).toInput(),
  ];

  /// Same attempt iff every field the server hashes is the same. Comparing
  /// the total alone is not enough: "₹100 off plus a ₹100 charge" and
  /// "neither" have the same total but a different body, and reusing the
  /// key for them would be a 409, not a replay.
  bool matches(_PendingSale other) =>
      customerId == other.customerId &&
      lines.length == other.lines.length &&
      [
        for (var i = 0; i < lines.length; i++)
          lines[i].name == other.lines[i].name &&
              lines[i].qtyMilli == other.lines[i].qtyMilli &&
              lines[i].unit == other.lines[i].unit &&
              lines[i].ratePaise == other.lines[i].ratePaise &&
              lines[i].productId == other.lines[i].productId,
      ].every((same) => same) &&
      discountPaise == other.discountPaise &&
      chargePaise == other.chargePaise &&
      receivedPaise == other.receivedPaise &&
      method == other.method &&
      note == other.note;
}

/// New Sale, laid out as the reference's manual bill form.
///
/// Save posts ONE `POST /v1/sales` (owner decision D-043): one SALE
/// transaction with its lines, a discount, and a split settlement — the
/// received part as cash or digital, the rest as udhaar on the party's
/// khata. The server computes every amount and allocates the bill number;
/// what this screen shows before saving is a preview using the server's own
/// rounding rule. Nothing is written until the read-back sheet is confirmed
/// (CLAUDE.md rule 5).
///
/// Quantities are integer milli-units (`1.5 kg` = 1500), sent as the decimal
/// string `"1.500"` — never a double.
class NewSaleScreen extends StatefulWidget {
  const NewSaleScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onBack,
    this.onDataChanged,
    this.voiceFallbackNote = false,
    this.startWithScan = false,
  });

  /// Opened from a "scan bill" button: ask for the photo straight away.
  final bool startWithScan;

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Called once the server has confirmed the sale, with the sale exactly as
  /// the server stored it (bill number, amounts and lines all the server's).
  final void Function(ActivityEntry entry) onSaved;
  final VoidCallback onBack;

  /// Something server-side changed (a customer was created) even though no
  /// sale has been saved yet — lets lists elsewhere refresh.
  final VoidCallback? onDataChanged;

  /// True when reached from the voice screen's Done: nothing was
  /// transcribed, so the form says plainly that it is empty on purpose.
  final bool voiceFallbackNote;

  @override
  State<NewSaleScreen> createState() => _NewSaleScreenState();
}

class _NewSaleScreenState extends State<NewSaleScreen> {
  final _partyController = TextEditingController();
  final _partyFocus = FocusNode();
  final _phoneController = TextEditingController();
  final _discountController = TextEditingController();
  final _chargeController = TextEditingController();
  final _receivedController = TextEditingController();
  final _noteController = TextEditingController();

  late final Future<List<CustomerSummary>> _customers = widget.ledgerRepository
      .listCustomers(widget.accessToken);

  /// Items from the server, for the line editor's suggestions (F3).
  late final Future<List<ProductRecord>> _products = widget.ledgerRepository
      .listProducts(widget.accessToken);

  CustomerSummary? _party;
  bool _showPhone = false;
  bool _showDiscount = false;
  bool _showCharge = false;
  bool _receivedAll = false;
  String _method = 'CASH';
  final List<SaleLine> _lines = [];

  bool _creatingParty = false;
  String? _newPartyKeyFor;
  String? _newPartyKey;
  String? _formError;

  _PendingSale? _pending;

  @override
  void initState() {
    super.initState();
    _partyFocus.addListener(() => setState(() {}));
    if (widget.startWithScan) WidgetsBinding.instance.addPostFrameCallback((_) => _scan());
  }

  bool _scanning = false;

  /// Bill scan: a photo of a bill or a written list -> the items fill in. The photo
  /// goes to the backend once and is not stored; nothing is saved until "Save".
  Future<void> _scan() async {
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.photo_camera_rounded),
            title: const Text('Camera se photo lein'),
            onTap: () => Navigator.pop(sheet, ImageSource.camera),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_rounded),
            title: const Text('Gallery se chunein'),
            onTap: () => Navigator.pop(sheet, ImageSource.gallery),
          ),
        ]),
      ),
    );
    if (source == null || !mounted) return;
    final XFile? photo;
    try {
      photo = await ImagePicker().pickImage(source: source, maxWidth: 1400, imageQuality: 70);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Camera/gallery khul nahi paaya.')),
        );
      }
      return;
    }
    if (photo == null || !mounted) return;
    setState(() => _scanning = true);
    try {
      final bytes = await photo.readAsBytes();
      final mime = photo.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg';
      final f = await widget.ledgerRepository.scanBill(widget.accessToken, base64Encode(bytes), mime);
      if (!mounted) return;
      final count = (f['lines'] as List? ?? const []).length;
      await _applyFill(f);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(count == 0
              ? 'Bill mein koi item padh nahi paaye. Saaf photo lein.'
              : '$count item bill se bhar diye — jaanch kar Save karein.'),
        ));
      }
    } catch (e) {
      if (mounted) {
        final noKey = e is ApiException && e.details['reason'] == 'llm_not_configured';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(noKey
              ? 'Bill scan ke liye AI key (Gemini) set nahi hai. Items haath se ya barcode se jodiye.'
              : 'Bill padh nahi paaye. Dobara koshish karein.'),
        ));
      }
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  @override
  void dispose() {
    _partyController.dispose();
    _partyFocus.dispose();
    _phoneController.dispose();
    _discountController.dispose();
    _chargeController.dispose();
    _receivedController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------- amounts

  int? _amountOf(TextEditingController controller) {
    final text = controller.text.trim();
    if (text.isEmpty) return 0;
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return null;
    }
  }

  int get _subtotalPaise => _lines.fold(0, (sum, l) => sum + l.amountPaise);

  int? get _totalPaise {
    final discount = _showDiscount ? _amountOf(_discountController) : 0;
    final charge = _showCharge ? _amountOf(_chargeController) : 0;
    if (discount == null || charge == null) return null;
    return _subtotalPaise - discount + charge;
  }

  int? get _receivedPaise {
    if (_receivedAll) return _totalPaise;
    return _amountOf(_receivedController);
  }

  // --------------------------------------------------------------- party

  /// Voice V2 / bill scan: put the understood party and items into the form. Nothing
  /// is saved; the shopkeeper checks the bill and taps Save as usual (rule 5).
  Future<void> _applyFill(Map<String, dynamic> f) async {
    final lines = (f['lines'] as List? ?? const []).cast<Map<String, dynamic>>();
    final customerId = f['customer_id'] as String?;
    CustomerSummary? party;
    if (customerId != null) {
      try {
        party = (await _customers).where((c) => c.id == customerId).firstOrNull;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      if (party != null) {
        _party = party;
        _partyController.text = party.name;
      } else if (f['customer_name'] is String && (f['customer_name'] as String).isNotEmpty) {
        _party = null;
        _partyController.text = f['customer_name'] as String;
      }
      for (final l in lines) {
        _lines.add(SaleLine(
          name: l['description'] as String,
          qtyMilli: decimalStringToMilli(l['qty'] as String),
          unit: l['unit'] as String? ?? '',
          ratePaise: l['unit_price_paise'] as int? ?? 0,
          productId: l['product_id'] as String?,
        ));
      }
      _formError = lines.any((l) => (l['unit_price_paise'] as int? ?? 0) == 0)
          ? 'Kuch items ka daam nahi mila — item par tap karke daam bhariye.'
          : null;
    });
  }

  /// Counter scan: a known pack adds one of it (or one more, if it is already on
  /// the bill) at its price. An unknown code is said plainly -- nothing is guessed.
  Future<void> _scanBarcode() async {
    final code = await scanBarcode(context);
    if (code == null || !mounted) return;
    ProductRecord? p;
    try {
      p = productForBarcode(await _products, code);
    } catch (_) {}
    if (!mounted) return;
    if (p == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Barcode $code kisi item par nahi hai. Items mein item par barcode jodiye.'),
      ));
      return;
    }
    final item = p;
    setState(() {
      final i = _lines.indexWhere((l) => l.productId == item.id);
      if (i >= 0) {
        final l = _lines[i];
        _lines[i] = SaleLine(
          name: l.name,
          qtyMilli: l.qtyMilli + kMilliPerUnit,
          unit: l.unit,
          ratePaise: l.ratePaise,
          productId: l.productId,
        );
      } else {
        _lines.add(SaleLine(
          name: item.name,
          qtyMilli: kMilliPerUnit,
          unit: item.unit,
          ratePaise: item.salePricePaise,
          productId: item.id,
        ));
      }
      if (_receivedAll) _syncReceivedAll();
      _formError = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      duration: const Duration(seconds: 1),
      content: Text('${item.name} jod diya'),
    ));
  }

  Future<void> _speak() async {
    final f = await showVoiceFill(
      context,
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      form: 'SALE',
      example: 'Ramesh, 2 kilo chawal, 1 kilo daal, cash',
    );
    if (f != null) await _applyFill(f);
  }

  void _selectParty(CustomerSummary customer) {
    setState(() {
      _party = customer;
      _partyController.text = customer.name;
      _formError = null;
    });
    _partyFocus.unfocus();
  }

  /// Creating a customer is a real write, so it only happens when the
  /// shopkeeper explicitly picks "add as new customer" — never as a side
  /// effect of typing. The key is reused for an identical retry, exactly
  /// like `AddCustomerScreen`.
  Future<void> _createParty(String name) async {
    final phone = _phoneController.text.replaceAll(RegExp(r'\D'), '');
    final identity = '$name|$phone';
    if (_newPartyKeyFor != identity) {
      _newPartyKeyFor = identity;
      _newPartyKey = newIdempotencyKey();
    }
    setState(() {
      _creatingParty = true;
      _formError = null;
    });
    try {
      final result = await widget.ledgerRepository.createCustomer(
        accessToken: widget.accessToken,
        name: name,
        phone: phone.isEmpty ? null : phone,
        idempotencyKey: _newPartyKey!,
      );
      widget.onDataChanged?.call();
      _selectParty(
        CustomerSummary(
          id: result.customerId,
          name: name,
          phone: phone.isEmpty ? null : phone,
          balancePaise: 0,
        ),
      );
    } on ApiException catch (e) {
      setState(() => _formError = e.messageHi);
    } catch (e) {
      setState(
        () => _formError = 'Customer nahi ban paya. Dobara koshish karein.',
      );
    } finally {
      if (mounted) setState(() => _creatingParty = false);
    }
  }

  // --------------------------------------------------------------- items

  Future<void> _editLine({int? index}) async {
    final line = await showModalBottomSheet<SaleLine?>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _LineEditorSheet(
        products: _products,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        initial: index == null ? null : _lines[index],
      ),
    );
    if (line == null || !mounted) return;
    setState(() {
      if (index == null) {
        _lines.add(line);
      } else {
        _lines[index] = line;
      }
      if (_receivedAll) _syncReceivedAll();
      _formError = null;
    });
  }

  void _syncReceivedAll() {
    final total = _totalPaise;
    _receivedController.text = total == null || total <= 0
        ? ''
        : formatPaiseAsRupees(total);
  }

  // ---------------------------------------------------------------- save

  void _onSavePressed() {
    final party = _party;
    final total = _totalPaise;
    final received = _receivedPaise;
    String? error;
    if (party == null) {
      error = 'Party chunein — list se, ya naya customer jodein';
    } else if (_lines.isEmpty) {
      error = 'Kam se kam ek item jodein';
    } else if (total == null || received == null) {
      error = 'Sahi rashi likhein, jaise 500 ya 500.50';
    } else if (total <= 0) {
      error = 'Total 0 se zyada hona chahiye — discount total se zyada hai';
    } else if (received > total) {
      error = 'Received rashi total se zyada nahi ho sakti';
    }
    if (error != null) {
      setState(() => _formError = error);
      return;
    }

    final noteText = _noteController.text.trim();
    final draft = _PendingSale(
      customerId: party!.id,
      customerName: party.name,
      lines: List.unmodifiable(_lines),
      discountPaise: _showDiscount ? (_amountOf(_discountController) ?? 0) : 0,
      chargePaise: _showCharge ? (_amountOf(_chargeController) ?? 0) : 0,
      totalPaise: total!,
      receivedPaise: received!,
      method: _method,
      note: noteText.isEmpty ? null : noteText,
      occurredAt: DateTime.now(),
      businessDate: businessDateNowIst(),
      idempotencyKey: newIdempotencyKey(),
    );

    // Reuse the frozen attempt — key, clock reading and all — when nothing
    // material changed since the last try; an earlier attempt may have
    // committed with only its response lost.
    final existing = _pending;
    if (existing != null && existing.matches(draft)) {
      _confirm(existing);
    } else {
      _pending = draft;
      _confirm(draft);
    }
    setState(() => _formError = null);
  }

  Future<void> _confirm(_PendingSale pending) async {
    final saved = await showModalBottomSheet<ActivityEntry>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      builder: (_) =>
          _ConfirmSaleSheet(pending: pending, onConfirm: () => _post(pending)),
    );
    if (saved != null && mounted) widget.onSaved(saved);
  }

  /// Returns the sale as the server stored it, or throws [_SaveError] for
  /// the sheet to show.
  Future<ActivityEntry> _post(_PendingSale pending) async {
    final SaleRecord sale;
    try {
      sale = await widget.ledgerRepository.createSale(
        accessToken: widget.accessToken,
        customerId: pending.customerId,
        lines: pending.wireLines,
        discountPaise: pending.discountPaise,
        cashPaise: pending.cashPaise,
        digitalPaise: pending.digitalPaise,
        note: pending.note,
        occurredAt: pending.occurredAt,
        businessDate: pending.businessDate,
        idempotencyKey: pending.idempotencyKey,
      );
    } on ApiException catch (e) {
      throw _SaveError(
        e.code == 'IDEMPOTENCY_CONFLICT'
            ? 'Yeh entry pehle se alag jaankari ke saath save hai. Dobara koshish karein.'
            : e.messageHi,
        e.messageEn,
      );
    } on ApiProtocolException {
      throw const _SaveError('Server se baat nahi ho payi.', null);
    } on PendingMoneyWriteRecovered<SaleRecord> catch (e) {
      return ActivityEntry.fromSale(e.result);
    } on PendingMoneyWriteBlocked catch (e) {
      throw _SaveError(
        e.messageHi,
        'A pending money write could not be safely replayed.',
      );
    } catch (_) {
      throw const _SaveError(
        'Network se baat nahi ho payi. Dobara Save dabayein — agar bill save ho chuka hai '
            'to dobara nahi banega.',
        null,
      );
    }

    // Item stock was taken out by the server in the same transaction (F3).
    return ActivityEntry.fromSale(sale);
  }

  // ------------------------------------------------------------------ UI

  @override
  Widget build(BuildContext context) {
    final today = DateTime.now();
    final total = _totalPaise;
    final received = _receivedPaise;
    final balance = (total != null && received != null)
        ? total - received
        : null;

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
        title: const Text('New Sale'),
        actions: [
          IconButton(
            tooltip: 'Barcode scan',
            onPressed: _scanBarcode,
            icon: const Icon(Icons.qr_code_scanner_rounded),
          ),
          IconButton(
            tooltip: 'Bill scan karein',
            onPressed: _scanning ? null : _scan,
            icon: _scanning
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.document_scanner_rounded),
          ),
          // The server allocates the bill number when the sale is saved; a
          // number guessed here could be wrong (another device, a retry).
          const _HeaderPill(icon: Icons.tag_rounded, label: 'Auto'),
          const SizedBox(width: BahiSpacing.sm),
          _HeaderPill(
            label:
                '${today.day.toString().padLeft(2, '0')}/${today.month.toString().padLeft(2, '0')}/${today.year}',
          ),
          const SizedBox(width: BahiSpacing.md),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: BahiSpacing.xl),
        children: [
          if (widget.voiceFallbackNote) _voiceNote(),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              BahiSpacing.md,
              BahiSpacing.md,
              BahiSpacing.md,
              0,
            ),
            child: _partySection(),
          ),
          Padding(
            padding: const EdgeInsets.all(BahiSpacing.md),
            child: _itemsCard(),
          ),
          _totalsSection(total, balance),
          const SizedBox(height: BahiSpacing.md),
          _paymentTypeRow(),
          Padding(
            padding: const EdgeInsets.all(BahiSpacing.md),
            child: TextField(
              controller: _noteController,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: 'Note',
                hintText: 'Optional',
              ),
            ),
          ),
        ],
      ),
      // The validation message sits right above Save rather than at the end
      // of a long form, where it would be off-screen exactly when needed.
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            child: _formError == null
                ? const SizedBox(width: double.infinity)
                : Container(
                    width: double.infinity,
                    color: BahiColors.moneyOut.withValues(alpha: 0.08),
                    padding: const EdgeInsets.symmetric(
                      horizontal: BahiSpacing.md,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.error_outline,
                          color: BahiColors.moneyOut,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _formError!,
                            style: const TextStyle(
                              color: BahiColors.moneyOut,
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
          BahiBottomActions(
            secondary: OutlinedButton.icon(
              onPressed: _speak,
              icon: const Icon(Icons.mic_none_rounded),
              label: const Text('Voice'),
            ),
            primary: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: BahiColors.brand,
                foregroundColor: Colors.white,
              ),
              onPressed: _creatingParty ? null : _onSavePressed,
              icon: const Icon(Icons.check_rounded),
              label: const Text('Save'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _voiceNote() {
    return Container(
      margin: const EdgeInsets.fromLTRB(
        BahiSpacing.md,
        BahiSpacing.sm,
        BahiSpacing.md,
        0,
      ),
      padding: const EdgeInsets.all(BahiSpacing.md),
      decoration: BoxDecoration(
        color: BahiColors.attention.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
      ),
      child: const Text(
        'Aawaz se bill abhi nahi bharta — yeh form khaali hai. Neeche details khud bharein.',
        style: TextStyle(fontSize: 15, color: BahiColors.ink),
      ),
    );
  }

  Widget _partySection() {
    final query = _partyController.text.trim();
    final showSuggestions =
        _partyFocus.hasFocus && _party == null && query.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _partyController,
          focusNode: _partyFocus,
          textCapitalization: TextCapitalization.words,
          onChanged: (_) => setState(() => _party = null),
          decoration: InputDecoration(
            labelText: 'Party name *',
            suffixIcon: _creatingParty
                ? const Padding(
                    padding: EdgeInsets.all(14),
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : (_party != null
                      ? const Icon(Icons.check_circle, color: BahiColors.brand)
                      : null),
          ),
        ),
        if (showSuggestions) _suggestions(query),
        if (_showPhone && _party == null) ...[
          const SizedBox(height: BahiSpacing.sm),
          TextField(
            controller: _phoneController,
            keyboardType: TextInputType.phone,
            maxLength: 10,
            decoration: const InputDecoration(
              labelText: 'Phone (naye customer ke liye)',
              counterText: '',
            ),
          ),
        ],
        const SizedBox(height: BahiSpacing.sm),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            // A helper's customer list carries no balances (counter view, F7.4).
            if (_party != null && _party!.balancePaise != null)
              Expanded(
                child: Text(
                  _party!.balancePaise == 0
                      ? 'Purana balance: ₹0'
                      : 'Purana balance: ₹${formatPaiseAsRupees(_party!.balancePaise!.abs())}'
                            '${_party!.balancePaise! > 0 ? ' (aapko milega)' : ' (aapko dena hoga)'}',
                  style: const TextStyle(fontSize: 14, color: BahiColors.muted),
                ),
              ),
            if (_party == null && !_showPhone)
              BahiPill(
                label: '+ Phone',
                style: BahiPillStyle.outlined,
                dense: true,
                onPressed: () => setState(() => _showPhone = true),
              ),
          ],
        ),
      ],
    );
  }

  Widget _suggestions(String query) {
    return FutureBuilder<List<CustomerSummary>>(
      future: _customers,
      builder: (context, snapshot) {
        final lower = query.toLowerCase();
        final matches = snapshot.hasData
            ? snapshot.data!
                  .where((c) => c.name.toLowerCase().contains(lower))
                  .take(5)
                  .toList()
            : const <CustomerSummary>[];
        final exact = matches.any((c) => c.name.toLowerCase() == lower);
        return Card(
          margin: const EdgeInsets.only(top: 6),
          child: Column(
            children: [
              if (snapshot.connectionState != ConnectionState.done)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: LinearProgressIndicator(),
                ),
              if (snapshot.hasError)
                const ListTile(
                  dense: true,
                  title: Text(
                    'Customers load nahi hue',
                    style: TextStyle(color: BahiColors.moneyOut),
                  ),
                ),
              for (final c in matches)
                ListTile(
                  leading: CircleAvatar(
                    backgroundColor: BahiColors.brandTint,
                    child: Text(
                      c.name.isEmpty
                          ? '?'
                          : c.name.characters.first.toUpperCase(),
                      style: const TextStyle(color: BahiColors.brand),
                    ),
                  ),
                  title: Text(c.name),
                  subtitle: c.phone != null ? Text(c.phone!) : null,
                  onTap: () => _selectParty(c),
                ),
              if (!exact)
                ListTile(
                  leading: const CircleAvatar(
                    backgroundColor: BahiColors.brand,
                    child: Icon(
                      Icons.person_add_alt_1,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                  title: Text('Naya customer jodein: "$query"'),
                  subtitle: const Text('Khate mein naya customer banega'),
                  onTap: _creatingParty ? null : () => _createParty(query),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _itemsCard() {
    return Card(
      child: Column(
        children: [
          for (var i = 0; i < _lines.length; i++) ...[
            _lineRow(i),
            const Divider(height: 1, color: BahiColors.cardBorder),
          ],
          InkWell(
            onTap: () => _editLine(),
            borderRadius: BorderRadius.circular(18),
            child: const SizedBox(
              height: 60,
              child: Center(
                child: Text(
                  '+ Add item',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: BahiColors.brand,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _lineRow(int index) {
    final line = _lines[index];
    // A typed line is amount-only: it does not touch any item's stock (D-049).
    final typed = line.productId == null;
    return Dismissible(
      key: ObjectKey(line),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: BahiSpacing.lg),
        color: BahiColors.moneyOut.withValues(alpha: 0.12),
        child: const Icon(Icons.delete_outline, color: BahiColors.moneyOut),
      ),
      onDismissed: (_) => setState(() {
        _lines.removeAt(index);
        if (_receivedAll) _syncReceivedAll();
      }),
      child: InkWell(
        onTap: () => _editLine(index: index),
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.md),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          line.name,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (typed)
                          const BahiChip(
                            'Items mein nahi',
                            color: BahiColors.muted,
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${line.qtyLabel} × ₹${formatPaiseAsRupees(line.ratePaise)}',
                      style: const TextStyle(
                        fontSize: 16,
                        color: BahiColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '₹${formatPaiseAsRupees(line.amountPaise)}',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Text(
                    'Tax (0%)',
                    style: TextStyle(fontSize: 14, color: BahiColors.muted),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _totalsSection(int? total, int? balance) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: BahiSpacing.md),
      padding: const EdgeInsets.all(BahiSpacing.md),
      decoration: BoxDecoration(
        color: const Color(0xFFF0F4F7),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: BahiColors.cardBorder),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (!_showDiscount)
                BahiPill(
                  label: '+ Discount',
                  style: BahiPillStyle.outlined,
                  dense: true,
                  onPressed: () => setState(() => _showDiscount = true),
                ),
              const SizedBox(width: BahiSpacing.sm),
              if (!_showCharge)
                BahiPill(
                  label: '+ Additional charge',
                  style: BahiPillStyle.outlined,
                  dense: true,
                  onPressed: () => setState(() => _showCharge = true),
                ),
            ],
          ),
          if (_showDiscount)
            _amountRow(
              'Discount',
              _discountController,
              onRemove: () {
                _discountController.clear();
                setState(() => _showDiscount = false);
              },
            ),
          if (_showCharge)
            _amountRow(
              'Additional charge',
              _chargeController,
              onRemove: () {
                _chargeController.clear();
                setState(() => _showCharge = false);
              },
            ),
          const SizedBox(height: BahiSpacing.sm),
          _valueRow(
            'Total amount',
            total == null ? '—' : formatPaiseAsRupees(total),
            bold: true,
          ),
          Row(
            children: [
              Checkbox(
                value: _receivedAll,
                onChanged: (v) => setState(() {
                  _receivedAll = v ?? false;
                  if (_receivedAll) {
                    _syncReceivedAll();
                  } else {
                    _receivedController.clear();
                  }
                }),
              ),
              const Expanded(
                child: Text('Received', style: TextStyle(fontSize: 18)),
              ),
              SizedBox(
                width: 150,
                child: TextField(
                  controller: _receivedController,
                  enabled: !_receivedAll,
                  textAlign: TextAlign.end,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                  decoration: _underlineDecoration(),
                ),
              ),
            ],
          ),
          _valueRow(
            'Balance due',
            balance == null ? '—' : formatPaiseAsRupees(balance),
            bold: true,
            color: BahiColors.brand,
          ),
        ],
      ),
    );
  }

  InputDecoration _underlineDecoration() => const InputDecoration(
    prefixText: '₹  ',
    filled: false,
    isDense: true,
    contentPadding: EdgeInsets.symmetric(vertical: 8),
    border: UnderlineInputBorder(
      borderSide: BorderSide(color: BahiColors.muted),
    ),
    enabledBorder: UnderlineInputBorder(
      borderSide: BorderSide(color: BahiColors.cardBorder),
    ),
    focusedBorder: UnderlineInputBorder(
      borderSide: BorderSide(color: BahiColors.brand, width: 2),
    ),
  );

  Widget _amountRow(
    String label,
    TextEditingController controller, {
    required VoidCallback onRemove,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: BahiSpacing.sm),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.close, size: 20),
            tooltip: 'Hatayein',
            onPressed: onRemove,
          ),
          Expanded(child: Text(label, style: const TextStyle(fontSize: 18))),
          SizedBox(
            width: 150,
            child: TextField(
              controller: controller,
              autofocus: true,
              textAlign: TextAlign.end,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              onChanged: (_) => setState(() {
                if (_receivedAll) _syncReceivedAll();
              }),
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              decoration: _underlineDecoration(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _valueRow(
    String label,
    String value, {
    bool bold = false,
    Color? color,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: BahiSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 18,
                fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
                color: color,
              ),
            ),
          ),
          SizedBox(
            width: 150,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Text(
                      '₹',
                      style: TextStyle(fontSize: 18, color: BahiColors.muted),
                    ),
                    Expanded(
                      child: Text(
                        value,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          color: color,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const BahiDashedLine(color: BahiColors.muted),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _paymentTypeRow() {
    return Container(
      color: BahiColors.card,
      padding: const EdgeInsets.symmetric(
        horizontal: BahiSpacing.md,
        vertical: 4,
      ),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              'Payment type',
              style: TextStyle(fontSize: 18, color: BahiColors.muted),
            ),
          ),
          PopupMenuButton<String>(
            initialValue: _method,
            onSelected: (m) => setState(() => _method = m),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'CASH', child: Text('Cash')),
              PopupMenuItem(value: 'DIGITAL', child: Text('Digital / UPI')),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  Text(
                    _method == 'CASH' ? 'Cash' : 'Digital / UPI',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HeaderPill extends StatelessWidget {
  const _HeaderPill({this.icon, required this.label});
  final IconData? icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: BahiColors.card,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: BahiColors.cardBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 16, color: BahiColors.muted),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

/// Add / edit one bill line: name, quantity (up to 3 decimals, held as
/// milli-units), unit, rate.
///
/// Items come from the server (F3). Picking one links the line to it: the
/// unit is the item's own (the stock is counted in it, D-049) and the rate
/// starts at its price, and the sale takes it out of stock. A typed name that
/// exactly matches an item links to it too. Anything else stays an
/// amount-only line — no item is ever created silently; "Items list mein bhi
/// jodein" creates one only when the shopkeeper ticks it.
class _LineEditorSheet extends StatefulWidget {
  const _LineEditorSheet({
    required this.products,
    required this.ledgerRepository,
    required this.accessToken,
    this.initial,
  });

  final Future<List<ProductRecord>> products;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final SaleLine? initial;

  @override
  State<_LineEditorSheet> createState() => _LineEditorSheetState();
}

String _normalisedName(String name) =>
    name.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

class _LineEditorSheetState extends State<_LineEditorSheet> {
  late final _name = TextEditingController(text: widget.initial?.name);
  late final _qty = TextEditingController(
    text: widget.initial == null ? '1' : widget.initial!.qtyText,
  );
  late final _rate = TextEditingController(
    text: widget.initial == null
        ? ''
        : formatPaiseAsRupees(widget.initial!.ratePaise),
  );
  late String _unit = widget.initial?.unit ?? '';
  String? _error;

  List<ProductRecord> _products = const [];
  bool _productsFailed = false;

  /// The item this line is linked to, if any.
  ProductRecord? _linked;
  late String? _linkedId = widget.initial?.productId;
  bool _addToItems = false;
  bool _creating = false;

  // Frozen per "add to Items" attempt, reused on retry of the same item.
  String? _createKey;
  String? _createFor;
  DateTime? _createAt;

  @override
  void initState() {
    super.initState();
    widget.products.then(
      (list) {
        if (!mounted) return;
        setState(() {
          _products = list;
          if (_linkedId != null) {
            _linked = list.where((p) => p.id == _linkedId).firstOrNull;
          }
        });
      },
      onError: (Object _) {
        if (mounted) setState(() => _productsFailed = true);
      },
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _qty.dispose();
    _rate.dispose();
    super.dispose();
  }

  void _link(ProductRecord p) {
    setState(() {
      _linked = p;
      _linkedId = p.id;
      _name.text = p.name;
      _unit = p.unit;
      _rate.text = formatPaiseAsRupees(p.salePricePaise);
      _addToItems = false;
      _error = null;
    });
  }

  void _onNameChanged(String value) {
    setState(() {
      if (_linkedId != null &&
          _normalisedName(value) != _normalisedName(_linked?.name ?? '')) {
        _linked = null;
        _linkedId = null;
      }
    });
  }

  ProductRecord? _exactMatch(String name) {
    final key = _normalisedName(name);
    return _products.where((p) => _normalisedName(p.name) == key).firstOrNull;
  }

  int? _qtyMilli() {
    try {
      return parseQuantityToMilli(_qty.text.trim());
    } on QuantityError {
      return null;
    }
  }

  int? _ratePaise() {
    try {
      return parseRupeesToPaise(_rate.text.trim());
    } on MoneyError {
      return null;
    }
  }

  /// The line amount, or null if qty × rate is out of range.
  int? _amount(int qtyMilli, int rate) {
    try {
      return lineAmountPaise(qtyMilli, rate);
    } on QuantityError {
      return null;
    }
  }

  Future<void> _submit() async {
    final name = _name.text.trim();
    final qty = _qtyMilli();
    final rate = _ratePaise();
    String? error;
    if (name.isEmpty) {
      error = 'Item ka naam likhein';
    } else if (name.length > 200) {
      error = 'Item ka naam 200 akshar se chhota rakhein';
    } else if (qty == null || qty <= 0) {
      error = 'Quantity sahi likhein, jaise 2 ya 1.5 (3 decimal tak)';
    } else if (rate == null || rate <= 0) {
      error = 'Sahi rate likhein, jaise 110 ya 110.50';
    } else if (_amount(qty, rate) == null) {
      error = 'Quantity × rate bahut bada hai';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }

    var linked = _linked ?? _exactMatch(name);
    if (linked == null && _addToItems) {
      linked = await _createItem(name, rate!);
      if (linked == null) return; // the error is already on screen
    }
    if (!mounted) return;
    Navigator.pop(
      context,
      SaleLine(
        name: name,
        qtyMilli: qty!,
        // A linked line is always in its item's unit.
        unit: linked?.unit ?? _unit,
        ratePaise: rate!,
        productId: linked?.id ?? _linkedId,
      ),
    );
  }

  /// Adds the typed item to Items (no opening stock) — only when asked to.
  Future<ProductRecord?> _createItem(String name, int rate) async {
    final identity = '$name|$_unit|$rate';
    if (_createFor != identity) {
      _createFor = identity;
      _createKey = newIdempotencyKey();
      _createAt = DateTime.now();
    }
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      return await widget.ledgerRepository.createProduct(
        accessToken: widget.accessToken,
        name: name,
        unit: _unit,
        salePricePaise: rate,
        occurredAt: _createAt!,
        businessDate: businessDateNowIst(),
        idempotencyKey: _createKey!,
      );
    } on ApiException catch (e) {
      setState(
        () => _error = e.details['reason'] == 'duplicate'
            ? 'Is naam ka item pehle se hai'
            : e.messageHi,
      );
    } catch (_) {
      setState(
        () => _error =
            'Item Items list mein nahi jud paya. Dobara koshish karein.',
      );
    } finally {
      if (mounted) setState(() => _creating = false);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final query = _normalisedName(_name.text);
    final suggestions = query.isEmpty || _linkedId != null
        ? const <ProductRecord>[]
        : _products
              .where((p) => _normalisedName(p.name).contains(query))
              .take(4)
              .toList();
    final exact = _linkedId == null && query.isNotEmpty
        ? _exactMatch(_name.text)
        : null;
    final linked = _linked ?? exact;
    final qty = _qtyMilli();
    final rate = _ratePaise();
    final amount = (qty == null || rate == null || qty < 0 || rate < 0)
        ? null
        : _amount(qty, rate);
    final unitLocked = linked != null || _linkedId != null;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          BahiSpacing.lg,
          0,
          BahiSpacing.lg,
          BahiSpacing.lg,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.initial == null ? 'Item jodein' : 'Item badlein',
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: BahiSpacing.md),
            TextField(
              controller: _name,
              autofocus: widget.initial == null,
              textCapitalization: TextCapitalization.words,
              onChanged: _onNameChanged,
              decoration: const InputDecoration(labelText: 'Item ka naam'),
            ),
            if (suggestions.isNotEmpty)
              Wrap(
                spacing: 8,
                children: [
                  for (final p in suggestions)
                    ActionChip(label: Text(p.name), onPressed: () => _link(p)),
                ],
              ),
            if (_productsFailed)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Items load nahi hue — naam likh kar bech sakte hain.',
                  style: TextStyle(fontSize: 13, color: BahiColors.muted),
                ),
              ),
            if (linked != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Items se · stock ${formatQuantity(decimalStringToMilli(linked.stockQty))}'
                  '${linked.unit.isEmpty ? '' : ' ${linked.unit}'} · bechne par stock kam hoga',
                  style: TextStyle(
                    fontSize: 14,
                    color: linked.isNegative
                        ? BahiColors.moneyOut
                        : BahiColors.brand,
                  ),
                ),
              )
            else if (query.isNotEmpty && !_productsFailed)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _addToItems,
                onChanged: (v) => setState(() => _addToItems = v ?? false),
                title: const Text('Items list mein bhi jodein'),
                subtitle: const Text(
                  'Na jodein to yeh sirf bill ki line rahegi, stock par asar nahi',
                ),
              ),
            const SizedBox(height: BahiSpacing.md),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _qty,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: 'Quantity'),
                  ),
                ),
                const SizedBox(width: BahiSpacing.sm),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('unit-${linked?.id}'),
                    initialValue: linked?.unit ?? _unit,
                    decoration: const InputDecoration(labelText: 'Unit'),
                    items: [
                      for (final u in kUnitOptions)
                        DropdownMenuItem(
                          value: u,
                          child: Text(unitDisplayName(u)),
                        ),
                    ],
                    onChanged: unitLocked
                        ? null
                        : (u) => setState(() => _unit = u ?? ''),
                  ),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.md),
            TextField(
              controller: _rate,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: _unit.isEmpty ? 'Rate (₹)' : 'Rate (₹ per $_unit)',
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            Text(
              amount == null
                  ? 'Amount: —'
                  : 'Amount: ₹${formatPaiseAsRupees(amount)}',
              textAlign: TextAlign.end,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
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
            const SizedBox(height: BahiSpacing.md),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: BahiColors.brand,
                foregroundColor: Colors.white,
              ),
              onPressed: _creating ? null : _submit,
              child: _creating
                  ? const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Text(
                      widget.initial == null ? 'Item jodein' : 'Update karein',
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SaveError implements Exception {
  const _SaveError(this.messageHi, this.messageEn);
  final String messageHi;
  final String? messageEn;
}

/// The read-back (CLAUDE.md rule 5): exactly what will be written, then
/// Confirm. The sheet cannot be swiped away mid-save.
class _ConfirmSaleSheet extends StatefulWidget {
  const _ConfirmSaleSheet({required this.pending, required this.onConfirm});

  final _PendingSale pending;
  final Future<ActivityEntry> Function() onConfirm;

  @override
  State<_ConfirmSaleSheet> createState() => _ConfirmSaleSheetState();
}

class _ConfirmSaleSheetState extends State<_ConfirmSaleSheet> {
  bool _submitting = false;
  String? _errorHi;
  String? _errorEn;

  Future<void> _confirm() async {
    setState(() {
      _submitting = true;
      _errorHi = null;
      _errorEn = null;
    });
    try {
      final entry = await widget.onConfirm();
      if (mounted) Navigator.pop(context, entry);
    } on _SaveError catch (e) {
      if (mounted) {
        setState(() {
          _errorHi = e.messageHi;
          _errorEn = e.messageEn;
        });
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.pending;
    Widget row(String label, String value, {bool bold = false, Color? color}) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: bold ? FontWeight.w700 : null,
                  ),
                ),
              ),
              Text(
                value,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: bold ? FontWeight.w700 : FontWeight.w600,
                  color: color,
                ),
              ),
            ],
          ),
        );

    // While the sale is in flight, system back must not close this sheet: the
    // save may commit with nobody left to show its result to.
    return PopScope<Object?>(
      canPop: !_submitting,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            BahiSpacing.lg,
            0,
            BahiSpacing.lg,
            BahiSpacing.lg,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Yeh save hoga',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                '${p.customerName} ke khate mein',
                style: const TextStyle(fontSize: 16, color: BahiColors.muted),
              ),
              const SizedBox(height: BahiSpacing.md),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(BahiSpacing.md),
                  child: Column(
                    children: [
                      for (final l in p.lines)
                        row(
                          '${l.name}  ·  ${l.qtyLabel} × ₹${formatPaiseAsRupees(l.ratePaise)}',
                          '₹${formatPaiseAsRupees(l.amountPaise)}',
                        ),
                      if (p.discountPaise > 0)
                        row(
                          'Discount',
                          '− ₹${formatPaiseAsRupees(p.discountPaise)}',
                        ),
                      if (p.chargePaise > 0)
                        row(
                          'Additional charge',
                          '+ ₹${formatPaiseAsRupees(p.chargePaise)}',
                        ),
                      const Divider(color: BahiColors.cardBorder),
                      row(
                        'Total',
                        '₹${formatPaiseAsRupees(p.totalPaise)}',
                        bold: true,
                      ),
                      if (p.receivedPaise > 0)
                        row(
                          'Received (${p.method == 'CASH' ? 'Cash' : 'Digital'})',
                          '₹${formatPaiseAsRupees(p.receivedPaise)}',
                          color: BahiColors.moneyIn,
                        ),
                      row(
                        p.balanceDuePaise > 0
                            ? 'Udhaar (khate mein jayega)'
                            : 'Balance due',
                        '₹${formatPaiseAsRupees(p.balanceDuePaise)}',
                        bold: true,
                        color: BahiColors.brand,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: BahiSpacing.sm),
              const Text(
                'Khate ki entry pakki hoti hai — baad mein galti ho to nayi entry se sudhaari jaati hai.',
                style: TextStyle(fontSize: 13, color: BahiColors.muted),
              ),
              if (_errorHi != null) ...[
                const SizedBox(height: BahiSpacing.md),
                Text(
                  _errorHi!,
                  style: const TextStyle(
                    color: BahiColors.moneyOut,
                    fontSize: 16,
                  ),
                ),
                if (_errorEn != null)
                  Text(
                    _errorEn!,
                    style: const TextStyle(
                      color: BahiColors.muted,
                      fontSize: 13,
                    ),
                  ),
              ],
              const SizedBox(height: BahiSpacing.lg),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _submitting
                          ? null
                          : () => Navigator.pop(context),
                      child: const Text('Badlein'),
                    ),
                  ),
                  const SizedBox(width: BahiSpacing.md),
                  Expanded(
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: BahiColors.brand,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: _submitting ? null : _confirm,
                      child: _submitting
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Text('Confirm & Save'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
