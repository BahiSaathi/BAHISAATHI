import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// One line on a purchase: always an item (D-050), quantity in its unit.
class _PurchaseLine {
  const _PurchaseLine(this.product, this.qtyMilli, this.unitCostPaise);
  final ProductRecord product;
  final int qtyMilli;
  final int unitCostPaise;

  /// A preview with the server's own rule (half-up at the line); the server
  /// recomputes it and its figure is what is stored.
  int get amountPaise => lineAmountPaise(qtyMilli, unitCostPaise);

  String get qtyLabel => product.unit.isEmpty
      ? formatQuantity(qtyMilli)
      : '${formatQuantity(qtyMilli)} ${product.unit}';

  PurchaseLineInput toInput() => PurchaseLineInput(
    productId: product.id,
    qtyBase: milliToDecimalString(qtyMilli),
    unitCostPaise: unitCostPaise,
  );
}

/// Record stock bought from a supplier (F4): ONE `POST /v1/purchases`.
///
/// Every line is an item, so it adds stock with its real cost and feeds the
/// item's weighted-average cost. What is paid now leaves the till as cash or
/// digital; the rest is owed to the supplier (which needs a supplier). The
/// whole bill is read back before anything is sent (CLAUDE.md rule 5), and
/// the attempt — key and clock — is frozen so a retry after a lost response
/// is replayed, never recorded twice. Both roles may record a purchase.
class PurchaseScreen extends StatefulWidget {
  const PurchaseScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final ValueChanged<PurchaseRecord> onSaved;
  final VoidCallback onBack;

  @override
  State<PurchaseScreen> createState() => _PurchaseScreenState();
}

class _PurchaseScreenState extends State<PurchaseScreen> {
  late final Future<List<SupplierRecord>> _suppliers = widget.ledgerRepository
      .listSuppliers(widget.accessToken);
  late final Future<List<ProductRecord>> _products = widget.ledgerRepository
      .listProducts(widget.accessToken);

  SupplierRecord? _supplier;
  final _billNo = TextEditingController();
  final _paid = TextEditingController();
  final _note = TextEditingController();
  String _method = 'CASH';
  final List<_PurchaseLine> _lines = [];
  String? _error;
  bool _saving = false;

  // The frozen attempt: what was confirmed, its key and its clock reading.
  String? _frozen;
  String? _key;
  DateTime? _occurredAt;
  String? _businessDate;

  @override
  void dispose() {
    _billNo.dispose();
    _paid.dispose();
    _note.dispose();
    super.dispose();
  }

  int get _total => _lines.fold(0, (sum, l) => sum + l.amountPaise);

