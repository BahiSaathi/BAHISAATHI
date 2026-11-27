import 'package:material_ui/material_ui.dart';

import 'core/app_language.dart';
import 'screens/pending_setup_screen.dart';
import 'screens/welcome_screen.dart';
import 'theme/app_theme.dart';

/// The whole app, today: Welcome, then an honest placeholder for Login.
///
/// As each of the 17 planned screens gets real backend support, it is added
/// here. Nothing is routed to until it does real work — see
/// `docs/PROGRESS.md` for which screen is unblocked by which milestone.
class BahiSaathiApp extends StatefulWidget {
  const BahiSaathiApp({super.key});

  @override
  State<BahiSaathiApp> createState() => _BahiSaathiAppState();
}

class _BahiSaathiAppState extends State<BahiSaathiApp> {
  final _language = AppLanguageController();

  @override
  void dispose() {
    _language.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BahiSaathi',
      debugShowCheckedModeBanner: false,
      theme: buildBahiTheme(),
      home: _RootNavigator(language: _language),
    );
  }
}

/// A plain two-state navigator rather than a routing package: there are two
/// screens today. A router is worth adopting once there are enough screens
/// for named routes and deep links to matter, not before.
class _RootNavigator extends StatefulWidget {
  const _RootNavigator({required this.language});

  final AppLanguageController language;

  @override
  State<_RootNavigator> createState() => _RootNavigatorState();
}

class _RootNavigatorState extends State<_RootNavigator> {
  bool _pastWelcome = false;

  @override
  Widget build(BuildContext context) {
    if (!_pastWelcome) {
      return WelcomeScreen(
        onGetStarted: (language) {
          widget.language.value = language;
          setState(() => _pastWelcome = true);
        },
      );
    }
    return PendingSetupScreen(
      onBack: () => setState(() => _pastWelcome = false),
    );
  }
}
