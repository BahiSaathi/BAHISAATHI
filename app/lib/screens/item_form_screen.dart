import 'package:material_ui/material_ui.dart';

import '../core/items_store.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// Add or edit one item in the session-local [ItemsStore]. Purchase price
/// is optional and stays "unknown" (never zero) when left blank, so a profit
/// figure can't later be computed against a cost nobody entered.
class ItemFormScreen extends StatefulWidget {
  const ItemFormScreen({
    super.key,
    required this.itemsStore,
    this.existing,
    required this.onSaved,
    required this.onBack,
  });

  final ItemsStore itemsStore;
  final Item? existing;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<ItemFormScreen> createState() => _ItemFormScreenState();
}

class _ItemFormScreenState extends State<ItemFormScreen> {
  late final _name = TextEditingController(text: widget.existing?.name);
  late final _sale = TextEditingController(
    text: widget.existing == null ? '' : formatPaiseAsRupees(widget.existing!.salePricePaise),
  );
  late final _purchase = TextEditingController(
    text: widget.existing?.purchasePricePaise == null
        ? ''
        : formatPaiseAsRupees(widget.existing!.purchasePricePaise!),
  );
  late final _stock = TextEditingController(
    text: widget.existing == null ? '' : formatQuantity(widget.existing!.stockMilli),
  );
  late String _unit = widget.existing?.unit ?? '';
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _sale.dispose();
    _purchase.dispose();
    _stock.dispose();
    super.dispose();
  }

  int? _money(String text) {
    try {
      return parseRupeesToPaise(text);
    } on MoneyError {
      return null;
    }
  }

  void _save() {
    final name = _name.text.trim();
    final sale = _money(_sale.text.trim());
    final purchaseText = _purchase.text.trim();
    final purchase = purchaseText.isEmpty ? null : _money(purchaseText);
    final stockText = _stock.text.trim();
    int? stock;
    try {
      stock = stockText.isEmpty ? 0 : parseQuantityToMilli(stockText, allowNegative: true);
    } on QuantityError {
      stock = null;
    }

    String? error;
    final duplicate = widget.itemsStore.findByName(name);
    if (name.isEmpty) {
      error = 'Item ka naam likhein';
    } else if (duplicate != null && duplicate.id != widget.existing?.id) {
      error = '"$name" naam ka item pehle se hai';
    } else if (sale == null || sale <= 0) {
      error = 'Sahi sale price likhein, jaise 110 ya 110.50';
    } else if (purchaseText.isNotEmpty && (purchase == null || purchase < 0)) {
      error = 'Sahi purchase price likhein, ya khaali chhodein';
    } else if (stock == null || (widget.existing == null && stock < 0)) {
      error = 'Stock sahi likhein, jaise 20 ya 2.5 (3 decimal tak)';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }

    final existing = widget.existing;
    if (existing != null) {
      widget.itemsStore.update(existing.copyWith(
        name: name,
        salePricePaise: sale,
        purchasePricePaise: purchase,
        clearPurchasePrice: purchase == null,
        stockMilli: stock,
        unit: _unit,
      ));
    } else {
      widget.itemsStore.add(
        name: name,
        salePricePaise: sale!,
        purchasePricePaise: purchase,
        stockMilli: stock!,
        unit: _unit,
      );
    }
    widget.onSaved();
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Item hatayein?'),
        content: Text('"${widget.existing!.name}" list se hat jayega.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Nahi')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Haan, hatayein')),
        ],
      ),
    );
    if (confirmed == true) {
      widget.itemsStore.remove(widget.existing!.id);
      widget.onSaved();
    }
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
        title: Text(widget.existing != null ? 'Edit Item' : 'Add New Item'),
        actions: [
          if (widget.existing != null)
            IconButton(icon: const Icon(Icons.delete_outline), tooltip: 'Hatayein', onPressed: _delete),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(BahiSpacing.md),
        children: [
          BahiLabeledField(label: 'Item name', controller: _name, hint: 'Jaise: Basmati Rice'),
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
                onChanged: (u) => setState(() => _unit = u ?? ''),
              ),
            ),
          ),
          gap,
          BahiLabeledField(
            label: 'Sale price (₹)',
            controller: _sale,
            hint: '0.00',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(
            label: 'Purchase price (₹) — optional',
            controller: _purchase,
            hint: 'Pata na ho to khaali chhodein',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
          ),
          gap,
          BahiLabeledField(
            label: widget.existing == null ? 'Opening stock' : 'Stock',
            controller: _stock,
            hint: '0',
            keyboardType: TextInputType.numberWithOptions(signed: widget.existing != null, decimal: true),
          ),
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
