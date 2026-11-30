/// BahiSaathi's design system: colors, typography and spacing.
///
/// Built for the audience described when these screens were planned: shop owners
/// who may not be comfortable with complicated apps, often on older or cheaper
/// Android phones. Every choice here follows directly from that:
///
/// - Text is larger than a typical app's default, because small text is the
///   single biggest barrier for a user who isn't confident with phones.
/// - Color always means the same thing everywhere: green is money coming in,
///   red is money owed or going out, grey is neutral information. A screen
///   should never need you to read the label to know whether a number is good
///   or bad news.
/// - Tap targets are large. `kMinTouchTarget` is used instead of Flutter's
///   smaller defaults wherever this app places its own buttons.
library;

import 'package:material_ui/material_ui.dart';

/// The smallest a tappable thing is allowed to be in this app. Larger than
/// Flutter's own default (48) and larger than Android's own minimum (48dp),
/// because the target audience is explicitly not confident, precise phone users.
const double kMinTouchTarget = 56.0;

/// Money semantics. These three colors are the only ones this app uses to mean
/// "good", "bad" or "neutral" — never repurposed for anything else, so a user
/// who has learned "red means I owe money" is never shown red for something
/// unrelated.
abstract final class BahiColors {
  /// Money coming in: a cash sale, a payment received, stock received.
  static const Color moneyIn = Color(0xFF1B8A5A);

  /// Money owed or going out: udhaar, an expense, a payment made.
  static const Color moneyOut = Color(0xFFC62828);

  /// Attention without being an error: low stock, a pending approval,
  /// a stale/offline figure.
  static const Color attention = Color(0xFFB8860B);

  /// The brand color. Used for primary actions and the app's own chrome, never
  /// for money meaning — so it can't be confused with "in" or "out".
  static const Color brand = Color(0xFF187A59);

  static const Color surface = Color(0xFFFAFAF8);
  static const Color surfaceDark = Color(0xFF121412);

  // Neutrals for the card-on-canvas layout. None of these carries money
  // meaning, so they never compete with moneyIn / moneyOut.

  /// The warm page background every tab and pushed screen sits on.
  static const Color canvas = Color(0xFFF7F4ED);

  /// Cards, sheets and fields — always on top of [canvas].
  static const Color card = Colors.white;
  static const Color cardBorder = Color(0xFFE9E5DC);

  /// Primary text, and the quieter secondary text under it.
  static const Color ink = Color(0xFF26231F);
  static const Color muted = Color(0xFF7A746B);

  /// The brand at low strength: tonal buttons, chips, icon tiles.
  static const Color brandTint = Color(0xFFE2F3EC);
}

/// The app's one theme. Light only for now — the shops this is built for work
/// in bright daylight storefronts, where a light, high-contrast screen reads
/// better than a dark one. Dark mode is not ruled out later; it is just not
/// what the first real users need.
ThemeData buildBahiTheme() {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: BahiColors.brand,
    brightness: Brightness.light,
  );

  final base = ThemeData(
    useMaterial3: true,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: BahiColors.canvas,
  );

  return base.copyWith(
    textTheme: base.textTheme.copyWith(
      // Headline figures: a bill total, today's balance. The single most
      // important number on a screen is always the biggest thing on it.
      headlineLarge: base.textTheme.headlineLarge?.copyWith(
        fontSize: 40,
        fontWeight: FontWeight.w700,
      ),
      // Screen titles and section headers.
      titleLarge: base.textTheme.titleLarge?.copyWith(
        fontSize: 22,
        fontWeight: FontWeight.w600,
      ),
      // Ordinary body text, deliberately larger than Flutter's own default
      // (16) so a label like "Customer name" is comfortable to read at a
      // glance, not just legible up close.
      bodyLarge: base.textTheme.bodyLarge?.copyWith(fontSize: 18),
      bodyMedium: base.textTheme.bodyMedium?.copyWith(fontSize: 16),
      labelLarge: base.textTheme.labelLarge?.copyWith(
        fontSize: 18,
        fontWeight: FontWeight.w600,
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        minimumSize: const Size.fromHeight(kMinTouchTarget),
        textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(kMinTouchTarget),
        textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(color: colorScheme.outlineVariant),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(color: colorScheme.primary, width: 2),
      ),
      labelStyle: const TextStyle(fontSize: 16),
    ),
    appBarTheme: const AppBarTheme(
      centerTitle: false,
      elevation: 0,
      scrolledUnderElevation: 0,
      backgroundColor: BahiColors.canvas,
      foregroundColor: BahiColors.ink,
      titleTextStyle: TextStyle(
        fontSize: 22,
        fontWeight: FontWeight.w700,
        color: BahiColors.ink,
      ),
    ),
    cardTheme: CardThemeData(
      color: BahiColors.card,
      elevation: 1,
      shadowColor: const Color(0x14000000),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: BahiColors.cardBorder),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: BahiColors.canvas,
      showDragHandle: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: BahiColors.canvas,
      indicatorColor: BahiColors.brandTint,
      surfaceTintColor: Colors.transparent,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 13,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? BahiColors.brand
              : BahiColors.muted,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          color: states.contains(WidgetState.selected)
              ? BahiColors.brand
              : BahiColors.muted,
        ),
      ),
    ),
  );
}

/// Consistent spacing scale, so every screen uses the same gaps rather than
/// each one inventing its own numbers.
abstract final class BahiSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 24;
  static const double xl = 32;
}
