import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';
import 'ui_kit.dart';

/// A bill type on the sheet. [kind] is the vocabulary
/// `RecentActivityStore` records.
class BillType {
  const BillType(this.kind, this.label, this.icon, this.partyLabel);
  final String kind;
  final String label;
  final IconData icon;
  final String partyLabel;
}

/// Returned when "Scan & Record Bills" is chosen instead of a bill type.
const String kScanBillsChoice = 'SCAN';

// Category tints. Neither carries money meaning: sales use the brand,
// purchases a calm blue, other a warm neutral — as the reference groups them.
const Color _salesTint = BahiColors.brand;
const Color _purchaseTint = Color(0xFF3F7CB8);
const Color _otherTint = Color(0xFF9A7B4F);

const List<BillType> kSalesBillTypes = [
  BillType('SALE', 'Sale', Icons.receipt_long_rounded, 'Customer'),
  BillType('PAYMENT_IN', 'Payment In', Icons.south_west_rounded, 'Customer'),
  BillType('SALE_RETURN', 'Sale Return', Icons.assignment_return_outlined, 'Customer'),
  BillType('DELIVERY_CHALLAN', 'Delivery Challan', Icons.local_shipping_outlined, 'Customer'),
  BillType('ESTIMATE', 'Estimate', Icons.calculate_outlined, 'Customer'),
  BillType('SALE_ORDER', 'Sale Order', Icons.assignment_turned_in_outlined, 'Customer'),
];

const List<BillType> kPurchaseBillTypes = [
  BillType('PURCHASE', 'Purchase Invoice', Icons.shopping_bag_outlined, 'Supplier'),
  BillType('PAYMENT_OUT', 'Payment Out', Icons.north_east_rounded, 'Supplier'),
  BillType('PURCHASE_RETURN', 'Purchase Return', Icons.currency_exchange_rounded, 'Supplier'),
  BillType('PURCHASE_ORDER', 'Purchase Order', Icons.content_paste_rounded, 'Supplier'),
];

const List<BillType> kOtherBillTypes = [
  BillType('EXPENSE', 'Expense', Icons.account_balance_wallet_outlined, 'Kis cheez ka kharcha'),
];

BillType? billTypeFor(String kind) {
  for (final t in [...kSalesBillTypes, ...kPurchaseBillTypes, ...kOtherBillTypes]) {
    if (t.kind == kind) return t;
  }
  return null;
}

/// "Create New Bill": the scan card, then SALES / PURCHASE / OTHER tiles.
/// Resolves to the chosen bill `kind`, [kScanBillsChoice], or null if
/// dismissed — the caller (AppShell) does the routing.
///
/// A helper does not see Expense (owner only, D-051); the server refuses it
/// regardless, so hiding it only spares them a form they cannot use.
Future<String?> showCreateBillSheet(BuildContext context, {bool isOwner = true}) {
  final other = [
    for (final t in kOtherBillTypes)
      if (isOwner || t.kind != 'EXPENSE') t,
  ];
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      maxChildSize: 0.92,
      minChildSize: 0.4,
      builder: (context, scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.lg),
        children: [
          const Text('Create New Bill', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
          const SizedBox(height: BahiSpacing.md),
          _ScanCard(onTap: () => Navigator.pop(sheet, kScanBillsChoice)),
          const SizedBox(height: BahiSpacing.lg),
          _Section('Sales', kSalesBillTypes, _salesTint, (t) => Navigator.pop(sheet, t.kind)),
          const SizedBox(height: BahiSpacing.lg),
          _Section('Purchase', kPurchaseBillTypes, _purchaseTint, (t) => Navigator.pop(sheet, t.kind)),
          if (other.isNotEmpty) ...[
            const SizedBox(height: BahiSpacing.lg),
            _Section('Other', other, _otherTint, (t) => Navigator.pop(sheet, t.kind)),
          ],
        ],
      ),
    ),
  );
}

class _ScanCard extends StatelessWidget {
  const _ScanCard({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.md),
          child: Row(
            children: [
              const BahiIconTile(icon: Icons.document_scanner_outlined, tint: _otherTint, size: 52),
              const SizedBox(width: BahiSpacing.md),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Scan & Record Bills', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                    SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      children: [BahiChip('Sale', color: _salesTint), BahiChip('Purchase', color: _purchaseTint)],
                    ),
                  ],
                ),
              ),
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(color: _otherTint, borderRadius: BorderRadius.circular(14)),
                child: const Icon(Icons.photo_camera_outlined, color: Colors.white),
              ),
              const Icon(Icons.chevron_right, color: BahiColors.ink),
            ],
          ),
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title, this.types, this.tint, this.onTap);

  final String title;
  final List<BillType> types;
  final Color tint;
  final void Function(BillType type) onTap;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BahiSectionLabel(title),
        const SizedBox(height: BahiSpacing.md),
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth / 4;
            return Wrap(
              runSpacing: BahiSpacing.md,
              children: [
                for (final t in types)
                  SizedBox(
                    width: width,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => onTap(t),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Column(
                          children: [
                            BahiIconTile(icon: t.icon, tint: tint, size: 58),
                            const SizedBox(height: 8),
                            Text(
                              t.label,
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontSize: 15, height: 1.2, color: BahiColors.ink),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}
