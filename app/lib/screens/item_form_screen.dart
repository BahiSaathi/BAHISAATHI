import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../core/units.dart';
import '../theme/app_theme.dart';
import '../widgets/barcode_scanner.dart';
import '../widgets/ui_kit.dart';
import '../widgets/voice_fill_sheet.dart';
import 'items_screen.dart' show stockLabel;

/// Add an item, or view / edit one, on the server (F3).
///
/// Who may do what is the owner's decision D-049, enforced by the server
/// whatever this screen shows: both roles add items; only the owner changes an
/// item's details or price, archives it, or corrects its stock. A helper sees
/// an existing item read-only, with the reason, rather than a button that
/// would only be refused.
///
/// Stock is never typed over: it changes only through recorded movements —
/// opening stock when the item is added, then a damage entry or a physical
/// count, each read back before it is saved (CLAUDE.md rule 5), each a new
/// entry in the item's history rather than an edit.
class ItemFormScreen extends StatefulWidget {
  const ItemFormScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    this.existing,
    required this.isOwner,
    required this.onSaved,
    required this.onBack,
    this.initialBarcode,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final ProductRecord? existing;

  /// A new item opened from a scan of an unknown code: the code is filled in.
  final String? initialBarcode;
  final bool isOwner;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<ItemFormScreen> createState() => _ItemFormScreenState();
}

/// One frozen "add item" attempt: what was confirmed, plus its idempotency key.
class _PendingCreate {
  _PendingCreate(this.fields, this.occurredAt, this.businessDate) : key = newIdempotencyKey();
  final Map<String, Object?> fields;
  final DateTime occurredAt;
  final String businessDate;
  final String key;
}

class _ItemFormScreenState extends State<ItemFormScreen> {
  late ProductRecord? _product = widget.existing;
  late final _name = TextEditingController(text: widget.existing?.name);
  late final _sale = TextEditingController(
    text: widget.existing == null ? '' : formatPaiseAsRupees(widget.existing!.salePricePaise),
  );
  late final _purchase = TextEditingController(
    text: widget.existing?.purchasePricePaise == null ? '' : formatPaiseAsRupees(widget.existing!.purchasePricePaise!),
  );
  late final _low = TextEditingController(
    text: widget.existing?.lowStockQty == null ? '' : formatQuantity(decimalStringToMilli(widget.existing!.lowStockQty!)),
  );
  final _opening = TextEditingController();
  late final _barcode = TextEditingController(text: widget.existing?.barcode ?? widget.initialBarcode);

  Future<void> _scanCode() async {
    final code = await scanBarcode(context);
    if (code != null && mounted) setState(() => _barcode.text = code);
  }

  /// Voice V2: speak the item (name, unit, price, stock); the fields fill, the
  /// shopkeeper checks them and saves.
  Future<void> _speak() async {
    final f = await showVoiceFill(
      context,
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      form: 'ITEM',
      example: 'Basmati chawal, 90 rupaye kilo, 25 kilo stock',
    );
    if (f == null || !mounted) return;
    setState(() {
      if (f['name'] is String) _name.text = f['name'] as String;
      final unit = f['unit'] as String? ?? '';
      if (kUnitOptions.contains(unit)) _unit = unit;
      if (f['sale_price_paise'] is int) _sale.text = formatPaiseAsRupees(f['sale_price_paise'] as int);
      if (f['opening_stock'] is String) _opening.text = f['opening_stock'] as String;
    });
  }
  late String _unit = widget.existing?.unit ?? '';
  String? _error;
  bool _saving = false;
  _PendingCreate? _pending;
  late Future<List<StockMovementRecord>> _history = _loadHistory();

  bool get _isNew => widget.existing == null;
  bool get _canEdit => _isNew || widget.isOwner;

  Future<List<StockMovementRecord>> _loadHistory() => _isNew
      ? Future.value(const [])
      : widget.ledgerRepository.listMovements(widget.accessToken, widget.existing!.id);

  @override
  void dispose() {
    _name.dispose();
    _sale.dispose();
    _purchase.dispose();
    _low.dispose();
    _opening.dispose();
    _barcode.dispose();
    super.dispose();
  }

