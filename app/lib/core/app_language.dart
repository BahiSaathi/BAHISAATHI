/// The three languages named in the product scope (`docs/ARCHITECTURE.md`):
/// Hindi, Hinglish and English.
///
/// This is deliberately small — a label chosen on the Welcome screen, not a
/// full translation framework. Building that framework now, before any screen
/// past Welcome exists, would be solving a problem no screen has yet. When a
/// second screen needs translated strings, this is the seam to grow from.
///
/// Odia is not offered here. The project's own docs only name Hindi, Hinglish
/// and English; Odia came up only in a later conversation and was flagged as
/// an open question, not confirmed. Adding it to a selector would quietly
/// settle something that is still the owner's decision.
library;

import 'package:material_ui/material_ui.dart' show ValueNotifier;

enum AppLanguage {
  english('English', 'English'),
  hindi('हिंदी', 'Hindi'),
  hinglish('Hinglish', 'Hinglish');

  const AppLanguage(this.nativeLabel, this.englishLabel);

  /// What this option is called in its own language, shown on the button.
  final String nativeLabel;

  /// What this option is called in English, used only for accessibility
  /// labels / semantics, never shown as the button's own text.
  final String englishLabel;
}

/// Holds the chosen language for the rest of the app session.
///
/// A [ValueNotifier] rather than a state-management package: the whole app
/// has exactly one piece of shared state so far (the language), and adding a
/// dependency to manage one value would be solving tomorrow's problem with
/// today's permission to install packages.
class AppLanguageController extends ValueNotifier<AppLanguage> {
  AppLanguageController() : super(AppLanguage.hindi);
}
