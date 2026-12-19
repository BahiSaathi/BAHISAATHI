import 'package:material_ui/material_ui.dart';

import 'core/api_client.dart';
import 'core/auth_repository.dart';
import 'core/ledger_repository.dart';
import 'core/session_manager.dart';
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
  late final AuthRepository _auth = widget.authRepository ?? AuthRepository();
  late final LedgerRepository _ledger =
      widget.ledgerRepository ?? LedgerRepository();
  final _messenger = GlobalKey<ScaffoldMessengerState>();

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
      scaffoldMessengerKey: _messenger,
      home: _RootNavigator(
        authRepository: _auth,
        ledgerRepository: _ledger,
        messenger: _messenger,
      ),
    );
  }
}

enum _Screen { resuming, offline, welcome, login, shopSetup, shell }

/// A plain state-based navigator rather than a routing package: this is
/// still few enough top-level states that a router would add indirection
/// without buying anything — see the equivalent note this file carried
/// when there were only four. Once signed in, everything else is handled
/// by `AppShell`'s own nested `Navigator`, not by this switch.
class _RootNavigator extends StatefulWidget {
  const _RootNavigator({
    required this.authRepository,
    required this.ledgerRepository,
    required this.messenger,
  });

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final GlobalKey<ScaffoldMessengerState> messenger;

  @override
  State<_RootNavigator> createState() => _RootNavigatorState();
}

class _RootNavigatorState extends State<_RootNavigator> {
  _Screen _screen = _Screen.resuming;
  String? _googleIdTokenForShop;
  String? _accessTokenForSignedIn;

  /// Why the cold start could not resume (shown on the offline screen).
  Object? _resumeError;

  /// One session lifecycle for the whole app (F7.2): every authenticated
  /// request takes its token from here, so a token that expires mid-session
  /// is renewed — once, shared — instead of failing every screen.
  /// Set by a sign-in that reported no PIN for an owner; read once by the shell.
  bool _offerPinSetup = false;

  late final SessionManager _session = SessionManager(
    authRepository: widget.authRepository,
    onSessionEnded: _sessionEnded,
  );

  @override
  void initState() {
    super.initState();
    widget.authRepository.tokenSource = _session;
    widget.ledgerRepository.tokenSource = _session;
    _resumeSession();
  }

