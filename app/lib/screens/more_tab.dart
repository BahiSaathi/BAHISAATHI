import 'package:material_ui/material_ui.dart';

import '../core/business_profile_store.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// The More tab: the shop's profile card, then reports, help and account
/// actions. Sign-out lives here, where account actions belong in a
/// bottom-nav app.
class MoreTab extends StatefulWidget {
  const MoreTab({
    super.key,
    required this.profile,
    required this.onBusinessDetails,
    required this.onDaybook,
    required this.onSaleReport,
    this.onExpenses,
    this.onTeam,
    required this.onHelp,
    required this.onSignOut,
    this.fingerprintSetting,
  });

  /// "Fingerprint se PIN" (D-065); it hides itself where it cannot be used.
  final Widget? fingerprintSetting;

  final BusinessProfileStore profile;
  final VoidCallback onBusinessDetails;
  final VoidCallback onDaybook;
  /// Null for a helper: the sale report is the owner's (counter view, D-053).
  final VoidCallback? onSaleReport;

  /// Null for a helper: expenses are owner only (D-051).
  final VoidCallback? onExpenses;

  /// Null for a helper: helpers and phones are the owner's to manage (F7.4).
  final VoidCallback? onTeam;
  final VoidCallback onHelp;
  final Future<void> Function() onSignOut;

  @override
  State<MoreTab> createState() => _MoreTabState();
}

class _MoreTabState extends State<MoreTab> {
  @override
  void initState() {
    super.initState();
    widget.profile.addListener(_onProfile);
  }

  @override
  void dispose() {
    widget.profile.removeListener(_onProfile);
    super.dispose();
  }

  void _onProfile() => setState(() {});

  Future<void> _confirmSignOut() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Sign out karein?'),
        content: const Text('Is phone se aapka session band ho jayega. Dobara aane ke liye phir se sign in karna hoga.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Nahi')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Sign out')),
        ],
      ),
    );
    if (confirmed == true) await widget.onSignOut();
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.profile.name;
    Widget tile(IconData icon, String label, VoidCallback onTap, {Color tint = BahiColors.brand}) => ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: BahiSpacing.md, vertical: 4),
          leading: BahiIconTile(icon: icon, tint: tint, size: 46),
          title: Text(label, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          trailing: const Icon(Icons.chevron_right, color: BahiColors.muted),
          onTap: onTap,
        );

    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(BahiSpacing.md),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(BahiSpacing.sm, 0, 0, BahiSpacing.md),
              child: Text('More', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
            ),
            Card(
              child: InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: widget.onBusinessDetails,
                child: Padding(
                  padding: const EdgeInsets.all(BahiSpacing.md),
                  child: Row(
                    children: [
                      CircleAvatar(
                        radius: 28,
                        backgroundColor: BahiColors.brand,
                        child: Text(
                          name.isEmpty ? '?' : name.characters.first.toUpperCase(),
                          style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: BahiSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              name.isEmpty ? 'Aapki dukaan' : name,
                              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              widget.profile.record == null && widget.profile.loadError != null
                                  // Not "fill in your details": they may well exist.
                                  ? 'Details load nahi hui — dobara dekhne ke liye tap karein'
                                  : widget.profile.businessType.isEmpty
                                      ? 'Business details bharein'
                                      : widget.profile.businessType,
                              style: const TextStyle(fontSize: 15, color: BahiColors.muted),
                            ),
                          ],
                        ),
                      ),
                      const Icon(Icons.edit_outlined, color: BahiColors.brand),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            Card(
              child: Column(
                children: [
                  tile(Icons.storefront_outlined, 'Business details', widget.onBusinessDetails),
                  const Divider(height: 1, color: BahiColors.cardBorder),
                  tile(Icons.menu_book_rounded, 'Daybook', widget.onDaybook),
                  if (widget.onSaleReport != null) ...[
                    const Divider(height: 1, color: BahiColors.cardBorder),
                    tile(Icons.bar_chart_rounded, 'Sale Report', widget.onSaleReport!),
                  ],
                  if (widget.onExpenses != null) ...[
                    const Divider(height: 1, color: BahiColors.cardBorder),
                    tile(
                      Icons.account_balance_wallet_outlined,
                      'Kharche (Expenses)',
                      widget.onExpenses!,
                      tint: BahiColors.moneyOut,
                    ),
                  ],
                  if (widget.onTeam != null) ...[
                    const Divider(height: 1, color: BahiColors.cardBorder),
                    tile(Icons.groups_2_outlined, 'Helpers aur phones', widget.onTeam!),
                  ],
                  const Divider(height: 1, color: BahiColors.cardBorder),
                  tile(Icons.school_outlined, 'Bill banana seekhein', widget.onHelp),
                ],
              ),
            ),
            const SizedBox(height: BahiSpacing.md),
            if (widget.fingerprintSetting != null) widget.fingerprintSetting!,
            Card(
              child: tile(Icons.logout_rounded, 'Sign Out', _confirmSignOut, tint: BahiColors.moneyOut),
            ),
          ],
        ),
      ),
    );
  }
}