  int? _money(String text) {
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return null;
    }
  }

  /// A quantity field as the wire's decimal string, '' as null; throws on junk.
  String? _qtyField(TextEditingController c) {
    final text = c.text.trim();
    if (text.isEmpty) return null;
    return milliToDecimalString(parseQuantityToMilli(text));
  }

  String _messageFor(Object e) {
    if (e is ApiException) {
      return switch (e.details['reason']) {
        'duplicate' => e.details['field'] == 'barcode'
            ? 'Yeh barcode kisi aur item par laga hai'
            : 'Is naam ka item pehle se hai',
        'has_stock' => 'Is item ka stock record ho chuka hai — unit ab nahi badal sakti',
        _ => e.messageHi,
      };
    }
    return 'Network se baat nahi ho payi. Dobara koshish karein — jo save ho chuka hai woh dobara nahi banega.';
  }

  /// Validates the form; returns the fields, or null after showing the error.
  Map<String, Object?>? _validated() {
    final name = _name.text.trim();
    final sale = _money(_sale.text.trim());
    final purchaseText = _purchase.text.trim();
    final purchase = purchaseText.isEmpty ? null : _money(purchaseText);
    String? low;
    String? opening;
    String? error;
    try {
      low = _qtyField(_low);
    } on QuantityError {
      error = 'Kam-stock alert sahi likhein, jaise 5 ya 2.5';
    }
    try {
      opening = _isNew ? _qtyField(_opening) : null;
    } on QuantityError {
      error = 'Opening stock sahi likhein, jaise 20 ya 2.5 (3 decimal tak)';
    }
    if (name.isEmpty) {
      error = 'Item ka naam likhein';
    } else if (name.length > 120) {
      error = 'Item ka naam 120 akshar se chhota rakhein';
    } else if (sale == null || sale <= 0) {
      error = 'Sahi sale price likhein, jaise 110 ya 110.50';
    } else if (purchaseText.isNotEmpty && (purchase == null || purchase < 0)) {
      error = 'Sahi purchase price likhein, ya khaali chhodein';
    }
    if (error != null) {
      setState(() => _error = error);
      return null;
    }
    return {
      'name': name,
      'unit': _unit,
      'sale_price_paise': sale,
      'purchase_price_paise': purchase,
      'low_stock_qty': low,
      'opening_stock_qty': opening,
      'barcode': _barcode.text.trim().isEmpty ? null : _barcode.text.trim(),
    };
  }

  Future<void> _save() async {
    final fields = _validated();
    if (fields == null) return;
    setState(() => _error = null);
    if (_isNew) {
      await _create(fields);
    } else {
      await _update(fields);
    }
  }

  Future<void> _create(Map<String, Object?> fields) async {
    // Reuse the frozen attempt (key and clock) while nothing changed: an
    // earlier try may have saved with only its response lost.
    final same = _pending != null && _pending!.fields.toString() == fields.toString();
    final pending = same ? _pending! : _PendingCreate(fields, DateTime.now(), businessDateNowIst());
    _pending = pending;

    final opening = fields['opening_stock_qty'] as String?;
    if (opening != null && decimalStringToMilli(opening) > 0) {
      // Opening stock is a record that can only be corrected later, never
      // edited: read it back first (CLAUDE.md rule 5, as D-042 for balances).
      final ok = await _confirm(
        'Yeh save hoga',
        '"${fields['name']}" — opening stock '
            '${formatQuantity(decimalStringToMilli(opening))}${_unit.isEmpty ? '' : ' $_unit'}, '
            'sale price ₹${formatPaiseAsRupees(fields['sale_price_paise'] as int)}.',
      );
      if (!ok) return;
    }
    await _run(() => widget.ledgerRepository.createProduct(
          accessToken: widget.accessToken,
          name: fields['name'] as String,
          unit: fields['unit'] as String,
          salePricePaise: fields['sale_price_paise'] as int,
          purchasePricePaise: fields['purchase_price_paise'] as int?,
          lowStockQty: fields['low_stock_qty'] as String?,
          openingStockQty: opening,
          barcode: fields['barcode'] as String?,
          occurredAt: pending.occurredAt,
          businessDate: pending.businessDate,
          idempotencyKey: pending.key,
        ));
  }

  Future<void> _update(Map<String, Object?> fields) async {
    final p = _product!;
    final lowMilli = fields['low_stock_qty'] == null ? null : decimalStringToMilli(fields['low_stock_qty'] as String);
    final oldLowMilli = p.lowStockQty == null ? null : decimalStringToMilli(p.lowStockQty!);
    // Only what actually changed is sent — and audited — field by field.
    final changes = <String, Object?>{
      if (fields['name'] != p.name) 'name': fields['name'],
      if (fields['unit'] != p.unit) 'unit': fields['unit'],
      if (fields['sale_price_paise'] != p.salePricePaise) 'sale_price_paise': fields['sale_price_paise'],
      if (fields['purchase_price_paise'] != p.purchasePricePaise)
        'purchase_price_paise': fields['purchase_price_paise'],
      if (lowMilli != oldLowMilli) 'low_stock_qty': fields['low_stock_qty'],
      if (fields['barcode'] != p.barcode) 'barcode': fields['barcode'],
    };
    if (changes.isEmpty) {
      widget.onBack();
      return;
    }
    await _run(() => widget.ledgerRepository.updateProduct(
          accessToken: widget.accessToken,
          productId: p.id,
          changes: changes,
        ));
  }

  Future<void> _run(Future<ProductRecord> Function() call) async {
    setState(() => _saving = true);
    try {
      await call();
      if (mounted) widget.onSaved();
    } catch (e) {
      if (mounted) setState(() => _error = _messageFor(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirm(String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Badlein')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Confirm & Save')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _archive() async {
    final ok = await _confirm(
      'Item hatayein?',
      '"${_product!.name}" Items list se hat jayega. Uski bikri aur stock ka hisaab record mein rahega.',
    );
    if (!ok) return;
    await _run(() => widget.ledgerRepository.updateProduct(
          accessToken: widget.accessToken,
          productId: _product!.id,
          changes: const {'archived': true},
        ));
  }

  Future<void> _adjust(String reason) async {
    final updated = await showModalBottomSheet<ProductRecord>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _StockAdjustSheet(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        product: _product!,
        reason: reason,
      ),
    );
    if (updated != null && mounted) {
      setState(() {
        _product = updated;
        _history = _loadHistory();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Stock save hua: ${stockLabel(updated)}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    const gap = SizedBox(height: BahiSpacing.sm + 4);
    final p = _product;
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(icon: Icons.arrow_back_ios_new_rounded, busy: _saving, onBack: widget.onBack),
        title: Text(_isNew ? 'Add New Item' : (_canEdit ? 'Edit Item' : 'Item')),
        actions: [
          if (_isNew)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilledButton.icon(
                onPressed: _saving ? null : _speak,
                icon: const Icon(Icons.mic_rounded),
                label: const Text('Bolkar'),
              ),
            ),
          if (!_isNew && widget.isOwner)
            IconButton(icon: const Icon(Icons.archive_outlined), tooltip: 'Hatayein', onPressed: _saving ? null : _archive),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          if (!_canEdit)
            Container(
              margin: const EdgeInsets.only(bottom: BahiSpacing.md),
              padding: const EdgeInsets.all(BahiSpacing.md),
              decoration: BoxDecoration(
                color: BahiColors.attention.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Text(
                'Item ka naam, daam ya stock badalna sirf owner kar sakte hain.',
                style: TextStyle(fontSize: 15, color: BahiColors.ink),
              ),
            ),
          BahiLabeledField(label: 'Item name', controller: _name, hint: 'Jaise: Basmati Rice', readOnly: !_canEdit),
          gap,
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(BahiSpacing.md + 4, 10, BahiSpacing.md, 6),
              child: DropdownButtonFormField<String>(
                initialValue: _unit,
                decoration: const InputDecoration(
                  labelText: 'UNIT',
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                ),
                items: [
                  for (final u in kUnitOptions) DropdownMenuItem(value: u, child: Text(unitDisplayName(u))),
                ],
                onChanged: _canEdit ? (u) => setState(() => _unit = u ?? '') : null,
              ),
            ),
          ),
          gap,
          BahiLabeledField(
            label: 'Sale price (₹)${_unit.isEmpty ? '' : ' per $_unit'}',
            controller: _sale,
            hint: '0.00',
            readOnly: !_canEdit,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(
            label: 'Purchase price (₹) — optional',
            controller: _purchase,
            hint: 'Pata na ho to khaali chhodein',
            readOnly: !_canEdit,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(
            label: 'Kam-stock alert — optional',
            controller: _low,
            hint: 'Itna ya kam bache to yaad dilayein',
            readOnly: !_canEdit,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(
            label: 'Barcode — optional',
            controller: _barcode,
            hint: 'Scan karein ya number likhein',
            readOnly: !_canEdit,
            maxLength: 64,
            trailing: _canEdit
                ? IconButton(
                    tooltip: 'Barcode scan',
                    icon: const Icon(Icons.qr_code_scanner_rounded),
                    onPressed: _saving ? null : _scanCode,
                  )
                : null,
          ),
          if (_isNew) ...[
            gap,
            BahiLabeledField(
              label: 'Opening stock — optional',
              controller: _opening,
              hint: 'Abhi dukaan mein kitna hai',
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
            ),
          ],
          if (p != null) ...[
            const SizedBox(height: BahiSpacing.lg),
            _StockPanel(
              product: p,
              history: _history,
              canAdjust: widget.isOwner && !_saving,
              onCount: () => _adjust('CORRECTION'),
              onDamage: () => _adjust('DAMAGE'),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: BahiSpacing.md),
            Text(_error!, style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16)),
          ],
        ],
      ),
      bottomNavigationBar: _canEdit
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.md),
                child: _saving
                    ? const Center(heightFactor: 1.5, child: CircularProgressIndicator())
                    : BahiPill(
                        label: 'Save',
                        icon: Icons.check_rounded,
                        style: BahiPillStyle.filled,
                        expand: true,
                        onPressed: _save,
                      ),
              ),
            )
          : null,
    );
  }
}