  /// The server ended the session (revoked device, expired or reused token):
  /// storage is already cleared; say so plainly and go back to the start.
  void _sessionEnded(String reason) {
    if (!mounted) return;
    final wasInUse = _screen == _Screen.shell;
    if (reason == kOfflineLimitExceeded) {
      // Offline too long: say exactly that, and go straight to sign-in. The
      // device key and local data were kept (F7.3).
      setState(() {
        _accessTokenForSignedIn = null;
        _screen = _Screen.login;
      });
      widget.messenger.currentState?.showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 8),
          content: Text(
            'Aap kaafi din se offline the. Suraksha ke liye dobara sign in '
            'karein — aapka hisaab server par surakshit hai.',
          ),
        ),
      );
      return;
    }
    setState(() {
      _accessTokenForSignedIn = null;
      _screen = _Screen.welcome;
    });
    // Mid-use, the shopkeeper needs to know why they are back at the start. On a
    // cold start the app simply opens at Welcome, as it always has (no banner).
    if (wasInUse) {
      widget.messenger.currentState?.showSnackBar(
        const SnackBar(
          content: Text(
            'Aapka session khatam ho gaya — kripya dobara sign in karein.',
          ),
        ),
      );
    }
  }

  /// Runs once, before anything is shown: a cold start with a saved session
  /// should resume straight to the shell, not make the shopkeeper sign in
  /// again every time the app is reopened.
  ///
  /// The saved access token is never trusted directly — it lives only 15
  /// minutes (`ACCESS_TOKEN_TTL_S`) — so a live one is fetched first.
  ///
  /// Only a server refusal (expired, revoked or reused token; revoked device)
  /// ends the session and returns to Welcome. Being offline, or a server
  /// error, does NOT: it used to sign out and wipe the device key, so opening
  /// the app without internet registered a brand-new device at the next
  /// sign-in (F7.2). Now the session and key are kept, and the shopkeeper is
  /// offered a retry.
  Future<void> _resumeSession() async {
    if (mounted && _screen != _Screen.resuming)
      setState(() => _screen = _Screen.resuming);
    try {
      final token = await _session.resume();
      if (!mounted) return;
      setState(() {
        _accessTokenForSignedIn = token;
        _screen = _Screen.shell;
      });
    } on SessionEndedException {
      if (!mounted) return;
      // `_sessionEnded` may already have chosen where to go (offline limit ->
      // Login); only fall back to Welcome if it did not.
      if (_screen == _Screen.resuming)
        setState(() => _screen = _Screen.welcome);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _resumeError = e;
        _screen = _Screen.offline;
      });
    }
  }

  Future<void> _signOutFromOffline() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Sign out karein?'),
        content: const Text(
          'Dobara aane ke liye phir se sign in karna hoga. Server par aapka hisaab surakshit rehta hai.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Nahi'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (sure != true) return;
    _session.reset();
    await widget.authRepository.signOut();
    if (mounted) setState(() => _screen = _Screen.welcome);
  }

  @override
  Widget build(BuildContext context) {
    switch (_screen) {
      case _Screen.resuming:
        return const BahiLoadingView(
          title: 'Getting your business details…',
          subtitle: 'This takes just a few seconds',
        );

      case _Screen.offline:
        final error = _resumeError;
        final clockWrong =
            error is ApiException &&
            error.code == 'DEVICE_ASSERTION_INVALID' &&
            '${error.details['reason']}'.contains('timestamp');
        final serverSaidNo = error is ApiException && !clockWrong;
        return Scaffold(
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(BahiSpacing.lg),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.wifi_off_rounded,
                    size: 48,
                    color: BahiColors.muted,
                  ),
                  const SizedBox(height: BahiSpacing.md),
                  Text(
                    clockWrong
                        ? 'Phone ka samay galat lag raha hai'
                        : 'Server se jud nahi paaye',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: BahiSpacing.sm),
                  Text(
                    clockWrong
                        ? 'Phone ki settings mein "automatic date & time" chalu karein, phir dobara koshish karein.'
                        : serverSaidNo
                        ? 'Server ne abhi session nahi maana. Dobara koshish karein, ya sign out karke sign in karein.'
                        : 'Internet check karke dobara koshish karein. Aap sign in hi rahenge.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 16,
                      color: BahiColors.muted,
                    ),
                  ),
                  const SizedBox(height: BahiSpacing.lg),
                  BahiPill(
                    label: 'Dobara koshish karein',
                    style: BahiPillStyle.filled,
                    onPressed: _resumeSession,
                  ),
                  const SizedBox(height: BahiSpacing.sm),
                  // Always a way out: a failure that retrying cannot fix must
                  // never trap the shopkeeper on this screen (F7.2 review).
                  TextButton(
                    onPressed: _signOutFromOffline,
                    child: const Text('Sign out karke dobara sign in karein'),
                  ),
                ],
              ),
            ),
          ),
        );

      case _Screen.welcome:
        return WelcomeScreen(
          onGetStarted: (_) => setState(() => _screen = _Screen.login),
        );

      case _Screen.login:
        return LoginScreen(
          authRepository: widget.authRepository,
          onBack: () => setState(() => _screen = _Screen.welcome),
          onCreateShop: (token) => setState(() {
            _googleIdTokenForShop = token;
            _screen = _Screen.shopSetup;
          }),
          onSignedIn: (SignInResult result) => setState(() {
            _session.adopt(result.accessToken);
            _accessTokenForSignedIn = result.accessToken;
            // An owner with no PIN is offered one straight away (F7.4): it is
            // asked for before adding a helper or removing a phone.
            _offerPinSetup = result.needsPinSetup && result.role == 'OWNER';
            _screen = _Screen.shell;
          }),
        );

      case _Screen.shopSetup:
        return ShopSetupScreen(
          authRepository: widget.authRepository,
          googleIdToken: _googleIdTokenForShop!,
          onBack: () => setState(() => _screen = _Screen.login),
          onShopCreated: (SignInResult result) => setState(() {
            _session.adopt(result.accessToken);
            _accessTokenForSignedIn = result.accessToken;
            _offerPinSetup = result.needsPinSetup && result.role == 'OWNER';
            _googleIdTokenForShop = null;
            _screen = _Screen.shell;
          }),
        );

      case _Screen.shell:
        final offerPin = _offerPinSetup;
        _offerPinSetup = false; // offered once, on this sign-in only
        return AppShell(
          authRepository: widget.authRepository,
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          offerPinSetup: offerPin,
          onSignOut: () => setState(() {
            _session.reset();
            _accessTokenForSignedIn = null;
            _screen = _Screen.welcome;
          }),
        );
    }
  }
}
