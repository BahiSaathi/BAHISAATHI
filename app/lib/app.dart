import 'package:material_ui/material_ui.dart';

import 'core/api_client.dart';
import 'core/auth_repository.dart';
import 'core/ledger_repository.dart';
import 'screens/login_screen.dart';
import 'screens/shop_setup_screen.dart';
import 'screens/welcome_screen.dart';
import 'theme/app_theme.dart';
import 'widgets/app_shell.dart';
import 'widgets/ui_kit.dart';

/// The whole app, today: Welcome, Shop Setup, Login, and the bottom-nav
/// shell (Home/Parties/Bills/Items/More) that everything else lives inside
/// once signed in — see `widgets/app_shell.dart`.
class BahiSaathiApp extends StatefulWidget {
  const BahiSaathiApp({super.key, this.authRepository, this.ledgerRepository});

  final AuthRepository? authRepository;
  final LedgerRepository? ledgerRepository;

  @override
  State<BahiSaathiApp> createState() => _BahiSaathiAppState();
}

class _BahiSaathiAppState extends State<BahiSaathiApp> {
  late final AuthRepository _auth =
      widget.authRepository ?? AuthRepository();
  late final LedgerRepository _ledger =
      widget.ledgerRepository ?? LedgerRepository();

  @override
  void dispose() {
    _auth.dispose();
    _ledger.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BahiSaathi',
      debugShowCheckedModeBanner: false,
      theme: buildBahiTheme(),
      home: _RootNavigator(authRepository: _auth, ledgerRepository: _ledger),
    );
  }
}

enum _Screen {
  resuming,
  welcome,
  login,
  shopSetup,
  shell,
}

/// A plain state-based navigator rather than a routing package: this is
/// still few enough top-level states that a router would add indirection
/// without buying anything — see the equivalent note this file carried
/// when there were only four. Once signed in, everything else is handled
/// by `AppShell`'s own nested `Navigator`, not by this switch.
class _RootNavigator extends StatefulWidget {
  const _RootNavigator({required this.authRepository, required this.ledgerRepository});

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;

  @override
  State<_RootNavigator> createState() => _RootNavigatorState();
}

class _RootNavigatorState extends State<_RootNavigator> {
  _Screen _screen = _Screen.resuming;
  String? _phoneForLogin;
  String? _accessTokenForSignedIn;

  @override
  void initState() {
    super.initState();
    _resumeSession();
  }

  /// Runs once, before anything is shown: a cold start with a saved session
  /// should resume straight to the shell, not make the shopkeeper sign in
  /// again every time the app is reopened.
  ///
  /// The saved access token is never trusted directly — it lives only 15
  /// minutes (`ACCESS_TOKEN_TTL_S`) and a relaunch is very likely to be well
  /// past that — so a live one is always fetched first via
  /// `AuthRepository.refreshSession()`. Any failure (an expired or revoked
  /// refresh token, a revoked device, no network, anything at all) is
  /// treated identically: the stored session is cleared and the app falls
  /// back to Welcome, indistinguishable from a fresh install. There is no
  /// error state to show here — a confusing failure on a simple cold start
  /// would be worse than silently asking the shopkeeper to sign in again.
  Future<void> _resumeSession() async {
    final session = await widget.authRepository.currentSession();
    if (session == null) {
      if (mounted) setState(() => _screen = _Screen.welcome);
      return;
    }
    try {
      final refreshed = await widget.authRepository.refreshSession();
      if (!mounted) return;
      setState(() {
        _accessTokenForSignedIn = refreshed.accessToken;
        _screen = _Screen.shell;
      });
    } catch (_) {
      await widget.authRepository.signOut();
      if (!mounted) return;
      setState(() => _screen = _Screen.welcome);
    }
  }

  @override
  Widget build(BuildContext context) {
    switch (_screen) {
      case _Screen.resuming:
        return const BahiLoadingView(
          title: 'Getting your business details…',
          subtitle: 'This takes just a few seconds',
        );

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
            _screen = _Screen.shell;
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

      case _Screen.shell:
        return AppShell(
          authRepository: widget.authRepository,
          ledgerRepository: widget.ledgerRepository,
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
