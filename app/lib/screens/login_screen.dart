import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../theme/app_theme.dart';

/// Screen 2 of the approved plan: phone + OTP sign-in.
///
/// Calls the real `/v1/auth/otp/request` and `/v1/auth/otp/verify`. A code
/// for a phone with no shop fails with the same OTP_INVALID the server
/// gives for a wrong code (`auth/service.py`'s own enumeration-safety
/// design) — this screen does not try to tell the two apart either, and
/// instead offers "create a shop" as a visible alternative, not a hidden one.
class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.authRepository,
    required this.onSignedIn,
    required this.onCreateShop,
    required this.onBack,
    this.initialPhone,
  });

  final AuthRepository authRepository;
  final void Function(SignInResult result) onSignedIn;
  final VoidCallback onCreateShop;
  final VoidCallback onBack;

  /// Pre-fills the phone field — used right after shop creation, so the
  /// owner is not asked to type the same number twice in one minute.
  final String? initialPhone;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

enum _Step { phone, code }

class _LoginScreenState extends State<LoginScreen> {
  final _phoneController = TextEditingController();
  final _codeController = TextEditingController();

  _Step _step = _Step.phone;
  bool _busy = false;
  String? _errorMessage;
  String? _requestId;
  bool? _deliveredToPhone;
  String? _sender;

  @override
  void initState() {
    super.initState();
    if (widget.initialPhone != null) {
      _phoneController.text = widget.initialPhone!;
    }
  }

  @override
  void dispose() {
    _phoneController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _sendCode() async {
    final digits = _phoneController.text.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 10) {
      setState(() => _errorMessage = '10 digit ka mobile number likhein');
      return;
    }
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    try {
      final result = await widget.authRepository.requestOtp(digits);
      // A fresh request means any code the user typed for a previous one is
      // now meaningless — left in place, it would be silently resubmitted
      // against the new request_id and fail as "wrong code" even when typed
      // correctly, with nothing on screen explaining why.
      _codeController.clear();
      setState(() {
        _requestId = result.requestId;
        _deliveredToPhone = result.deliveredToPhone;
        _sender = result.sender;
        _step = _Step.code;
      });
    } on ApiException catch (e) {
      setState(() => _errorMessage = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessage = 'Server se baat nahi ho payi. ($e)');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verifyCode() async {
    if (_codeController.text.trim().isEmpty) {
      setState(() => _errorMessage = 'Code likhein');
      return;
    }
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    try {
      final digits = _phoneController.text.replaceAll(RegExp(r'\D'), '');
      final result = await widget.authRepository.verifyOtpAndSignIn(
        requestId: _requestId!,
        code: _codeController.text.trim(),
        phone: digits,
      );
      widget.onSignedIn(result);
    } on ApiException catch (e) {
      setState(() => _errorMessage = e.messageHi);
    } on ApiProtocolException catch (e) {
      setState(() => _errorMessage = 'Server se baat nahi ho payi. ($e)');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: _step == _Step.code
              ? () => setState(() => _step = _Step.phone)
              : widget.onBack,
        ),
        title: const Text('Sign In'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _step == _Step.phone ? _phoneStep() : _codeStep(),
        ),
      ),
    );
  }

  List<Widget> _phoneStep() {
    return [
      const SizedBox(height: BahiSpacing.lg),
      Text(
        'Apna mobile number likhein',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _phoneController,
        decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
        keyboardType: TextInputType.phone,
        maxLength: 10,
        autofocus: true,
      ),
      if (_errorMessage != null) ..._errorView(),
      const SizedBox(height: BahiSpacing.lg),
      ElevatedButton(
        onPressed: _busy ? null : _sendCode,
        child: _busy ? _spinner() : const Text('Code bhejein'),
      ),
      const SizedBox(height: BahiSpacing.md),
      TextButton(
        onPressed: widget.onCreateShop,
        child: const Text('Nayi dukaan banayein'),
      ),
    ];
  }

  List<Widget> _codeStep() {
    return [
      const SizedBox(height: BahiSpacing.lg),
      Text(
        'Code likhein',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: BahiSpacing.sm),
      Text(
        '+91 ${_phoneController.text} par bheja gaya code likhein',
        style: const TextStyle(fontSize: 16, color: Colors.black54),
      ),
      if (_deliveredToPhone == false) ...[
        const SizedBox(height: BahiSpacing.sm),
        Container(
          padding: const EdgeInsets.all(BahiSpacing.sm),
          decoration: BoxDecoration(
            color: BahiColors.attention.withAlpha(30),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            'Yeh code SMS se nahi bheja gaya (dev mode: $_sender). '
            'Server ke log mein dekhein.',
            style: const TextStyle(fontSize: 14),
          ),
        ),
      ],
      const SizedBox(height: BahiSpacing.md),
      TextField(
        controller: _codeController,
        decoration: const InputDecoration(labelText: 'Code'),
        keyboardType: TextInputType.number,
        maxLength: 8,
        autofocus: true,
      ),
      if (_errorMessage != null) ..._errorView(),
      const SizedBox(height: BahiSpacing.lg),
      ElevatedButton(
        onPressed: _busy ? null : _verifyCode,
        child: _busy ? _spinner() : const Text('Sign In'),
      ),
    ];
  }

  List<Widget> _errorView() => [
        const SizedBox(height: BahiSpacing.md),
        Text(
          _errorMessage!,
          style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
        ),
      ];

  Widget _spinner() => const SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
}
