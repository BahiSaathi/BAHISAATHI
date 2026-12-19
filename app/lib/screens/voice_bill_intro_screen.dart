import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// "Bill banana seekhein" — the tutorial sheet that opens from "Add New
/// Sale", laid out as in the reference: illustration card, headline,
/// three-step stepper, one primary action, and a reassurance line.
///
/// No speech-to-text exists anywhere in this project yet, so the copy says
/// so instead of promising a bill "in 10 seconds": the voice screen is a
/// preview, and typing is the path that actually produces a bill today.
Future<void> showBillTutorialSheet(
  BuildContext context, {
  required VoidCallback onStartVoice,
  required VoidCallback onType,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    builder: (sheetContext) => _BillTutorialSheet(
      onStartVoice: () {
        Navigator.pop(sheetContext);
        onStartVoice();
      },
      onType: () {
        Navigator.pop(sheetContext);
        onType();
      },
    ),
  );
}

class _BillTutorialSheet extends StatelessWidget {
  const _BillTutorialSheet({required this.onStartVoice, required this.onType});

  final VoidCallback onStartVoice;
  final VoidCallback onType;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.lg, BahiSpacing.lg, BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Bill banana seekhein',
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: BahiColors.ink),
                  ),
                ),
                BahiCircleButton(
                  icon: Icons.close,
                  tooltip: 'Band karein',
                  size: 48,
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.lg),
            const _Illustration(),
            const SizedBox(height: BahiSpacing.lg),
            const Text(
              'Boliye,',
              style: TextStyle(fontSize: 34, height: 1.1, fontWeight: FontWeight.w800, color: BahiColors.ink),
            ),
            const Text(
              'app likh degi',
              style: TextStyle(fontSize: 34, height: 1.15, fontWeight: FontWeight.w800, color: BahiColors.brand),
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Mic par tap karke boliye — jo aap bolenge woh likhkar dikhega. '
              'Entry abhi aap khud bharenge: awaaz se bill bharna agle charan mein aayega.',
              style: TextStyle(fontSize: 17, height: 1.4, color: BahiColors.muted),
            ),
            const SizedBox(height: BahiSpacing.lg),
            const _Stepper(),
            const SizedBox(height: BahiSpacing.lg),
            BahiPill(
              label: 'Bolkar dekhiye',
              icon: Icons.mic_none_rounded,
              style: BahiPillStyle.filled,
              expand: true,
              onPressed: onStartVoice,
            ),
            const SizedBox(height: BahiSpacing.sm),
            TextButton.icon(
              onPressed: onType,
              icon: const Icon(Icons.keyboard_outlined),
              label: const Text('Type karke banaiye'),
            ),
            const SizedBox(height: BahiSpacing.xs),
            const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.verified_user_outlined, size: 18, color: BahiColors.brand),
                SizedBox(width: 6),
                Flexible(
                  child: Text(
                    'Save karne se pehle sab check kar sakte hain',
                    style: TextStyle(fontSize: 15, color: BahiColors.muted),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// A drawn stand-in for the reference's photo banner: a speaking waveform
/// flowing into a bill on a phone. Drawn rather than an image so the app
/// ships no invented artwork.
class _Illustration extends StatelessWidget {
  const _Illustration();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 190,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: BahiColors.cardBorder),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [BahiColors.brandTint, Colors.white],
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg),
      child: Row(
        children: [
          const CircleAvatar(
            radius: 36,
            backgroundColor: BahiColors.brand,
            child: Icon(Icons.record_voice_over_rounded, color: Colors.white, size: 36),
          ),
          const SizedBox(width: BahiSpacing.sm),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final h in const [14.0, 26.0, 38.0, 22.0, 32.0, 18.0])
                  Container(
                    width: 5,
                    height: h,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    decoration: BoxDecoration(
                      color: BahiColors.brand.withValues(alpha: 0.75),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                const SizedBox(width: 6),
                const Icon(Icons.receipt_long_rounded, color: BahiColors.brand, size: 34),
              ],
            ),
          ),
          Container(
            width: 92,
            height: 156,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: BahiColors.ink, width: 3),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: const BoxDecoration(color: BahiColors.brand, shape: BoxShape.circle),
                  child: const Icon(Icons.mic, color: Colors.white),
                ),
                const SizedBox(height: 10),
                for (var i = 0; i < 3; i++)
                  Container(
                    width: 60,
                    height: 6,
                    margin: const EdgeInsets.only(top: 5),
                    decoration: BoxDecoration(
                      color: BahiColors.cardBorder,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Stepper extends StatelessWidget {
  const _Stepper();

  @override
  Widget build(BuildContext context) {
    Widget node(IconData icon, {bool strong = false}) => Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: strong ? BahiColors.brand : BahiColors.brandTint,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: strong ? Colors.white : BahiColors.brand),
        );
    Widget label(String text) => Expanded(
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 15, height: 1.3, color: BahiColors.ink),
          ),
        );

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.md, vertical: BahiSpacing.lg),
        child: Column(
          children: [
            Row(
              children: [
                const SizedBox(width: 18),
                node(Icons.mic_none_rounded),
                const Expanded(child: BahiDashedLine(color: BahiColors.muted)),
                node(Icons.check_rounded, strong: true),
                const Expanded(child: BahiDashedLine(color: BahiColors.muted)),
                node(Icons.receipt_long_outlined),
                const SizedBox(width: 18),
              ],
            ),
            const SizedBox(height: BahiSpacing.md),
            Row(
              children: [
                label('Mic par tap karke boliye'),
                label('Likha hua dekhiye'),
                label('Entry khud bhariye'),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
