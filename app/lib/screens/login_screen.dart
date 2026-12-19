import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:google_sign_in/google_sign_in.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../core/google_web_button_stub.dart'
    if (dart.library.js_interop) '../core/google_web_button_web.dart'
    as google_web;
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

const _googleWebClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.authRepository,
    required this.onSignedIn,
    required this.onCreateShop,
    required this.onBack,
  });
  final AuthRepository authRepository;
  final void Function(SignInResult result) onSignedIn;
  final void Function(String idToken) onCreateShop;
  final VoidCallback onBack;
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  bool _busy = false;
  bool _webReady = false;
  StreamSubscription<GoogleSignInAuthenticationEvent>? _googleEvents;
  String? _error;

  // Demo login (login ID + PIN), shown only where the server has it switched on.
  bool _demo = false;
  bool _demoSignUp = false;
  final _loginId = TextEditingController();
  final _pin = TextEditingController();
  final _shopName = TextEditingController();
  final _ownerName = TextEditingController();

  @override
  void initState() {
    super.initState();
    widget.authRepository.demoLoginEnabled().then((on) {
      if (!mounted) return;
      setState(() => _demo = on);
      if (!on && kIsWeb) _initializeWebGoogle();
    });
  }

  Future<void> _submitDemo() async {
    final id = _loginId.text.trim().toLowerCase();
    final pin = _pin.text.trim();
    String? problem;
    if (!RegExp(r'^[a-z0-9_.]{3,32}$').hasMatch(id)) {
      problem = 'Login ID: 3-32 akshar — a-z, 0-9, _ ya . (jaise ramesh_kirana)';
    } else if (_demoSignUp && !RegExp(r'^\d{4}$').hasMatch(pin)) {
      // A new PIN is exactly 4 digits (D-064).
      problem = 'PIN 4 ankon ka rakhein';
    } else if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      // Signing in: a PIN chosen before the 4-digit rule may be up to 6 digits.
      problem = 'PIN 4 se 6 ankon ka hota hai';
    } else if (_demoSignUp && (_shopName.text.trim().isEmpty || _ownerName.text.trim().isEmpty)) {
      problem = 'Dukaan ka naam aur apna naam bhariye';
    }
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await widget.authRepository.demoAuth(
        loginId: id,
        pin: pin,
        shopName: _demoSignUp ? _shopName.text.trim() : null,
        ownerName: _demoSignUp ? _ownerName.text.trim() : null,
      );
      if (mounted) widget.onSignedIn(session);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = switch (e.details['reason']) {
            'login_taken' => 'Yeh Login ID pehle se liya hua hai. Doosra chuniye ya Sign in karein.',
            // One plain line; a lock-out or anything else is said as the server says it.
            _ => !_demoSignUp && e.code == 'PIN_INVALID' ? 'Login ID ya PIN galat hai.' : e.messageHi,
          });
    } catch (_) {
      if (mounted) setState(() => _error = 'Server se baat nahi ho payi.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _demoForm() {
    const gap = SizedBox(height: BahiSpacing.sm + 4);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Sign in'), icon: Icon(Icons.login_rounded)),
            ButtonSegment(value: true, label: Text('Nayi dukaan'), icon: Icon(Icons.storefront_rounded)),
          ],
          selected: {_demoSignUp},
          onSelectionChanged: _busy
              ? null
              : (v) => setState(() {
                    _demoSignUp = v.first;
                    _error = null;
                  }),
        ),
        const SizedBox(height: BahiSpacing.md),
        if (_demoSignUp) ...[
          TextField(
            controller: _shopName,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(labelText: 'Dukaan ka naam', hintText: 'Jaise: Sharma Kirana'),
          ),
          gap,
          TextField(
            controller: _ownerName,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(labelText: 'Aapka naam'),
          ),
          gap,
        ],
        TextField(
          controller: _loginId,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Login ID', hintText: 'jaise: sharma_kirana'),
        ),
        gap,
        TextField(
          controller: _pin,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: _demoSignUp ? 4 : 6,
          decoration: InputDecoration(labelText: _demoSignUp ? 'PIN (4 ank)' : 'PIN', counterText: ''),
          onSubmitted: (_) => _submitDemo(),
        ),
        const SizedBox(height: BahiSpacing.md),
        ElevatedButton(
          onPressed: _busy ? null : _submitDemo,
          child: _busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(_demoSignUp ? 'Dukaan banayein' : 'Sign in'),
        ),
        const SizedBox(height: BahiSpacing.sm),
        const Text(
          'Demo mode: Google ya OTP ke bina. Yahan sirf demo data daalein.',
          textAlign: TextAlign.center,
          style: TextStyle(color: BahiColors.muted, fontSize: 13),
        ),
      ],
    );
  }

  Future<void> _initializeWebGoogle() async {
    if (_googleWebClientId.isEmpty) {
      setState(
        () =>
            _error = 'Browser sign-in ke liye web OAuth client ID missing hai.',
      );
      return;
    }
    try {
      final google = GoogleSignIn.instance;
      await google.initialize(clientId: _googleWebClientId);
      _googleEvents = google.authenticationEvents.listen(
        (event) {
          if (event is GoogleSignInAuthenticationEventSignIn) {
            final token = event.user.authentication.idToken;
            if (token != null && token.isNotEmpty) _submitGoogleToken(token);
          }
        },
        onError: (_) {
          if (mounted) {
            setState(() => _error = 'Google sign-in abhi kaam nahi kar raha.');
          }
        },
      );
      if (mounted) setState(() => _webReady = true);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Google web OAuth setup check karein.');
      }
    }
  }

  @override
  void dispose() {
    _googleEvents?.cancel();
    _loginId.dispose();
    _pin.dispose();
    _shopName.dispose();
    _ownerName.dispose();
    super.dispose();
  }

  Future<void> _continueWithGoogle() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final google = GoogleSignIn.instance;
      await google.initialize(
        serverClientId: _googleWebClientId.isEmpty ? null : _googleWebClientId,
      );
      if (!google.supportsAuthenticate()) {
        throw StateError('Use the Google button for browser sign-in.');
      }
      final account = await google.authenticate();
      final idToken = account.authentication.idToken;
      if (idToken == null || idToken.isEmpty) {
        throw StateError('Google did not return an ID token.');
      }
      await _submitGoogleToken(idToken, alreadyBusy: true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } on GoogleSignInException catch (e) {
      if (mounted && e.code != GoogleSignInExceptionCode.canceled) {
        setState(
          () => _error = 'Google sign-in abhi taiyar nahi hai. Client ID setup check karein.',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error =
              'Sign-in nahi ho paya. Internet aur Google setup check karein.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submitGoogleToken(
    String idToken, {
    bool alreadyBusy = false,
  }) async {
    if (!mounted || (_busy && !alreadyBusy)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await widget.authRepository.signInWithGoogle(idToken);
      if (!mounted) return;
      if (session == null) {
        widget.onCreateShop(idToken);
      } else {
        widget.onSignedIn(session);
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Sign-in nahi ho paya. Backend aur OAuth setup check karein.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      leading: BahiBackButton(busy: _busy, onBack: widget.onBack),
      title: const Text('Sign In'),
    ),
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(
                Icons.account_circle_outlined,
                size: 64,
                color: BahiColors.brand,
              ),
              const SizedBox(height: BahiSpacing.md),
              Text(
                _demo ? 'Login ID aur PIN se aayiye' : 'Google account se sign in karein',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: BahiSpacing.sm),
              if (!_demo)
                const Text(
                  'Pehli baar? Aap apni dukaan bana sakte hain. Existing dukaan ke liye owner invitation ya recovery code chahiye.',
                  textAlign: TextAlign.center,
                ),
              if (_error != null) ...[
                const SizedBox(height: BahiSpacing.md),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: BahiColors.moneyOut),
                ),
              ],
              const SizedBox(height: BahiSpacing.lg),
              if (_demo)
                _demoForm()
              else if (kIsWeb)
                _webReady
                    ? google_web.buildGoogleWebButton()
                    : const Center(child: CircularProgressIndicator())
              else
                ElevatedButton.icon(
                  onPressed: _busy ? null : _continueWithGoogle,
                  icon: _busy
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.g_mobiledata),
                  label: Text(_busy ? 'Connecting…' : 'Continue with Google'),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
