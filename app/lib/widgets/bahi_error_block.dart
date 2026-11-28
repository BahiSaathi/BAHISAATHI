import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// The bilingual error text block repeated across `record_udhaar_screen.dart`
/// and `record_payment_screen.dart` (a Hindi line plus an optional smaller
/// English detail line), and the single-line variant used by
/// `add_customer_screen.dart`/`login_screen.dart`/`shop_setup_screen.dart`.
class BahiErrorBlock extends StatelessWidget {
  const BahiErrorBlock({super.key, required this.messageHi, this.messageEn});

  final String messageHi;
  final String? messageEn;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: BahiSpacing.md),
        Text(messageHi, style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16)),
        if (messageEn != null) ...[
          const SizedBox(height: BahiSpacing.xs),
          Text(messageEn!, style: const TextStyle(color: Colors.black54, fontSize: 13)),
        ],
      ],
    );
  }
}
