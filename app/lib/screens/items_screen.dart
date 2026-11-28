import 'package:material_ui/material_ui.dart';

import '../core/items_store.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import 'item_form_screen.dart';

/// The Items tab: a session-local inventory list backed by [ItemsStore].
/// No items/inventory backend exists yet (confirmed against the current
/// 12-endpoint API surface) — this is a fully interactive UI-only screen for
/// this phase, per the owner's explicit scope decision.
class ItemsScreen extends StatefulWidget {
  const ItemsScreen({super.key, required this.itemsStore});

  final ItemsStore itemsStore;

  @override
  State<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends State<ItemsScreen> {
  @override
  void initState() {
    super.initState();
    widget.itemsStore.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.itemsStore.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() => setState(() {});

  void _openForm({Item? existing}) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ItemFormScreen(
        itemsStore: widget.itemsStore,
        existing: existing,
        onSaved: () => Navigator.pop(context),
        onBack: () => Navigator.pop(context),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.itemsStore.items;
    return Scaffold(
      appBar: AppBar(title: const Text('Items')),
      body: items.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Text(
                  'Abhi koi item nahi hai.\n+ dabayein naya item jodne ke liye.',
                  textAlign: TextAlign.center,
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
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
              itemBuilder: (context, index) {
                final item = items[index];
                final lowStock = item.stockQty <= 5;
                return Card(
                  child: ListTile(
                    title: Text(item.name),
                    subtitle: Text(
                      'Stock: ${item.stockQty}',
                      style: TextStyle(color: lowStock ? BahiColors.attention : Colors.black54),
                    ),
                    trailing: Text(
                      '₹${formatPaiseAsRupees(item.ratePaise)}',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                    onTap: () => _openForm(existing: item),
                  ),
                );
              },
            ),
      floatingActionButton: FloatingActionButton(
        onPressed: _openForm,
        tooltip: 'Naya Item',
        child: const Icon(Icons.add),
      ),
    );
  }
}
