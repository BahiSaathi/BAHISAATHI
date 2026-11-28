import 'package:material_ui/material_ui.dart';

/// The back-button `AppBar` repeated across every pushed screen
/// (`add_customer_screen.dart`, `customer_ledger_screen.dart`,
/// `customer_list_screen.dart`, `record_payment_screen.dart`,
/// `record_udhaar_screen.dart`, `shop_setup_screen.dart`, `login_screen.dart`).
class BahiBackAppBar extends StatelessWidget implements PreferredSizeWidget {
  const BahiBackAppBar({super.key, required this.title, this.onBack, this.actions});

  final String title;

  /// Null hides the back button entirely — used when this app bar is a tab
  /// root inside [AppShell] rather than a pushed screen.
  final VoidCallback? onBack;
  final List<Widget>? actions;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      leading: onBack != null
          ? IconButton(
              icon: const Icon(Icons.arrow_back),
              tooltip: 'Back',
              onPressed: onBack,
            )
          : null,
      title: Text(title),
      actions: actions,
    );
  }
}