  int? get _paidPaise {
    final text = _paid.text.trim();
    if (text.isEmpty) return 0;
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return null;
    }
  }

  Future<void> _addLine() async {
    final products = await _products.catchError((_) => const <ProductRecord>[]);
    if (!mounted) return;
    if (products.isEmpty) {
      setState(
        () => _error =
            'Pehle Items mein item jodein — kharid sirf items ki hoti hai.',
      );
      return;
    }
    final line = await showModalBottomSheet<_PurchaseLine>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _PurchaseLineSheet(products: products),
    );
    if (line != null && mounted) {
      setState(() {
        _lines.add(line);
        _error = null;
      });
    }
  }

  Future<void> _save() async {
    final paid = _paidPaise;
    final total = _total;
    String? error;
    if (_lines.isEmpty) {
      error = 'Kam se kam ek item jodein';
    } else if (total <= 0) {
      error = 'Total 0 se zyada hona chahiye';
    } else if (paid == null || paid < 0) {
      error = 'Sahi rashi likhein, jaise 500 ya 500.50';
    } else if (paid > total) {
      error = 'Abhi diya gaya, total se zyada nahi ho sakta';
    } else if (paid < total && _supplier == null) {
      error = 'Udhaar (baaki) ke liye supplier chunein';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    final note = _note.text.trim();
    final billNo = _billNo.text.trim();
    final snapshot = [
      _supplier?.id,
      billNo,
      for (final l in _lines)
        '${l.product.id}:${l.qtyMilli}:${l.unitCostPaise}',
      paid,
      _method,
      note,
    ].join('|');
    if (snapshot != _frozen) {
      _frozen = snapshot;
      _key = newIdempotencyKey();
      _occurredAt = DateTime.now();
      _businessDate = businessDateNowIst();
    }

    final credit = total - paid!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Yeh save hoga'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _supplier == null
                    ? 'Bina supplier ki kharid'
                    : 'Supplier: ${_supplier!.name}',
              ),
              const SizedBox(height: 8),
              for (final l in _lines)
                Text(
                  '${l.product.name} · ${l.qtyLabel} × ₹${formatPaiseAsRupees(l.unitCostPaise)} '
                  '= ₹${formatPaiseAsRupees(l.amountPaise)}',
                ),
              const Divider(),
              Text(
                'Total: ₹${formatPaiseAsRupees(total)}',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              if (paid > 0)
                Text(
                  'Abhi diya (${_method == 'CASH' ? 'Cash' : 'Digital'}): ₹${formatPaiseAsRupees(paid)}',
                ),
              if (credit > 0)
                Text('Supplier ko dena baaki: ₹${formatPaiseAsRupees(credit)}'),
              const SizedBox(height: 8),
              const Text(
                'Stock badhega aur kharid ki entry pakki hogi.',
                style: TextStyle(fontSize: 13, color: BahiColors.muted),
              ),
            ],
          ),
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
      final saved = await widget.ledgerRepository.createPurchase(
        accessToken: widget.accessToken,
        supplierId: _supplier?.id,
        supplierBillNo: billNo.isEmpty ? null : billNo,
        lines: [for (final l in _lines) l.toInput()],
        cashPaise: _method == 'CASH' ? paid : 0,
        digitalPaise: _method == 'DIGITAL' ? paid : 0,
        note: note.isEmpty ? null : note,
        occurredAt: _occurredAt!,
        businessDate: _businessDate!,
        idempotencyKey: _key!,
      );
      if (mounted) widget.onSaved(saved);
    } on ApiException catch (e) {
      if (mounted) {
        setState(
          () => _error = e.code == 'IDEMPOTENCY_CONFLICT'
              ? 'Yeh entry pehle se alag jaankari ke saath save hai. Dobara koshish karein.'
              : e.messageHi,
        );
      }
    } on PendingMoneyWriteRecovered<PurchaseRecord> catch (e) {
      if (mounted) widget.onSaved(e.result);
    } on PendingMoneyWriteBlocked catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Network se baat nahi ho payi. Dobara Save dabayein — '
              'agar kharid save ho chuki hai to dobara nahi banegi.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final paid = _paidPaise;
    final total = _total;
    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(
          icon: Icons.arrow_back_ios_new_rounded,
          busy: _saving,
          onBack: widget.onBack,
        ),
        title: const Text('Purchase'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          FutureBuilder<List<SupplierRecord>>(
            future: _suppliers,
            builder: (context, snapshot) {
              final suppliers = snapshot.data ?? const <SupplierRecord>[];
              return DropdownButtonFormField<String?>(
                initialValue: _supplier?.id,
                decoration: InputDecoration(
                  labelText: 'Supplier',
                  helperText: snapshot.hasError
                      ? 'Suppliers load nahi hue'
                      : null,
                ),
                items: [
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('Bina supplier (pura abhi diya)'),
                  ),
                  for (final s in suppliers)
                    DropdownMenuItem<String?>(
                      value: s.id,
                      // No dues for a helper (counter view, F7.4): the name only.
                      child: Text(
                        s.balancePaise == null || s.balancePaise == 0
                            ? s.name
                            : '${s.name} · dena ₹${formatPaiseAsRupees(s.balancePaise!)}',
                      ),
                    ),
                ],
                onChanged: (id) => setState(() {
                  _supplier = suppliers.where((s) => s.id == id).firstOrNull;
                  _error = null;
                }),
              );
            },
          ),
          const SizedBox(height: BahiSpacing.sm),
          TextField(
            controller: _billNo,
            maxLength: 40,
            decoration: const InputDecoration(
              labelText: 'Supplier ka bill no. — optional',
              counterText: '',
            ),
          ),
          const SizedBox(height: BahiSpacing.md),
          Card(
            child: Column(
              children: [
                for (var i = 0; i < _lines.length; i++) ...[
                  ListTile(
                    title: Text(
                      _lines[i].product.name,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(
                      '${_lines[i].qtyLabel} × ₹${formatPaiseAsRupees(_lines[i].unitCostPaise)}',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '₹${formatPaiseAsRupees(_lines[i].amountPaise)}',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Hatayein',
                          icon: const Icon(Icons.close),
                          onPressed: _saving
                              ? null
                              : () => setState(() => _lines.removeAt(i)),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: BahiColors.cardBorder),
                ],
                TextButton(
                  onPressed: _saving ? null : _addLine,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 10),
                    child: Text(
                      '+ Item jodein',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: BahiSpacing.md),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Total',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ),
              Text(
                '₹${formatPaiseAsRupees(total)}',
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: BahiSpacing.sm),
          TextField(
            controller: _paid,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              labelText: 'Abhi diya (₹)',
              hintText: '0 — sab udhaar',
            ),
          ),
          const SizedBox(height: BahiSpacing.sm),
          BahiSegmentedPills<String>(
            options: const {'CASH': 'Cash', 'DIGITAL': 'Digital / UPI'},
            selected: _method,
            onChanged: (m) => setState(() => _method = m),
          ),
          const SizedBox(height: BahiSpacing.sm),
          if (paid != null && paid <= total && total > 0)
            Text(
              'Supplier ko dena baaki: ₹${formatPaiseAsRupees(total - paid)}',
              style: const TextStyle(
                fontSize: 16,
                color: BahiColors.moneyOut,
                fontWeight: FontWeight.w600,
              ),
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
              style: const TextStyle(color: BahiColors.moneyOut, fontSize: 15),
            ),
          ],
        ],
      ),
      bottomNavigationBar: SafeArea(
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

/// Pick an item, how much came in, and what one unit cost.
class _PurchaseLineSheet extends StatefulWidget {
  const _PurchaseLineSheet({required this.products});
  final List<ProductRecord> products;

  @override
  State<_PurchaseLineSheet> createState() => _PurchaseLineSheetState();
}

class _PurchaseLineSheetState extends State<_PurchaseLineSheet> {
  ProductRecord? _product;
  final _qty = TextEditingController();
  final _cost = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _qty.dispose();
    _cost.dispose();
    super.dispose();
  }

  void _submit() {
    int? qty;
    int? cost;
    try {
      qty = parseQuantityToMilli(_qty.text.trim());
    } on QuantityError {
      qty = null;
    }
    try {
      cost = parseRupeesToPaise(_cost.text.trim());
    } on MoneyError {
      cost = null;
    }
    String? error;
    if (_product == null) {
      error = 'Item chunein';
    } else if (qty == null || qty <= 0) {
      error = 'Matra sahi likhein, jaise 10 ya 2.5 (3 decimal tak)';
    } else if (cost == null || cost < 0) {
      error = 'Ek unit ki kimat likhein, jaise 90 ya 90.50';
    } else {
      try {
        lineAmountPaise(qty, cost);
      } on QuantityError {
        error = 'Matra × kimat bahut bada hai';
      }
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, _PurchaseLine(_product!, qty!, cost!));
  }

  @override
  Widget build(BuildContext context) {
    final unit = _product?.unit ?? '';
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
            const Text(
              'Kharida gaya item',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: BahiSpacing.md),
            DropdownButtonFormField<String>(
              initialValue: _product?.id,
              decoration: const InputDecoration(labelText: 'Item'),
              items: [
                for (final p in widget.products)
                  DropdownMenuItem(value: p.id, child: Text(p.name)),
              ],
              onChanged: (id) => setState(() {
                _product = widget.products.firstWhere((p) => p.id == id);
                if (_cost.text.trim().isEmpty &&
                    _product!.purchasePricePaise != null) {
                  _cost.text = formatPaiseAsRupees(
                    _product!.purchasePricePaise!,
                  );
                }
              }),
            ),
            const SizedBox(height: BahiSpacing.md),
            TextField(
              controller: _qty,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: unit.isEmpty ? 'Matra' : 'Matra ($unit)',
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            TextField(
              controller: _cost,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: unit.isEmpty
                    ? 'Kimat (₹ per unit)'
                    : 'Kimat (₹ per $unit)',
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
            const SizedBox(height: BahiSpacing.md),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: BahiColors.brand,
                foregroundColor: Colors.white,
              ),
              onPressed: _submit,
              child: const Text('Jodein'),
            ),
          ],
        ),
      ),
    );
  }
}
