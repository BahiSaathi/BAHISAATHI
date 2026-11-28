import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// "Bill banana seekhein" onboarding card from the reference app. Purely a
/// static intro — no voice/speech backend exists anywhere in this project
/// (out of scope project-wide), so this leads only into the UI-shell
/// recording screen, never into real transcription.
class VoiceBillIntroScreen extends StatelessWidget {
  const VoiceBillIntroScreen({super.key, required this.onStart, required this.onBack});

  final VoidCallback onStart;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back), tooltip: 'Back', onPressed: onBack),
      ),
      body: Padding(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircleAvatar(
              radius: 56,
              backgroundColor: BahiColors.brand,
              child: Icon(Icons.mic, color: Colors.white, size: 48),
            ),
            const SizedBox(height: BahiSpacing.lg),
            Text(
              'Bill banana seekhein',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineLarge?.copyWith(fontSize: 26),
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Bol kar bill banayein — item, rashi, sab bol ke likh sakte hain.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 16, color: Colors.black54),
            ),
            const SizedBox(height: BahiSpacing.xl),
            ElevatedButton(onPressed: onStart, child: const Text('Shuru Karein')),
          ],
        ),
      ),
    );
  }
}
