import 'package:material_ui/material_ui.dart';

/// The More tab: settings-style actions. Sign-out moved here from the old
/// Dashboard `AppBar` icon — this is where account actions live in a
/// bottom-nav shell.
class MoreTab extends StatelessWidget {
  const MoreTab({
    super.key,
    required this.onBusinessDetails,
    required this.onSignOut,
  });

  final VoidCallback onBusinessDetails;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('More')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.storefront),
            title: const Text('Business Details'),
            onTap: onBusinessDetails,
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Sign Out'),
            onTap: onSignOut,
          ),
        ],
      ),
    );
  }
}
