import 'package:material_ui/material_ui.dart';

import '../core/app_language.dart';
import '../theme/app_theme.dart';

/// Screen 1 of the approved plan: first impression, pick a language.
///
/// By design this is the only screen with no backend dependency at all, so it
/// is also the first thing a new install shows while everything else is
/// still loading or (today) still being built.
class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key, required this.onGetStarted});

  /// Called once a language is chosen and the owner taps "Get Started".
  /// The caller decides where that leads — this screen only collects the
  /// language choice, it does not know what comes next.
  final void Function(AppLanguage language) onGetStarted;

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  AppLanguage _selected = AppLanguage.hindi;

  static const Map<AppLanguage, _WelcomeCopy> _copy = {
    AppLanguage.hindi: _WelcomeCopy(
      tagline: 'आपकी दुकान का हिसाब, आवाज़ से या हाथ से',
      getStarted: 'शुरू करें',
    ),
    AppLanguage.hinglish: _WelcomeCopy(
      tagline: 'Aapki dukaan ka hisaab, awaaz se ya haath se',
      getStarted: 'Shuru Karein',
    ),
    AppLanguage.english: _WelcomeCopy(
      tagline: "Your shop's hisaab, by voice or by hand",
      getStarted: 'Get Started',
    ),
  };

  @override
  Widget build(BuildContext context) {
    final copy = _copy[_selected]!;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg),
          child: Column(
            children: [
              const Spacer(flex: 2),
              const _Logo(),
              const SizedBox(height: BahiSpacing.lg),
              Text(
                'BahiSaathi',
                style: Theme.of(context).textTheme.headlineLarge
                    ?.copyWith(color: BahiColors.brand),
              ),
              const SizedBox(height: BahiSpacing.md),
              Text(
                copy.tagline,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              const Spacer(flex: 2),
              Text(
                'भाषा चुनें · Choose your language',
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: Colors.black54),
              ),
              const SizedBox(height: BahiSpacing.sm),
              Wrap(
                spacing: BahiSpacing.sm,
                alignment: WrapAlignment.center,
                children: AppLanguage.values
                    .map(
                      (lang) => _LanguageChip(
                        language: lang,
                        selected: lang == _selected,
                        onSelected: () => setState(() => _selected = lang),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: BahiSpacing.lg),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () => widget.onGetStarted(_selected),
                  child: Text(copy.getStarted),
                ),
              ),
              const SizedBox(height: BahiSpacing.lg),
            ],
          ),
        ),
      ),
    );
  }
}

class _WelcomeCopy {
  const _WelcomeCopy({required this.tagline, required this.getStarted});
  final String tagline;
  final String getStarted;
}

class _LanguageChip extends StatelessWidget {
  const _LanguageChip({
    required this.language,
    required this.selected,
    required this.onSelected,
  });

  final AppLanguage language;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: language.englishLabel,
      child: ChoiceChip(
        label: Text(language.nativeLabel, style: const TextStyle(fontSize: 16)),
        selected: selected,
        onSelected: (_) => onSelected(),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        labelStyle: TextStyle(
          color: selected ? Colors.white : Colors.black87,
          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
        ),
        selectedColor: BahiColors.brand,
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: selected ? BahiColors.brand : Colors.black12),
        ),
      ),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 280,
      height: 188,
      decoration: BoxDecoration(
        color: const Color(0xFF030806),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: BahiColors.brand.withValues(alpha: 0.24)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x24187859),
            blurRadius: 32,
            offset: Offset(0, 14),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Image.asset(
        'assets/brand/bahisaathi-logo.png',
        fit: BoxFit.contain,
        semanticLabel: 'BahiSaathi logo',
        errorBuilder: (context, error, stackTrace) => const Center(
          child: Icon(
            Icons.menu_book_rounded,
            size: 64,
            color: BahiColors.brandTint,
          ),
        ),
      ),
    );
  }
}
