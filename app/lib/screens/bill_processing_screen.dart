import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// The brief loading screen between the voice-recording shell and the
/// manual entry form it honestly falls back to. The fixed delay is purely
/// cosmetic — there is nothing being processed, since no speech-to-text
/// backend exists.
class BillProcessingScreen extends StatefulWidget {
  const BillProcessingScreen({super.key, required this.onFinished});

  final VoidCallback onFinished;

  @override
  State<BillProcessingScreen> createState() => _BillProcessingScreenState();
}

class _BillProcessingScreenState extends State<BillProcessingScreen> {
  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted) widget.onFinished();
    });
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: BahiColors.brand),
            SizedBox(height: BahiSpacing.lg),
            Text('Bill taiyaar kar rahe hain...', style: TextStyle(fontSize: 16)),
          ],
        ),
      ),
    );
  }
}
