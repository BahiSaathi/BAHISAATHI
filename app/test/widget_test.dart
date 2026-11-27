// Widget tests for the Welcome screen and the root navigation shell.
//
// Everything tested here is real app code, not a mock of it — there is
// nothing to fake yet, because these two screens have no backend dependency.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:bahisaathi/app.dart';
import 'package:bahisaathi/screens/pending_setup_screen.dart';
import 'package:bahisaathi/screens/welcome_screen.dart';

void main() {
  group('WelcomeScreen', () {
    testWidgets('shows the app name and defaults to Hindi', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: WelcomeScreen(onGetStarted: (_) {})),
      );

      expect(find.text('BahiSaathi'), findsOneWidget);
      // Hindi is the default language, so its tagline is visible immediately.
      expect(find.text('आपकी दुकान का हिसाब, आवाज़ से या हाथ से'), findsOneWidget);
    });

    testWidgets('switching language changes the tagline and button label',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: WelcomeScreen(onGetStarted: (_) {})),
      );

      await tester.tap(find.text('English'));
      await tester.pump();

      expect(find.text("Your shop's hisaab, by voice or by hand"), findsOneWidget);
      expect(find.text('Get Started'), findsOneWidget);
      // The Hindi tagline should no longer be showing.
      expect(find.text('आपकी दुकान का हिसाब, आवाज़ से या हाथ से'), findsNothing);
    });

    testWidgets('Get Started reports the language that was selected',
        (tester) async {
      String? reported;
      await tester.pumpWidget(
        MaterialApp(
          home: WelcomeScreen(onGetStarted: (lang) => reported = lang.name),
        ),
      );

      await tester.tap(find.text('Hinglish'));
      await tester.pump();
      await tester.tap(find.text('Shuru Karein'));
      await tester.pump();

      expect(reported, 'hinglish');
    });
  });

  group('BahiSaathiApp root navigation', () {
    testWidgets('starts on Welcome, then moves to the honest placeholder',
        (tester) async {
      await tester.pumpWidget(const BahiSaathiApp());

      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(find.byType(PendingSetupScreen), findsNothing);

      // Hindi's default "get started" label.
      await tester.tap(find.text('शुरू करें'));
      await tester.pump();

      expect(find.byType(WelcomeScreen), findsNothing);
      expect(find.byType(PendingSetupScreen), findsOneWidget);
      // The placeholder must be honest about what it is, not a fake login.
      expect(find.text('Sign-in needs four more pieces'), findsOneWidget);
    });

    testWidgets('back from the placeholder returns to Welcome', (tester) async {
      await tester.pumpWidget(const BahiSaathiApp());
      await tester.tap(find.text('शुरू करें'));
      await tester.pump();

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();

      expect(find.byType(WelcomeScreen), findsOneWidget);
    });
  });
}
