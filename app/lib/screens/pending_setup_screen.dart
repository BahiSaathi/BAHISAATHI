import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// Shown after Welcome, in place of the real Login screen, until four
/// packages are approved.
///
/// This is deliberately not a Login screen with a button that silently does
/// nothing, and not a fake success — both are explicitly against this
/// project's rules. It is a true statement of where the app actually is.
///
/// Delete this file and route straight to the real Login screen once that
/// screen exists.
class PendingSetupScreen extends StatelessWidget {
  const PendingSetupScreen({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: onBack,
          tooltip: 'Back',
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.construction, size: 48, color: BahiColors.attention),
            const SizedBox(height: BahiSpacing.md),
            Text(
              'Sign-in needs four more pieces',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Logging in needs the phone to talk to the server and to '
              'generate a security key the server will recognise on every '
              'visit. That needs four small software packages this app '
              "doesn't have yet:",
              style: TextStyle(fontSize: 16, height: 1.4),
            ),
            const SizedBox(height: BahiSpacing.md),
            const _PackageRow(
              name: 'http',
              purpose: 'talk to the BahiSaathi server',
            ),
            const _PackageRow(
              name: 'flutter_secure_storage',
              purpose: 'keep your sign-in safe on this phone',
            ),
            const _PackageRow(
              name: 'pointycastle',
              purpose: 'the security key itself',
            ),
            const _PackageRow(
              name: 'asn1lib',
              purpose: 'write that key in the format the server expects',
            ),
            const SizedBox(height: BahiSpacing.lg),
            const Text(
              'Adding them needs a yes from whoever is building this app '
              'with you — that approval has been asked for and this screen '
              'is waiting on it.',
              style: TextStyle(fontSize: 16, height: 1.4, color: Colors.black54),
            ),
          ],
        ),
      ),
    );
  }
}

class _PackageRow extends StatelessWidget {
  const _PackageRow({required this.name, required this.purpose});

  final String name;
  final String purpose;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Icon(Icons.circle, size: 6, color: Colors.black45),
          ),
          const SizedBox(width: BahiSpacing.sm),
          Expanded(
            child: RichText(
              text: TextSpan(
                style: const TextStyle(fontSize: 16, color: Colors.black87),
                children: [
                  TextSpan(
                    text: name,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                    ),
                  ),
                  TextSpan(text: ' — $purpose'),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
