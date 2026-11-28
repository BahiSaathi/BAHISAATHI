import 'package:material_ui/material_ui.dart';

import '../core/ledger_repository.dart';
import '../core/recent_activity_store.dart';
import '../screens/add_customer_screen.dart';
import '../screens/customer_list_screen.dart';
import '../screens/invoice_preview_screen.dart';
import '../screens/mock_bill_screen.dart';
import '../screens/new_sale_screen.dart';
import '../screens/record_payment_screen.dart';
import '../theme/app_theme.dart';

class _BillTile {
  const _BillTile(this.kind, this.label, this.icon, {this.partyLabel = 'Party'});
  final String kind;
  final String label;
  final IconData icon;
  final String partyLabel;
}

const _salesTiles = [
  _BillTile('SALE', 'Sale', Icons.point_of_sale, partyLabel: 'Customer'),
  _BillTile('SALE_ORDER', 'Sale Order', Icons.receipt_long, partyLabel: 'Customer'),
  _BillTile('SALE_RETURN', 'Sale Return', Icons.undo, partyLabel: 'Customer'),
  _BillTile('QUOTATION', 'Quotation', Icons.description, partyLabel: 'Customer'),
];

const _purchaseTiles = [
  _BillTile('PURCHASE', 'Purchase', Icons.shopping_cart, partyLabel: 'Supplier'),
  _BillTile('PURCHASE_ORDER', 'Purchase Order', Icons.assignment, partyLabel: 'Supplier'),
  _BillTile('PURCHASE_RETURN', 'Purchase Return', Icons.assignment_return, partyLabel: 'Supplier'),
];

const _otherTiles = [
  _BillTile('PAYMENT_IN', 'Payment In', Icons.arrow_downward, partyLabel: 'Customer'),
  _BillTile('PAYMENT_OUT', 'Payment Out', Icons.arrow_upward, partyLabel: 'Payee'),
  _BillTile('EXPENSE', 'Expense', Icons.money_off, partyLabel: 'Category'),
  _BillTile('DELIVERY_CHALLAN', 'Delivery Challan', Icons.local_shipping, partyLabel: 'Customer'),
];

/// The "Create New Bill" bottom sheet: ~11 bill-type shortcuts grouped
/// SALES / PURCHASE / OTHER, matching the reference app's layout. Only Sale
/// and Payment In write to the real backend ledger (`new_sale_screen.dart`,
/// the existing [RecordPaymentScreen]); every other tile opens
/// [MockBillScreen], a real interactive form that records locally.
void showCreateBillSheet(
  BuildContext context, {
  required LedgerRepository ledgerRepository,
  required String accessToken,
  required RecentActivityStore activityStore,
  required VoidCallback onCompleted,
}) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) {
      void open(_BillTile tile) {
        Navigator.pop(sheetContext); // close the sheet first
        if (tile.kind == 'SALE') {
          Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => NewSaleScreen(
              ledgerRepository: ledgerRepository,
              accessToken: accessToken,
              activityStore: activityStore,
              onSaved: (customerName, lineSummaries, totalPaise) {
                Navigator.pop(context);
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => InvoicePreviewScreen(
                    customerName: customerName,
                    lineSummaries: lineSummaries,
                    totalPaise: totalPaise,
                    onDone: () {
                      Navigator.of(context).popUntil((r) => r.isFirst);
                      onCompleted();
                    },
                  ),
                ));
              },
              onBack: () => Navigator.pop(context),
            ),
          ));
          return;
        }
        if (tile.kind == 'PAYMENT_IN') {
          Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => CustomerListScreen(
              ledgerRepository: ledgerRepository,
              accessToken: accessToken,
              title: 'Customer chunein',
              onSelectCustomer: (customer) {
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => RecordPaymentScreen(
                    ledgerRepository: ledgerRepository,
                    accessToken: accessToken,
                    customerId: customer.id,
                    customerName: customer.name,
                    currentBalancePaise: customer.balancePaise,
                    onSaved: () {
                      Navigator.pop(context);
                      Navigator.pop(context);
                      onCompleted();
                    },
                    onBack: () => Navigator.pop(context),
                  ),
                ));
              },
              onAddCustomer: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => AddCustomerScreen(
                  ledgerRepository: ledgerRepository,
                  accessToken: accessToken,
                  onSaved: () => Navigator.pop(context),
                  onBack: () => Navigator.pop(context),
                ),
              )),
              onBack: () => Navigator.pop(context),
            ),
          ));
          return;
        }
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => MockBillScreen(
            kind: tile.kind,
            title: tile.label,
            partyLabel: tile.partyLabel,
            activityStore: activityStore,
            onSaved: () {
              Navigator.pop(context);
              onCompleted();
            },
            onBack: () => Navigator.pop(context),
          ),
        ));
      }

      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Create New Bill', style: Theme.of(sheetContext).textTheme.titleLarge),
              const SizedBox(height: BahiSpacing.lg),
              _section(sheetContext, 'SALES', _salesTiles, open),
              const SizedBox(height: BahiSpacing.lg),
              _section(sheetContext, 'PURCHASE', _purchaseTiles, open),
              const SizedBox(height: BahiSpacing.lg),
              _section(sheetContext, 'OTHER', _otherTiles, open),
              const SizedBox(height: BahiSpacing.md),
            ],
          ),
        ),
      );
    },
  );
}

Widget _section(
  BuildContext context,
  String label,
  List<_BillTile> tiles,
  void Function(_BillTile tile) onTap,
) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.black54)),
      const SizedBox(height: BahiSpacing.sm),
      Wrap(
        spacing: BahiSpacing.sm,
        runSpacing: BahiSpacing.sm,
        children: [
          for (final tile in tiles)
            SizedBox(
              width: 96,
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => onTap(tile),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: BahiSpacing.sm),
                  child: Column(
                    children: [
                      CircleAvatar(
                        radius: 24,
                        backgroundColor: BahiColors.brand.withValues(alpha: 0.1),
                        child: Icon(tile.icon, color: BahiColors.brand),
                      ),
                      const SizedBox(height: BahiSpacing.xs),
                      Text(
                        tile.label,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    ],
  );
}