/// Current stock, the owner's two ways to change it, and the item's history.
class _StockPanel extends StatelessWidget {
  const _StockPanel({
    required this.product,
    required this.history,
    required this.canAdjust,
    required this.onCount,
    required this.onDamage,
  });

  final ProductRecord product;
  final Future<List<StockMovementRecord>> history;
  final bool canAdjust;
  final VoidCallback onCount;
  final VoidCallback onDamage;

  static String _reason(String r) => switch (r) {
        'OPENING' => 'Opening stock',
        'SALE' => 'Bikri',
        'PURCHASE' => 'Kharid',
        'DAMAGE' => 'Kharab / nuksaan',
        'CORRECTION' => 'Ginti se theek',
        _ => r,
      };

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md + 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(child: Text('Stock', style: TextStyle(fontSize: 16, color: BahiColors.muted))),
                Text(
                  stockLabel(product),
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    color: product.isNegative ? BahiColors.moneyOut : (product.isLow ? BahiColors.attention : null),
                  ),
                ),
              ],
            ),
            if (product.isNegative)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'Jitna record tha usse zyada bika hai — ginti karke stock theek karein.',
                  style: TextStyle(fontSize: 14, color: BahiColors.moneyOut),
                ),
              ),
            if (canAdjust) ...[
              const SizedBox(height: BahiSpacing.md),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onCount,
                      icon: const Icon(Icons.fact_check_outlined),
                      label: const Text('Ginti karein'),
                    ),
                  ),
                  const SizedBox(width: BahiSpacing.sm),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onDamage,
                      icon: const Icon(Icons.broken_image_outlined),
                      label: const Text('Kharab / nuksaan'),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: BahiSpacing.md),
            const Text('Stock history', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            FutureBuilder<List<StockMovementRecord>>(
              future: history,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator());
                }
                if (snapshot.hasError) {
                  return const Text('History load nahi hui.', style: TextStyle(color: BahiColors.moneyOut));
                }
                final moves = snapshot.data!;
                if (moves.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text('Abhi koi entry nahi.', style: TextStyle(color: BahiColors.muted)),
                  );
                }
                return Column(
                  children: [
                    for (final m in moves.take(20))
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(_reason(m.reason)),
                        subtitle: Text(
                          [formatBusinessDate(DateTime.parse(m.businessDate)), ?m.note].join(' · '),
                        ),
                        trailing: Text(
                          '${m.qtyBase.startsWith('-') ? '' : '+'}${stockLabel(product, m.qtyBase)}',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: m.qtyBase.startsWith('-') ? BahiColors.moneyOut : BahiColors.moneyIn,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Record a damage (quantity lost) or a physical count, read back first.
class _StockAdjustSheet extends StatefulWidget {
  const _StockAdjustSheet({
    required this.ledgerRepository,
    required this.accessToken,
    required this.product,
    required this.reason,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final ProductRecord product;

  /// 'DAMAGE' or 'CORRECTION'.
  final String reason;

  @override
  State<_StockAdjustSheet> createState() => _StockAdjustSheetState();
}

class _StockAdjustSheetState extends State<_StockAdjustSheet> {
  final _qty = TextEditingController();
  final _note = TextEditingController();
  bool _confirming = false;
  bool _saving = false;
  String? _error;
  // Frozen at the read-back, reused for a retry of the same entry.
  String? _key;
  DateTime? _occurredAt;
  String? _frozen;

  bool get _isCount => widget.reason == 'CORRECTION';

  @override
  void dispose() {
    _qty.dispose();
    _note.dispose();
    super.dispose();
  }

  int? _milli() {
    try {
      return parseQuantityToMilli(_qty.text.trim());
    } on QuantityError {
      return null;
    }
  }

  void _review() {
    final milli = _milli();
    final stock = decimalStringToMilli(widget.product.stockQty);
    String? error;
    if (milli == null || (!_isCount && milli <= 0)) {
      error = 'Sahi matra likhein, jaise 2 ya 1.5 (3 decimal tak)';
    } else if (_isCount && milli == stock) {
      error = 'Ginti abhi ke stock jitni hi hai — kuch badalna nahi hai';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    final snapshot = '${_qty.text.trim()}|${_note.text.trim()}';
    if (snapshot != _frozen) {
      _frozen = snapshot;
      _key = newIdempotencyKey();
      _occurredAt = DateTime.now();
    }
    setState(() {
      _error = null;
      _confirming = true;
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final qty = milliToDecimalString(_milli()!);
    final note = _note.text.trim();
    try {
      final (_, product) = await widget.ledgerRepository.adjustStock(
        accessToken: widget.accessToken,
        productId: widget.product.id,
        reason: widget.reason,
        qty: _isCount ? null : qty,
        countedQty: _isCount ? qty : null,
        note: note.isEmpty ? null : note,
        occurredAt: _occurredAt!,
        businessDate: businessDateNowIst(),
        idempotencyKey: _key!,
      );
      if (mounted) Navigator.pop(context, product);
    } on ApiException catch (e) {
      setState(() => _error = e.details['reason'] == 'matches_stock'
          ? 'Stock pehle se itna hi hai — kuch badalna nahi tha'
          : e.messageHi);
    } catch (_) {
      setState(() => _error = 'Network se baat nahi ho payi. Dobara Confirm dabayein — entry dobara nahi banegi.');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final milli = _milli() ?? 0;
    final stock = decimalStringToMilli(p.stockQty);
    final after = _isCount ? milli : stock - milli;
    final unit = p.unit.isEmpty ? '' : ' ${p.unit}';
    String q(int m) => '${formatQuantity(m)}$unit';

    return PopScope<Object?>(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _isCount ? 'Ginti se stock theek karein' : 'Kharab / nuksaan likhein',
                  style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text('${p.name} · abhi ${q(stock)}', style: const TextStyle(fontSize: 16, color: BahiColors.muted)),
                const SizedBox(height: BahiSpacing.md),
                if (!_confirming) ...[
                  TextField(
                    controller: _qty,
                    autofocus: true,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: _isCount ? 'Ginti mein kitna mila' : 'Kitna kharab hua'),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: BahiSpacing.sm),
                  TextField(
                    controller: _note,
                    maxLength: 500,
                    decoration: const InputDecoration(labelText: 'Note — optional', counterText: ''),
                  ),
                ] else
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(BahiSpacing.md),
                      child: Text(
                        _isCount
                            ? 'Yeh save hoga: ginti ${q(milli)}. Stock ${q(stock)} se ${q(after)} ho jayega.'
                            : 'Yeh save hoga: ${q(milli)} kharab. Stock ${q(stock)} se ${q(after)} ho jayega.',
                        style: const TextStyle(fontSize: 17),
                      ),
                    ),
                  ),
                if (_confirming)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text(
                      'Stock ki entry pakki hoti hai — galti ho to nayi ginti se theek hoti hai.',
                      style: TextStyle(fontSize: 13, color: BahiColors.muted),
                    ),
                  ),
                if (_error != null) ...[
                  const SizedBox(height: BahiSpacing.sm),
                  Text(_error!, style: const TextStyle(color: BahiColors.moneyOut, fontSize: 15)),
                ],
                const SizedBox(height: BahiSpacing.md),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _saving
                            ? null
                            : () => _confirming ? setState(() => _confirming = false) : Navigator.pop(context),
                        child: Text(_confirming ? 'Badlein' : 'Cancel'),
                      ),
                    ),
                    const SizedBox(width: BahiSpacing.md),
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(backgroundColor: BahiColors.brand, foregroundColor: Colors.white),
                        onPressed: _saving ? null : (_confirming ? _save : _review),
                        child: _saving
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : Text(_confirming ? 'Confirm & Save' : 'Aage Dekhein'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
