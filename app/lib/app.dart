import 'package:material_ui/material_ui.dart';

import 'core/api_client.dart';
import 'core/auth_repository.dart';
import 'screens/login_screen.dart';
import 'screens/shop_setup_screen.dart';
import 'screens/signed_in_screen.dart';
import 'screens/welcome_screen.dart';
import 'theme/app_theme.dart';

/// The whole app, today: Welcome, Shop Setup, Login, and a signed-in screen
/// that proves the session is real by calling the actual backend.
///
/// As each of the remaining 13 planned screens gets real backend support, it
/// is added here. Nothing is routed to until it does real work — see
/// `docs/PROGRESS.md` for which screen is unblocked by which milestone.
class BahiSaathiApp extends StatefulWidget {
  const BahiSaathiApp({super.key, this.authRepository});

  final AuthRepository? authRepository;

  @override
  State<BahiSaathiApp> createState() => _BahiSaathiAppState();
}

class _BahiSaathiAppState extends State<BahiSaathiApp> {
  late final AuthRepository _auth =
      widget.authRepository ?? AuthRepository();

  @override
  void dispose() {
    _auth.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BahiSaathi',
      debugShowCheckedModeBanner: false,
      theme: buildBahiTheme(),
      home: _RootNavigator(authRepository: _auth),
    );
  }
}

enum _Screen { welcome, login, shopSetup, signedIn }

/// A plain state-based navigator rather than a routing package: five
/// screens exist today. A router earns its keep once there are enough
/// screens for named routes and deep links to matter, not before.
class _RootNavigator extends StatefulWidget {
  const _RootNavigator({required this.authRepository});

  final AuthRepository authRepository;

  @override
  State<_RootNavigator> createState() => _RootNavigatorState();
}

class _RootNavigatorState extends State<_RootNavigator> {
  _Screen _screen = _Screen.welcome;
  String? _phoneForLogin;
  String? _accessTokenForSignedIn;

  @override
  Widget build(BuildContext context) {
    switch (_screen) {
      case _Screen.welcome:
        return WelcomeScreen(
          onGetStarted: (_) => setState(() => _screen = _Screen.login),
        );

      case _Screen.login:
        return LoginScreen(
          authRepository: widget.authRepository,
          initialPhone: _phoneForLogin,
          onBack: () => setState(() => _screen = _Screen.welcome),
          onCreateShop: () => setState(() => _screen = _Screen.shopSetup),
          onSignedIn: (SignInResult result) => setState(() {
            _accessTokenForSignedIn = result.accessToken;
            _screen = _Screen.signedIn;
          }),
        );

      case _Screen.shopSetup:
        return ShopSetupScreen(
          authRepository: widget.authRepository,
          onBack: () => setState(() => _screen = _Screen.login),
          onShopCreated: (phone) => setState(() {
            _phoneForLogin = phone;
            _screen = _Screen.login;
          }),
        );

      case _Screen.signedIn:
        return SignedInScreen(
          authRepository: widget.authRepository,
          accessToken: _accessTokenForSignedIn!,
          onSignOut: () => setState(() {
            _accessTokenForSignedIn = null;
            _phoneForLogin = null;
            _screen = _Screen.welcome;
          }),
        );
    }
  }
}
