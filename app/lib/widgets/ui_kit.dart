import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

enum BahiPillStyle { filled, tonal, outlined }

/// The rounded pill button used everywhere in the redesign: "+ Add Customer",
/// "+ Discount", "Choose", "Share invoice", "Add New Sale".
class BahiPill extends StatelessWidget {
  const BahiPill({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.style = BahiPillStyle.tonal,
    this.dense = false,
    this.expand = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final BahiPillStyle style;
  final bool dense;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final (bg, fg, border) = switch (style) {
      BahiPillStyle.filled => (BahiColors.brand, Colors.white, BahiColors.brand),
      BahiPillStyle.tonal => (BahiColors.brandTint, BahiColors.brand, BahiColors.brandTint),
      BahiPillStyle.outlined => (BahiColors.card, BahiColors.brand, BahiColors.cardBorder),
    };
    final height = dense ? 40.0 : kMinTouchTarget;
    final child = Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (icon != null) ...[
          Icon(icon, size: dense ? 18 : 22, color: fg),
          const SizedBox(width: BahiSpacing.sm),
        ],
        Flexible(
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: fg,
              fontSize: dense ? 15 : 18,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
    return Material(
      color: bg,
      shape: StadiumBorder(side: BorderSide(color: border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: height),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: dense ? 14 : 22),
            // heightFactor 1: a pill is its content's height (at least
            // minHeight), never stretched. Without it, Center fills all the
            // height it is offered, and an expanded pill in a Scaffold's
            // bottomNavigationBar swallowed almost the whole screen.
            child: Center(widthFactor: expand ? null : 1, heightFactor: 1, child: child),
          ),
        ),
      ),
    );
  }
}

/// A round icon-only button: the camera / keyboard companion to the
/// "Add New Sale" pill, the close button on sheets, Cancel / Pause.
class BahiCircleButton extends StatelessWidget {
  const BahiCircleButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.size = 56,
    this.color = BahiColors.ink,
    this.background = BahiColors.card,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final double size;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    final button = Material(
      color: background,
      shape: const CircleBorder(side: BorderSide(color: BahiColors.cardBorder)),
      elevation: 1,
      shadowColor: Colors.black26,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onPressed,
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, color: color, size: size * 0.42),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// The small rounded status tag: SALE, CASH SALE, PRODUCT, "• New item".
class BahiChip extends StatelessWidget {
  const BahiChip(this.label, {super.key, this.color = BahiColors.brand, this.dot = false});

  final String label;
  final Color color;
  final bool dot;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        dot ? '• $label' : label,
        style: TextStyle(
          color: color,
          fontSize: 13,
          fontWeight: FontWeight.w700,
          letterSpacing: dot ? 0 : 0.6,
        ),
      ),
    );
  }
}

/// A rounded tinted square holding an icon — the bill-type tiles and the
/// Quick Links grid.
class BahiIconTile extends StatelessWidget {
  const BahiIconTile({super.key, required this.icon, required this.tint, this.size = 56});

  final IconData icon;
  final Color tint;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Icon(icon, color: tint, size: size * 0.46),
    );
  }
}

class BahiSearchField extends StatelessWidget {
  const BahiSearchField({super.key, required this.hint, required this.onChanged});

  final String hint;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return TextField(
      onChanged: onChanged,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: hint,
        prefixIcon: const Icon(Icons.search, color: BahiColors.muted),
        contentPadding: const EdgeInsets.symmetric(vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: BahiColors.cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: BahiColors.cardBorder),
        ),
      ),
    );
  }
}

/// Two or three pill toggles side by side: Customers / Suppliers,
/// Today / This week / This month, Customer / Supplier.
class BahiSegmentedPills<T> extends StatelessWidget {
  const BahiSegmentedPills({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.badges = const {},
  });

