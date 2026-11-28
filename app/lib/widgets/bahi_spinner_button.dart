import 'package:material_ui/material_ui.dart';

/// The `ElevatedButton` whose label swaps for a small spinner while a
/// request is in flight — duplicated identically across every write screen
/// (`add_customer_screen.dart`, `record_udhaar_screen.dart`,
/// `record_payment_screen.dart`, `login_screen.dart`, `shop_setup_screen.dart`).
class BahiSpinnerButton extends StatelessWidget {
  const BahiSpinnerButton({
    super.key,
    required this.label,
    required this.submitting,
    required this.onPressed,
  });

  final String label;
  final bool submitting;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return ElevatedButton(
      onPressed: submitting ? null : onPressed,
      child: submitting
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(label),
    );
  }
}
