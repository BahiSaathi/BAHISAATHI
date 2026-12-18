import 'package:material_ui/material_ui.dart';

import '../core/money.dart';
import '../theme/app_theme.dart';

/// A tappable `Card`+`ListTile` row with a signed money amount trailing it —
/// a customer in a list, a ledger entry, a due-balance tile. Generalizes the
/// near-identical rows that used to be copy-pasted across
/// `customer_list_screen.dart`, `customer_ledger_screen.dart` and
/// `dashboard_screen.dart`'s `_CustomerBalanceTile`.
class BahiEntityRow extends StatelessWidget {
  const BahiEntityRow({
    super.key,
    required this.title,
    this.subtitle,
    this.subtitleColor,
    required this.amountPaise,
    this.positiveLabel,
    this.negativeLabel,
    this.zeroLabel,
    this.onTap,
  });

  final String title;
  final String? subtitle;

  /// Optional colour for [subtitle] (e.g. udhaar older than 60 days, D-067).
  final Color? subtitleColor;

  /// Positive is shown in [BahiColors.moneyIn], negative in
  /// [BahiColors.moneyOut], zero in neutral grey. The absolute value is what
  /// is displayed; the sign only decides color and label. Null when this
  /// person may not see it (a helper's counter view, F7.4): no amount at all.
  final int? amountPaise;

  /// Small caption under the amount — e.g. "aapko milega" / "aapko dena
  /// hoga". Omit for rows that don't need one (a plain ledger entry).
  final String? positiveLabel;
  final String? negativeLabel;
  final String? zeroLabel;

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final amount = amountPaise;
    if (amount == null) {
      return Card(
        child: ListTile(
          title: Text(title),
          subtitle: subtitle != null
              ? Text(subtitle!, style: subtitleColor == null ? null : TextStyle(color: subtitleColor, fontWeight: FontWeight.w600))
              : null,
          onTap: onTap,
          trailing: const Icon(Icons.chevron_right, color: BahiColors.muted),
        ),
      );
    }
    final zero = amount == 0;
    final positive = amount > 0;
    final color = zero ? Colors.black54 : (positive ? BahiColors.moneyIn : BahiColors.moneyOut);
    final caption = zero ? zeroLabel : (positive ? positiveLabel : negativeLabel);

    return Card(
      child: ListTile(
        title: Text(title),
        subtitle: subtitle != null
              ? Text(subtitle!, style: subtitleColor == null ? null : TextStyle(color: subtitleColor, fontWeight: FontWeight.w600))
              : null,
        onTap: onTap,
        trailing: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '₹${formatPaiseAsRupees(amount.abs())}',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: color),
            ),
            if (caption != null)
              Text(caption, style: TextStyle(fontSize: 12, color: color)),
          ],
        ),
      ),
    );
  }
}
