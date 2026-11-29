import 'package:material_ui/material_ui.dart';

import '../core/items_store.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';
import 'item_form_screen.dart';

/// The Items tab, as the reference: search, then one card per item with
/// Sale Price, Purchase Price and Stock. Stock that has gone below zero
/// (sold more than was ever entered) shows in red rather than being
/// blocked — CLAUDE.md: negative stock is allowed and flagged.
///
/// No inventory backend exists yet, so the list is session-local; selling an
/// item on New Sale adds it here and takes the quantity out of stock.
class ItemsScreen extends StatefulWidget {
  const ItemsScreen({super.key, required this.itemsStore});

  final ItemsStore itemsStore;

  @override
  State<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends State<ItemsScreen> {
  String _query = '';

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
    final q = _query.trim().toLowerCase();
    final all = widget.itemsStore.items;
    final items = q.isEmpty ? all : all.where((i) => i.name.toLowerCase().contains(q)).toList();

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.sm, 0),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('Items', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
                  ),
                  BahiPill(
                    label: 'Import',
                    icon: Icons.cloud_upload_outlined,
                    dense: true,
                    onPressed: () => showComingSoon(context, 'Items import karna'),
                  ),
                  _ExportButtons(onTap: (what) => showComingSoon(context, '$what export')),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: BahiSearchField(hint: 'Search by name', onChanged: (v) => setState(() => _query = v)),
            ),
            Expanded(
              child: all.isEmpty
                  ? const _EmptyItems()
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(BahiSpacing.md, 0, BahiSpacing.md, 120),
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm + 4),
                      itemBuilder: (context, index) => _ItemCard(
                        item: items[index],
                        onTap: () => _openForm(existing: items[index]),
                      ),
                    ),
            ),
          ],
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.qr_code_scanner_rounded,
        circleTooltip: 'Barcode scan',
        onCircle: () => showComingSoon(context, 'Barcode scan'),
        pillIcon: Icons.add_rounded,
        pillLabel: 'Add New Item',
        onPill: _openForm,
      ),
    );
  }
}

/// The PDF and Excel export icons from the reference headers.
class _ExportButtons extends StatelessWidget {
  const _ExportButtons({required this.onTap});
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: 'PDF',
          icon: const Icon(Icons.picture_as_pdf_rounded, color: Color(0xFFD93025)),
          onPressed: () => onTap('PDF'),
        ),
        IconButton(
          tooltip: 'Excel',
          icon: const Icon(Icons.table_chart_rounded, color: Color(0xFF1E7145)),
          onPressed: () => onTap('Excel'),
        ),
      ],
    );
  }
}

class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, required this.onTap});

  final Item item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    Widget column(String label, String value, {Color? color}) => Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
              const SizedBox(height: 4),
              Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: color)),
            ],
          ),
        );

    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.md + 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(item.name, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
                  const BahiChip('PRODUCT'),
                ],
              ),
              const SizedBox(height: BahiSpacing.md),
              Row(
                children: [
                  column('Sale Price', '₹${formatPaiseAsRupees(item.salePricePaise)}'),
                  column(
                    'Purchase Price',
                    item.purchasePricePaise == null ? '—' : '₹${formatPaiseAsRupees(item.purchasePricePaise!)}',
                  ),
                  column(
                    'Stock',
                    item.stockLabel,
                    color: item.stockMilli < 0
                        ? BahiColors.moneyOut
                        : (item.stockMilli <= 5 * kMilliPerUnit ? BahiColors.attention : null),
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

class _EmptyItems extends StatelessWidget {
  const _EmptyItems();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.all(BahiSpacing.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          BahiIconTile(icon: Icons.inventory_2_outlined, tint: BahiColors.brand, size: 72),
          SizedBox(height: BahiSpacing.md),
          Text(
            'Abhi koi item nahi hai',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
          ),
          SizedBox(height: BahiSpacing.sm),
          Text(
            '"Add New Item" se jodein — ya New Sale par jo item bechenge, woh yahan apne aap aa jayega.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16, color: BahiColors.muted, height: 1.4),
          ),
        ],
      ),
    );
  }
}