  final Map<T, String> options;
  final T selected;
  final ValueChanged<T> onChanged;
  final Map<T, int> badges;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: BahiColors.cardBorder.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(30),
      ),
      child: Row(
        children: [
          for (final entry in options.entries)
            Expanded(
              child: GestureDetector(
                onTap: () => onChanged(entry.key),
                behavior: HitTestBehavior.opaque,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOut,
                  height: 46,
                  decoration: BoxDecoration(
                    color: entry.key == selected ? BahiColors.card : Colors.transparent,
                    borderRadius: BorderRadius.circular(26),
                    boxShadow: entry.key == selected
                        ? const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))]
                        : null,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          entry.value,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: entry.key == selected ? BahiColors.ink : BahiColors.muted,
                          ),
                        ),
                      ),
                      if ((badges[entry.key] ?? 0) > 0) ...[
                        const SizedBox(width: 6),
                        CircleAvatar(
                          radius: 11,
                          backgroundColor: BahiColors.brand,
                          child: Text(
                            '${badges[entry.key]}',
                            style: const TextStyle(fontSize: 12, color: Colors.white),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A white field card with a small UPPERCASE label above a borderless
/// input — the Business details form.
class BahiLabeledField extends StatelessWidget {
  const BahiLabeledField({
    super.key,
    required this.label,
    required this.controller,
    this.hint,
    this.keyboardType,
    this.maxLines = 1,
    this.maxLength,
    this.trailing,
    this.readOnly = false,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final TextInputType? keyboardType;
  final int maxLines;
  final int? maxLength;
  final Widget? trailing;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(BahiSpacing.md + 4, 12, BahiSpacing.md, 6),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label.toUpperCase(),
                    style: const TextStyle(
                      fontSize: 13,
                      letterSpacing: 1.1,
                      fontWeight: FontWeight.w600,
                      color: BahiColors.muted,
                    ),
                  ),
                  TextField(
                    controller: controller,
                    readOnly: readOnly,
                    keyboardType: keyboardType,
                    maxLines: maxLines,
                    maxLength: maxLength,
                    style: const TextStyle(fontSize: 18, color: BahiColors.ink),
                    decoration: InputDecoration(
                      hintText: hint,
                      hintStyle: TextStyle(color: BahiColors.muted.withValues(alpha: 0.55)),
                      filled: false,
                      isDense: true,
                      counterText: '',
                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ],
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// A horizontal dashed rule — between the stepper icons on the tutorial,
/// under amounts on New Sale, across the receipt skeleton.
class BahiDashedLine extends StatelessWidget {
  const BahiDashedLine({super.key, this.color = BahiColors.cardBorder, this.dash = 6, this.gap = 4});

  final Color color;
  final double dash;
  final double gap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 2,
      width: double.infinity,
      child: CustomPaint(painter: _DashPainter(color, dash, gap)),
    );
  }
}

class _DashPainter extends CustomPainter {
  _DashPainter(this.color, this.dash, this.gap);
  final Color color;
  final double dash;
  final double gap;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6;
    var x = 0.0;
    while (x < size.width) {
      canvas.drawLine(Offset(x, size.height / 2), Offset(math.min(x + dash, size.width), size.height / 2), paint);
      x += dash + gap;
    }
  }

  @override
  bool shouldRepaint(covariant _DashPainter old) => old.color != color;
}

/// The circle + extended pill pair that floats above each tab's content:
/// [camera] [Add New Sale] on Home and Parties, [keyboard] [Add New Item]
/// on Items.
class BahiActionRow extends StatelessWidget {
  const BahiActionRow({
    super.key,
    required this.circleIcon,
    required this.circleTooltip,
    required this.onCircle,
    required this.pillIcon,
    required this.pillLabel,
    required this.onPill,
  });

  final IconData circleIcon;
  final String circleTooltip;
  final VoidCallback onCircle;
  final IconData pillIcon;
  final String pillLabel;
  final VoidCallback onPill;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BahiCircleButton(icon: circleIcon, tooltip: circleTooltip, onPressed: onCircle),
        const SizedBox(width: BahiSpacing.md),
        Material(
          color: BahiColors.brand,
          shape: const StadiumBorder(),
          elevation: 6,
          shadowColor: BahiColors.brand.withValues(alpha: 0.45),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onPill,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 17),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(pillIcon, color: Colors.white),
                  const SizedBox(width: 10),
                  Text(
                    pillLabel,
                    style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A fixed bottom bar with an outlined secondary action and a filled
/// primary one — Speak / Save, Edit / Save.
class BahiBottomActions extends StatelessWidget {
  const BahiBottomActions({super.key, required this.secondary, required this.primary});

  final Widget secondary;
  final Widget primary;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: BahiColors.card,
        border: Border(top: BorderSide(color: BahiColors.cardBorder)),
      ),
      padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm + 4, BahiSpacing.md, BahiSpacing.sm + 4),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Expanded(child: secondary),
            const SizedBox(width: BahiSpacing.md),
            Expanded(child: primary),
          ],
        ),
      ),
    );
  }
}

