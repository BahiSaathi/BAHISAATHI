import 'package:material_ui/material_ui.dart';

import '../core/supplier_store.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';
import '../widgets/bahi_entity_row.dart';

/// Suppliers sub-tab of Parties. No supplier backend exists yet, so this is
/// a session-local list backed by [SupplierStore] — fully interactive, per
/// the owner's scope decision for this UI-only phase.
class SuppliersTab extends StatefulWidget {
  const SuppliersTab({super.key, required this.supplierStore});

  final SupplierStore supplierStore;

  @override
  State<SuppliersTab> createState() => _SuppliersTabState();
}

class _SuppliersTabState extends State<SuppliersTab> {
  @override
  void initState() {
    super.initState();
    widget.supplierStore.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.supplierStore.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() => setState(() {});

  void _addSupplier() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => _AddSupplierScreen(
        supplierStore: widget.supplierStore,
        onSaved: () => Navigator.pop(context),
        onBack: () => Navigator.pop(context),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final suppliers = widget.supplierStore.suppliers;
    return Scaffold(
      body: suppliers.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Text(
                  'Abhi koi supplier nahi hai.',
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(
                BahiSpacing.md,
                BahiSpacing.md,
                BahiSpacing.md,
                BahiSpacing.xl * 2,
              ),
              itemCount: suppliers.length,
              separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
              itemBuilder: (context, index) {
                final supplier = suppliers[index];
                return BahiEntityRow(
                  title: supplier.name,
                  subtitle: supplier.phone,
                  amountPaise: supplier.balancePaise,
                  positiveLabel: 'Aapko dena hoga',
                  negativeLabel: 'Aapko milega',
                );
              },
            ),
      floatingActionButton: FloatingActionButton(
        onPressed: _addSupplier,
        tooltip: 'Naya Supplier',
        child: const Icon(Icons.person_add),
      ),
    );
  }
}

class _AddSupplierScreen extends StatefulWidget {
  const _AddSupplierScreen({
    required this.supplierStore,
    required this.onSaved,
    required this.onBack,
  });

  final SupplierStore supplierStore;
  final VoidCallback onSaved;
  final VoidCallback onBack;

  @override
  State<_AddSupplierScreen> createState() => _AddSupplierScreenState();
}

class _AddSupplierScreenState extends State<_AddSupplierScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    super.dispose();
  }

  void _save() {
    if (!_formKey.currentState!.validate()) return;
    final phone = _phoneController.text.trim();
    widget.supplierStore.add(
      name: _nameController.text.trim(),
      phone: phone.isEmpty ? null : phone,
    );
    widget.onSaved();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(title: 'Naya Supplier', onBack: widget.onBack),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _nameController,
                decoration: const InputDecoration(labelText: 'Supplier ka naam'),
                textCapitalization: TextCapitalization.words,
                validator: (v) => (v == null || v.trim().isEmpty) ? 'Naam likhein' : null,
              ),
              const SizedBox(height: BahiSpacing.md),
              TextFormField(
                controller: _phoneController,
                decoration: const InputDecoration(labelText: 'Mobile number (optional)'),
                keyboardType: TextInputType.phone,
                maxLength: 10,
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
