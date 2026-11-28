import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// The "Yeh save hoga" read-back card (CLAUDE.md rule 5: nothing is saved
/// without read-back), shown at the preview step of every two-step
/// entry/preview screen. Extracted from the near-identical cards in
/// `add_customer_screen.dart`, `record_udhaar_screen.dart` and
/// `record_payment_screen.dart`.
class BahiPreviewCard extends StatelessWidget {
  const BahiPreviewCard({
    super.key,
    this.title = 'Yeh save hoga',
    required this.lines,
    this.footnote,
  });

  final String title;

  /// Each line rendered as its own `Text`, in order.
  final List<Widget> lines;

  /// An optional smaller, muted closing note (e.g. "khate mein pakki entry
  /// ban jayegi — baad mein badla nahi ja sakta").
  final String? footnote;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: BahiSpacing.sm),
            for (final line in lines) ...[line, const SizedBox(height: BahiSpacing.sm)],
            if (footnote != null)
              Text(footnote!, style: const TextStyle(fontSize: 14, color: Colors.black54)),
          ],
        ),
      ),
    );
  }
}
