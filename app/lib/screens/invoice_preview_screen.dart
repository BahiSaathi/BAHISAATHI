import 'package:material_ui/material_ui.dart';

import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_back_app_bar.dart';

/// 3–4 swatches derived only from the app's own [BahiColors] tokens — never
/// VoiceKhata's palette, never a new one, per the owner's explicit color
/// decision for this redesign.
const List<Color> kInvoiceThemeSwatches = [
  BahiColors.brand,
  BahiColors.moneyIn,
  Colors.black87,
  BahiColors.attention,
];

/// Invoice preview with a color-theme picker, shown after a New Sale saves.
/// Share/Print are visibly present but intentionally "coming soon" — no
/// real PDF/share integration exists, and CLAUDE.md rule 10 forbids a
/// button that silently does nothing.
class InvoicePreviewScreen extends StatefulWidget {
  const InvoicePreviewScreen({
    super.key,
    required this.customerName,
    required this.lineSummaries,
    required this.totalPaise,
    required this.onDone,
  });

  final String customerName;
  final List<String> lineSummaries;
  final int totalPaise;
  final VoidCallback onDone;

  @override
  State<InvoicePreviewScreen> createState() => _InvoicePreviewScreenState();
}

class _InvoicePreviewScreenState extends State<InvoicePreviewScreen> {
  Color _theme = kInvoiceThemeSwatches.first;

  void _comingSoon(String feature) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$feature abhi available nahi hai — jald aa raha hai.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: BahiBackAppBar(
        title: 'Invoice Preview',
        onBack: widget.onDone,
        actions: [
          IconButton(icon: const Icon(Icons.share), onPressed: () => _comingSoon('Share')),
          IconButton(icon: const Icon(Icons.print), onPressed: () => _comingSoon('Print')),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(BahiSpacing.lg),
              child: Container(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                decoration: BoxDecoration(
                  border: Border.all(color: _theme, width: 2),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('INVOICE', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: _theme)),
                    const SizedBox(height: BahiSpacing.md),
                    Text('Bill To: ${widget.customerName}', style: const TextStyle(fontSize: 16)),
                    const Divider(height: BahiSpacing.lg),
                    for (final line in widget.lineSummaries)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: BahiSpacing.xs),
                        child: Text(line),
                      ),
                    const Divider(height: BahiSpacing.lg),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Total', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                        Text(
                          '₹${formatPaiseAsRupees(widget.totalPaise)}',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: _theme),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (final swatch in kInvoiceThemeSwatches)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.xs),
                        child: InkWell(
                          onTap: () => setState(() => _theme = swatch),
                          child: CircleAvatar(
                            radius: 18,
                            backgroundColor: swatch,
                            child: _theme == swatch
                                ? const Icon(Icons.check, color: Colors.white, size: 18)
                                : null,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: BahiSpacing.md),
                ElevatedButton(onPressed: widget.onDone, child: const Text('Done')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
