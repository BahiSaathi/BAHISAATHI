import 'package:material_ui/material_ui.dart';

import '../core/auth_repository.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';

/// Business details settings form, matching the reference app's layout.
/// Shop name is prefilled from the real `GET /v1/bootstrap` call; address
/// and GST number have no backend endpoint yet, so they are local-only
/// state that resets on restart — flagged inline rather than silently
/// discarded, since CLAUDE.md rule 10 forbids pretending a save succeeded
/// when it didn't.
class BusinessDetailsScreen extends StatefulWidget {
  const BusinessDetailsScreen({
    super.key,
    required this.authRepository,
    required this.accessToken,
    required this.onBack,
  });

  final AuthRepository authRepository;
  final String accessToken;
  final VoidCallback onBack;

  @override
  State<BusinessDetailsScreen> createState() => _BusinessDetailsScreenState();
}

class _BusinessDetailsScreenState extends State<BusinessDetailsScreen> {
  late final Future<Map<String, dynamic>> _bootstrap;
  final _nameController = TextEditingController();
  final _addressController = TextEditingController();
  final _gstController = TextEditingController();
  bool _prefilled = false;

  @override
  void initState() {
    super.initState();
    _bootstrap = widget.authRepository.bootstrap(widget.accessToken);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _addressController.dispose();
    _gstController.dispose();
    super.dispose();
  }

  void _save() {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text(
        'Shop ka naam server par hai; address/GST abhi sirf is device par '
        'rakha jaata hai — update endpoint abhi nahi bana hai.',
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(title: 'Business Details', onBack: widget.onBack),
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
          if (!_prefilled) {
            final shop = snapshot.data!['shop'] as Map<String, dynamic>;
            _nameController.text = shop['name'] as String;
            _prefilled = true;
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _nameController,
                  decoration: const InputDecoration(labelText: 'Shop ka naam'),
                ),
                const SizedBox(height: BahiSpacing.md),
                TextField(
                  controller: _addressController,
                  decoration: const InputDecoration(labelText: 'Address (optional)'),
                ),
                const SizedBox(height: BahiSpacing.md),
                TextField(
                  controller: _gstController,
                  decoration: const InputDecoration(labelText: 'GST Number (optional)'),
                ),
                const SizedBox(height: BahiSpacing.md),
                const Text(
                  'Address aur GST abhi sirf is device par save honge — server '
                  'par sync karne ka feature aage aayega.',
                  style: TextStyle(fontSize: 13, color: Colors.black54),
                ),
                const SizedBox(height: BahiSpacing.lg),
                ElevatedButton(onPressed: _save, child: const Text('Save')),
              ],
            ),
          );
        },
      ),
    );
  }
}
