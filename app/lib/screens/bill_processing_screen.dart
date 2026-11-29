import 'package:material_ui/material_ui.dart';

import '../widgets/ui_kit.dart';

/// The short wait between the voice screen and the bill form. Nothing is
/// being transcribed (there is no speech-to-text yet), so the copy says what
/// is actually happening — the form is opening — and the delay is kept short.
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
    return const BahiLoadingView(
      title: 'Bill ka form khul raha hai…',
      subtitle: 'Bas kuch second',
    );
  }
}
