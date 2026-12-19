import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_profile_store.dart';
import '../core/export/reports.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../theme/app_theme.dart';
import '../widgets/barcode_scanner.dart';
import '../widgets/export_sheet.dart';
import '../widgets/ui_kit.dart';
import 'item_form_screen.dart';
import 'items_import_screen.dart';

/// "10.5 kg" for an item's stock (or any quantity in its unit).
String stockLabel(ProductRecord p, [String? qty]) {
  final text = formatQuantity(decimalStringToMilli(qty ?? p.stockQty));
  return p.unit.isEmpty ? text : '$text ${p.unit}';
}

/// The Items tab, as the reference: search, then one card per item with
/// Sale Price, Purchase Price and Stock — all from the server (F3,
/// `GET /v1/products`), so the list is the same on every device and after a
/// restart. Stock below zero shows in red rather than being blocked
/// (negative stock is allowed and flagged); at or under the item's low-stock
/// level it shows in amber.
class ItemsScreen extends StatefulWidget {
  const ItemsScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.dataVersion,
    required this.isOwner,
    required this.onDataChanged,
    this.profile,
  });

  /// The shop's details, for the top of the PDF / Excel file.
  final BusinessProfileStore? profile;

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Bumped after any server write (a sale takes items out of stock).
  final ValueListenable<int> dataVersion;

  /// Owner-only actions are offered to the owner only; the server enforces
  /// the same rule (D-049) whatever the app shows.
  final bool isOwner;
  final VoidCallback onDataChanged;

  @override
  State<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends State<ItemsScreen> {
  String _query = '';
  late Future<List<ProductRecord>> _items = _load();

  Future<List<ProductRecord>> _load() => widget.ledgerRepository.listProducts(widget.accessToken);

  @override
  void initState() {
    super.initState();
    widget.dataVersion.addListener(_reload);
  }

  @override
  void dispose() {
    widget.dataVersion.removeListener(_reload);
    super.dispose();
  }

  // A block body: an arrow would return the Future from setState's callback.
  void _reload() => setState(() {
        _items = _load();
      });

  /// Scan a pack: a known code opens its item, an unknown one opens Add Item
  /// with the code filled in.
  Future<void> _scan() async {
    final code = await scanBarcode(context);
    if (code == null || !mounted) return;
    List<ProductRecord> all;
    try {
      all = await widget.ledgerRepository.listProducts(widget.accessToken);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Items load nahi hue. Dobara koshish karein.')),
        );
      }
      return;
    }
    if (!mounted) return;
    final found = productForBarcode(all, code);
    if (found == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Barcode $code kisi item par nahi hai — naya item jodiye.')),
      );
    }
    await _openForm(existing: found, barcode: found == null ? code : null);
  }

  Future<void> _openForm({ProductRecord? existing, String? barcode}) async {
    final changed = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (route) => ItemFormScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        existing: existing,
        initialBarcode: barcode,
        isOwner: widget.isOwner,
        onSaved: () => Navigator.pop(route, true),
        onBack: () => Navigator.pop(route, false),
      ),
    ));
    if (changed == true) widget.onDataChanged();
  }

  List<ProductRecord> _matching(List<ProductRecord> all) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    return all.where((i) => i.name.toLowerCase().contains(q) || i.barcode == _query.trim()).toList();
  }

  /// The items on screen, search included.
  Future<void> _export({required bool excel}) async {
    final messenger = ScaffoldMessenger.of(context);
    final List<ProductRecord> items;
    try {
      items = _matching(await _items);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Items load nahi hue. ${loadErrorWords(e)}')));
      return;
    }
    if (!mounted) return;
    if (items.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('Export karne ke liye koi item nahi hai.')));
      return;
    }
    await exportReport(
      context,
      itemsReport(items, widget.profile, isOwner: widget.isOwner, search: _query.trim()),
      excel: excel,
    );
  }

  /// Items from a PDF list (D-075).
  Future<void> _import() async {
    final added = await Navigator.of(context).push<int>(MaterialPageRoute(
      builder: (route) => ItemsImportScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        onSaved: (count) => Navigator.pop(route, count),
        onBack: () => Navigator.pop(route),
      ),
    ));
    if (added == null || !mounted) return;
    widget.onDataChanged();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$added items jud gaye.')));
  }

  @override
  Widget build(BuildContext context) {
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
                  if (widget.isOwner)
                    BahiPill(
                      label: 'Import',
                      icon: Icons.cloud_upload_outlined,
                      dense: true,
                      onPressed: _import,
                    ),
                  ExportButtons(onPdf: () => _export(excel: false), onExcel: () => _export(excel: true)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: BahiSearchField(hint: 'Search by name', onChanged: (v) => setState(() => _query = v)),
            ),
            Expanded(
              child: FutureBuilder<List<ProductRecord>>(
                future: _items,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.hasError) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('Items load nahi hue.',
                              style: TextStyle(fontSize: 17, color: BahiColors.moneyOut)),
                          const SizedBox(height: BahiSpacing.sm),
                          OutlinedButton(onPressed: _reload, child: const Text('Dobara koshish karein')),
                        ],
                      ),
                    );
                  }
                  final all = snapshot.data!;
                  final items = _matching(all);
                  if (all.isEmpty) return const _EmptyItems();
                  return RefreshIndicator(
                    onRefresh: () async => _reload(),
                    child: ListView.separated(
                      padding: const EdgeInsets.fromLTRB(BahiSpacing.md, 0, BahiSpacing.md, 120),
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm + 4),
                      itemBuilder: (context, index) => _ItemCard(
                        item: items[index],
                        onTap: () => _openForm(existing: items[index]),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.qr_code_scanner_rounded,
        circleTooltip: 'Barcode scan',
        onCircle: _scan,
        pillIcon: Icons.add_rounded,
        pillLabel: 'Add New Item',
        onPill: () => _openForm(),
      ),
    );
  }
}

class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, required this.onTap});

  final ProductRecord item;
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
                  if (item.isNegative)
                    const BahiChip('STOCK MINUS MEIN', color: BahiColors.moneyOut)
                  else if (item.isLow)
                    const BahiChip('KAM STOCK', color: BahiColors.attention),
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
                    stockLabel(item),
                    color: item.isNegative ? BahiColors.moneyOut : (item.isLow ? BahiColors.attention : null),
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
            '"Add New Item" se jodein. Item bechne par uska stock apne aap kam hoga.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16, color: BahiColors.muted, height: 1.4),
          ),
        ],
      ),
    );
  }
}
