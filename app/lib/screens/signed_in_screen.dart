import 'package:material_ui/material_ui.dart';

import '../core/auth_repository.dart';
import '../theme/app_theme.dart';

/// Not screen 4 (Main Dashboard) from the approved plan — that screen needs
/// real sales, balance and stock numbers, which need the ledger (Milestone
/// 3), which does not exist yet. Building a dashboard now would mean
/// showing zeros that look like real figures rather than the honest
/// "nothing recorded yet" they'd actually be.
///
/// This is what sign-in now genuinely leads to: proof that the session is
/// real, by calling `GET /v1/bootstrap` and showing exactly what it returns
/// — a real shop name and role today, empty customer/product lists because
/// the server itself returns them empty, not because this screen hid them.
class SignedInScreen extends StatefulWidget {
  const SignedInScreen({
    super.key,
    required this.authRepository,
    required this.accessToken,
    required this.onSignOut,
  });

  final AuthRepository authRepository;
  final String accessToken;
  final VoidCallback onSignOut;

  @override
  State<SignedInScreen> createState() => _SignedInScreenState();
}

class _SignedInScreenState extends State<SignedInScreen> {
  late final Future<Map<String, dynamic>> _bootstrap;

  @override
  void initState() {
    super.initState();
    _bootstrap = widget.authRepository.bootstrap(widget.accessToken);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('BahiSaathi'),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Sign out',
            onPressed: () async {
              await widget.authRepository.signOut();
              widget.onSignOut();
            },
          ),
        ],
      ),
      body: FutureBuilder<Map<String, dynamic>>(
        future: _bootstrap,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Padding(
              padding: const EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Shop ki jaankari nahi mil payi.\n${snapshot.error}',
                style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
              ),
            );
          }

          final data = snapshot.data!;
          final shop = data['shop'] as Map<String, dynamic>;
          final users = (data['users'] as List).cast<Map<String, dynamic>>();
          final customers = data['customers'] as List;
          final products = data['products'] as List;

          return ListView(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            children: [
              Text(
                shop['name'] as String,
                style: Theme.of(context).textTheme.headlineLarge?.copyWith(fontSize: 28),
              ),
              const SizedBox(height: BahiSpacing.sm),
              Text(
                '${users.length} user(s) on this shop',
                style: const TextStyle(fontSize: 16, color: Colors.black54),
              ),
              const SizedBox(height: BahiSpacing.lg),
              const Divider(),
              const SizedBox(height: BahiSpacing.md),
              Icon(Icons.construction, color: BahiColors.attention, size: 32),
              const SizedBox(height: BahiSpacing.sm),
              Text(
                'Sign-in ka kaam ho gaya.',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: BahiSpacing.sm),
              Text(
                'Khata, customers (${customers.length}) aur products '
                '(${products.length}) abhi nahi bane hain — yeh agla kaam hai.',
                style: const TextStyle(fontSize: 16, height: 1.4),
              ),
            ],
          );
        },
      ),
    );
  }
}
