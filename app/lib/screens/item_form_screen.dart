import 'package:material_ui/material_ui.dart';

import '../core/items_store.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';

/// Add or edit one row in the session-local [ItemsStore]. No items backend
/// exists yet, so this writes only to that in-memory store.
class ItemFormScreen extends StatefulWidget {
  const ItemFormScreen({
    super.key,
    required this.itemsStore,
    this.existing,
    required this.onSaved,
    required this.onBack,
  });

  final ItemsStore itemsStore;

  /// Non-null when editing an existing item rather than adding one.
  final Item? existing;

  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<ItemFormScreen> createState() => _ItemFormScreenState();
}

class _ItemFormScreenState extends State<ItemFormScreen> {
  final _formKey = GlobalKey<FormState>();
  late final _nameController = TextEditingController(text: widget.existing?.name);
  late final _rateController = TextEditingController(
    text: widget.existing != null ? formatPaiseAsRupees(widget.existing!.ratePaise) : '',
  );
  late final _stockController =
      TextEditingController(text: widget.existing?.stockQty.toString() ?? '0');

  @override
  void dispose() {
    _nameController.dispose();
    _rateController.dispose();
    _stockController.dispose();
    super.dispose();
  }

  void _save() {
    if (!_formKey.currentState!.validate()) return;
    final name = _nameController.text.trim();
    final ratePaise = parseRupeesToPaise(_rateController.text.trim());
    final stockQty = int.parse(_stockController.text.trim());

    final existing = widget.existing;
    if (existing != null) {
      widget.itemsStore.update(existing.copyWith(name: name, ratePaise: ratePaise, stockQty: stockQty));
    } else {
      widget.itemsStore.add(name: name, ratePaise: ratePaise, stockQty: stockQty);
    }
    widget.onSaved();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(
        title: widget.existing != null ? 'Item Edit Karein' : 'Naya Item',
        onBack: widget.onBack,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _nameController,
                decoration: const InputDecoration(labelText: 'Item ka naam'),
                textCapitalization: TextCapitalization.words,
                validator: (v) => (v == null || v.trim().isEmpty) ? 'Item ka naam likhein' : null,
              ),
              const SizedBox(height: BahiSpacing.md),
              TextFormField(
                controller: _rateController,
                decoration: const InputDecoration(labelText: 'Rate (₹)'),
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                validator: (v) {
                  final text = (v ?? '').trim();
                  if (text.isEmpty) return 'Rate likhein';
                  try {
                    if (parseRupeesToPaise(text) < 0) return 'Rate 0 ya usse zyada likhein';
                  } on MoneyError {
                    return 'Sahi rate likhein, jaise 50 ya 50.50';
                  }
                  return null;
                },
              ),
              const SizedBox(height: BahiSpacing.md),
              TextFormField(
                controller: _stockController,
                decoration: const InputDecoration(labelText: 'Stock quantity'),
                keyboardType: TextInputType.number,
                validator: (v) {
                  final parsed = int.tryParse((v ?? '').trim());
                  if (parsed == null || parsed < 0) return 'Sahi quantity likhein';
                  return null;
                },
              ),
              const SizedBox(height: BahiSpacing.lg),
              ElevatedButton(onPressed: _save, child: const Text('Save')),
            ],
          ),
        ),
      ),
    );
  }
}
