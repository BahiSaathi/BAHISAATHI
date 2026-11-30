import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// Screen 3 of the approved plan: create a shop for the first time.
///
/// Calls the real `POST /v1/shops` — unauthenticated by design, because it
/// creates the first account (see the endpoint's own docstring in
/// `routes_shop.py`). The owner still has to sign in afterwards with the
/// same phone; this screen's job ends at "the shop now exists."
class ShopSetupScreen extends StatefulWidget {
  const ShopSetupScreen({
    super.key,
    required this.authRepository,
    required this.googleIdToken,
    required this.onShopCreated,
    required this.onBack,
  });

  final AuthRepository authRepository;
  final String googleIdToken;

  /// Called once the shop exists, with the phone that should now sign in.
  final void Function(SignInResult result) onShopCreated;
  final VoidCallback onBack;

  @override
  State<ShopSetupScreen> createState() => _ShopSetupScreenState();
}

class _ShopSetupScreenState extends State<ShopSetupScreen> {
  final _formKey = GlobalKey<FormState>();
  final _shopNameController = TextEditingController();
  final _ownerNameController = TextEditingController();
  final _legacyPhoneController = TextEditingController();
  final _recoveryCodeController = TextEditingController();

  bool _submitting = false;
  String? _errorMessage;
  String? _recoveryCode;
  SignInResult? _createdSession;
  bool _claimExisting = false;

  @override
  void dispose() {
    _shopNameController.dispose();
    _ownerNameController.dispose();
    _legacyPhoneController.dispose();
    _recoveryCodeController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });
    try {
      final result = _claimExisting
          ? await widget.authRepository.claimGoogleShop(
              idToken: widget.googleIdToken,
              phone: _legacyPhoneController.text.trim(),
              recoveryCode: _recoveryCodeController.text.trim(),
            )
          : await widget.authRepository.createGoogleShop(
              idToken: widget.googleIdToken,
              shopName: _shopNameController.text.trim(),
              ownerName: _ownerNameController.text.trim(),
            );
      setState(() {
        _recoveryCode = result.$2;
        _createdSession = result.$1;
      });
    } on ApiException catch (e) {
      setState(() => _errorMessage = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessage = 'Server se baat nahi ho payi. ($e)');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_recoveryCode != null) {
      return _RecoveryCodeView(
        recoveryCode: _recoveryCode!,
        onContinue: () => widget.onShopCreated(_createdSession!),
      );
    }

    return Scaffold(
      appBar: AppBar(
        leading: BahiBackButton(busy: _submitting, onBack: widget.onBack),
        title: Text(
          _claimExisting
              ? 'Purani dukaan claim karein'
              : 'Apni dukaan banayein',
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_claimExisting) ...[
                TextFormField(
                  controller: _legacyPhoneController,
                  decoration: const InputDecoration(
                    labelText: 'Purane account ka mobile number',
                  ),
                  keyboardType: TextInputType.phone,
                  validator: (v) => (v == null || v.trim().length < 10)
                      ? 'Mobile number likhein'
                      : null,
                ),
                const SizedBox(height: BahiSpacing.md),
                TextFormField(
                  controller: _recoveryCodeController,
                  decoration: const InputDecoration(
                    labelText: 'Dukaan recovery code',
                  ),
                  validator: (v) => (v == null || v.trim().length < 16)
                      ? 'Recovery code likhein'
                      : null,
                ),
              ] else ...[
                TextFormField(
                  controller: _shopNameController,
                  decoration: const InputDecoration(
                    labelText: 'Dukaan ka naam',
                  ),
                  textCapitalization: TextCapitalization.words,
                  validator: (v) => (v == null || v.trim().isEmpty)
                      ? 'Dukaan ka naam likhein'
                      : null,
                ),
                const SizedBox(height: BahiSpacing.md),
                TextFormField(
                  controller: _ownerNameController,
                  decoration: const InputDecoration(labelText: 'Aapka naam'),
                  textCapitalization: TextCapitalization.words,
                  validator: (v) => (v == null || v.trim().isEmpty)
                      ? 'Apna naam likhein'
                      : null,
                ),
              ],
              const SizedBox(height: BahiSpacing.md),
              if (_errorMessage != null) ...[
                const SizedBox(height: BahiSpacing.md),
                Text(
                  _errorMessage!,
                  style: const TextStyle(
                    color: BahiColors.moneyOut,
                    fontSize: 16,
                  ),
                ),
              ],
              const SizedBox(height: BahiSpacing.lg),
              ElevatedButton(
                onPressed: _submitting ? null : _submit,
                child: _submitting
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Dukaan banayein'),
              ),
              TextButton(
                onPressed: _submitting
                    ? null
                    : () => setState(() => _claimExisting = !_claimExisting),
                child: Text(
                  _claimExisting
                      ? 'Nayi dukaan banayein'
                      : 'Meri pehle se dukaan hai',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown exactly once. The server keeps only a hash of this code — there is
/// no later screen that can show it again, so the warning here is literal,
/// not decorative copy.
class _RecoveryCodeView extends StatelessWidget {
  const _RecoveryCodeView({
    required this.recoveryCode,
    required this.onContinue,
  });

  final String recoveryCode;
  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: BahiSpacing.lg),
              Icon(Icons.shield, size: 48, color: BahiColors.attention),
              const SizedBox(height: BahiSpacing.md),
              Text(
                'Yeh code abhi likh lein',
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: BahiSpacing.sm),
              const Text(
                'Yeh dobara nahi dikhega. Agar aapka phone kho jaaye, '
                'yahi code aapki dukaan wapas dilayega.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, height: 1.4),
              ),
              const SizedBox(height: BahiSpacing.lg),
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: BahiSpacing.lg,
                  horizontal: BahiSpacing.md,
                ),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: BahiColors.attention, width: 2),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: SelectableText(
                  recoveryCode,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 2,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              const SizedBox(height: BahiSpacing.lg),
              ElevatedButton(
                onPressed: onContinue,
                child: const Text('Maine likh liya — Sign In karein'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