/// Section label in small spaced capitals: SALES / PURCHASE / OTHER.
class BahiSectionLabel extends StatelessWidget {
  const BahiSectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text.toUpperCase(),
      style: const TextStyle(
        fontSize: 14,
        letterSpacing: 1.6,
        fontWeight: FontWeight.w700,
        color: BahiColors.muted,
      ),
    );
  }
}

/// The four-square pulsing mark from the reference loader. Used on the cold
/// start screen and while a bill is being prepared.
class BahiLoader extends StatefulWidget {
  const BahiLoader({super.key, this.size = 64});
  final double size;

  @override
  State<BahiLoader> createState() => _BahiLoaderState();
}

class _BahiLoaderState extends State<BahiLoader> with SingleTickerProviderStateMixin {
  late final AnimationController _controller =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cell = widget.size / 2 - 3;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        // Diagonal pairs swap strength every half cycle.
        final t = (math.sin(_controller.value * 2 * math.pi) + 1) / 2;
        Color shade(bool strong) => Color.lerp(
              BahiColors.brand.withValues(alpha: 0.35),
              BahiColors.brand,
              strong ? t : 1 - t,
            )!;
        Widget square(bool strong) => Container(width: cell, height: cell, color: shade(strong));
        return SizedBox(
          width: widget.size,
          height: widget.size,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [square(true), square(false)]),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [square(false), square(true)]),
            ],
          ),
        );
      },
    );
  }
}

/// Full-screen wait state from the reference: the four-square mark, a bold
/// line saying what is happening, and a quieter line under it.
class BahiLoadingView extends StatelessWidget {
  const BahiLoadingView({super.key, required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const BahiLoader(),
              const SizedBox(height: BahiSpacing.xl + 8),
              Text(
                title,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: BahiColors.ink),
              ),
              const SizedBox(height: BahiSpacing.sm),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17, color: BahiColors.muted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// An app-bar back arrow that the Android system back gesture follows too.
///
/// The rule it encodes: **system back does exactly what the screen's own
/// back arrow does.** Screens with steps (entry → read-back, phone → code)
/// step back rather than leaving the screen; screens that are not routes of
/// their own (Login and Shop Setup live in one state switch) still go back
/// instead of exiting the app. A [PopScope] attaches to its enclosing route
/// from anywhere in that route's subtree, so it lives here with the button.
///
/// While [busy] (a money write in flight), the system gesture is ignored so
/// a save is never abandoned half-way; the arrow itself is unchanged.
class BahiBackButton extends StatelessWidget {
  const BahiBackButton({
    super.key,
    required this.onBack,
    this.busy = false,
    this.icon = Icons.arrow_back,
  });

  final VoidCallback onBack;
  final bool busy;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !busy) onBack();
      },
      // The arrow is held too while busy: leaving mid-save dropped the result,
      // so a saved entry looked unsaved and invited a duplicate (review, F5).
      child: IconButton(icon: Icon(icon), tooltip: 'Back', onPressed: busy ? null : onBack),
    );
  }
}

/// The one honest answer for a control whose feature has no backend yet
/// (PDF/Excel export, sharing, printing, bill scanning, voice input): the
/// button is real and responds, and says plainly that the feature is not
/// available — never a silent no-op, never a pretend success.
void showComingSoon(BuildContext context, String feature) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text('$feature abhi available nahi hai — jald aa raha hai.')));
}
