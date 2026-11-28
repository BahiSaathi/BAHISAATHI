import 'package:material_ui/material_ui.dart';

import '../core/money.dart';
import '../theme/app_theme.dart';

/// A labeled money figure in a [Card] — "Total", "Money In", "Money Out" on
/// the Home tab, the same shape again on Daybook. Extracted from
/// `dashboard_screen.dart`'s private `_StatCard` so both screens share one
/// definition instead of two copies drifting apart.
class BahiStatCard extends StatelessWidget {
  const BahiStatCard({super.key, required this.label, required this.paise, required this.color});

  final String label;
  final int paise;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: const TextStyle(fontSize: 13, color: Colors.black54)),
            const SizedBox(height: BahiSpacing.xs),
            Text(
              '₹${formatPaiseAsRupees(paise)}',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color),
            ),
          ],
        ),
      ),
    );
  }
}
