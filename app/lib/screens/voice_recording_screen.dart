import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// The voice-bill screen, laid out as in the reference. It is a UI shell:
/// there is no speech-to-text anywhere in this project (out of scope
/// project-wide), so nothing is recorded, the waveform is a drawn
/// animation, and the status reads "Voice preview" rather than claiming to
/// listen. **Done** leads to an *empty* bill form that says it was not
/// filled by voice; **Type** is the path that genuinely works today.
class VoiceRecordingScreen extends StatefulWidget {
  const VoiceRecordingScreen({
    super.key,
    required this.onCancel,
    required this.onDone,
    required this.onType,
    required this.onWatchDemo,
  });

  final VoidCallback onCancel;
  final VoidCallback onDone;
  final VoidCallback onType;
  final VoidCallback onWatchDemo;

  @override
  State<VoiceRecordingScreen> createState() => _VoiceRecordingScreenState();
}

enum _ExampleLanguage { hindi, hinglish, english }

const _examples = {
  _ExampleLanguage.hindi:
      '“राजेश को 2 किलो बासमती चावल 110 रुपये किलो, 3 लीटर सरसों का तेल 180 रुपये लीटर”',
  _ExampleLanguage.hinglish:
      '“Rajesh ko 2 kilo basmati chawal 110 rupaye kilo, 3 litre sarson tel 180 rupaye litre”',
  _ExampleLanguage.english:
      '“Rajesh, 2 kg basmati rice at 110 per kg, 3 litres mustard oil at 180 per litre”',
};

const _languageNames = {
  _ExampleLanguage.hindi: 'Hindi',
  _ExampleLanguage.hinglish: 'Hinglish',
  _ExampleLanguage.english: 'English',
};

class _VoiceRecordingScreenState extends State<VoiceRecordingScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _wave =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1200))..repeat();
  Timer? _ticker;
  int _seconds = 0;
  bool _paused = false;
  _ExampleLanguage _language = _ExampleLanguage.hindi;

  @override
  void initState() {
    super.initState();
    _startTicker();
  }

  void _startTicker() {
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _seconds++);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _wave.dispose();
    super.dispose();
  }

  void _togglePause() {
    setState(() {
      _paused = !_paused;
      if (_paused) {
        _ticker?.cancel();
        _wave.stop();
      } else {
        _startTicker();
        _wave.repeat();
      }
    });
  }

  String get _clock => '${_seconds ~/ 60}:${(_seconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment(0, 0.15),
            colors: [Color(0xFFD5E8E8), BahiColors.canvas],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 0),
                child: Row(
                  children: [
                    BahiCircleButton(icon: Icons.close, tooltip: 'Band karein', onPressed: widget.onCancel),
                    const Spacer(),
                    BahiPill(
                      label: 'Watch demo',
                      icon: Icons.play_circle_fill_rounded,
                      style: BahiPillStyle.outlined,
                      dense: true,
                      onPressed: widget.onWatchDemo,
                    ),
                    const SizedBox(width: BahiSpacing.sm),
                    BahiPill(
                      label: 'Type',
                      icon: Icons.keyboard_outlined,
                      style: BahiPillStyle.outlined,
                      dense: true,
                      onPressed: widget.onType,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: BahiSpacing.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  AnimatedOpacity(
                    opacity: _paused ? 0.3 : 1,
                    duration: const Duration(milliseconds: 300),
                    child: const CircleAvatar(radius: 7, backgroundColor: BahiColors.brand),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    _paused ? 'Paused' : 'Voice preview',
                    style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w600, color: BahiColors.ink),
                  ),
                  Text(
                    '  ·  $_clock',
                    style: const TextStyle(fontSize: 24, color: BahiColors.muted),
                  ),
                ],
              ),
              const SizedBox(height: BahiSpacing.md),
              SizedBox(
                height: 110,
                child: AnimatedBuilder(
                  animation: _wave,
                  builder: (context, _) => CustomPaint(
                    size: const Size(double.infinity, 110),
                    painter: _FlowPainter(_wave.value),
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg),
                  child: Column(
                    children: [
                      const SizedBox(height: BahiSpacing.md),
                      _exampleCard(),
                      const SizedBox(height: BahiSpacing.lg),
                      const _ReceiptSkeleton(),
                      const SizedBox(height: BahiSpacing.md),
                    ],
                  ),
                ),
              ),
              _bottomBar(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _exampleCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.auto_awesome, color: BahiColors.brand, size: 20),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    'Aise boliye',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: BahiColors.brand),
                  ),
                ),
                PopupMenuButton<_ExampleLanguage>(
                  initialValue: _language,
                  onSelected: (lang) => setState(() => _language = lang),
                  itemBuilder: (_) => [
                    for (final lang in _ExampleLanguage.values)
                      PopupMenuItem(value: lang, child: Text(_languageNames[lang]!)),
                  ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: BahiColors.brandTint,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: BahiColors.brand.withValues(alpha: 0.3)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _languageNames[_language]!,
                          style: const TextStyle(fontSize: 16, color: BahiColors.brand, fontWeight: FontWeight.w600),
                        ),
                        const Icon(Icons.keyboard_arrow_down_rounded, color: BahiColors.brand),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: BahiSpacing.md),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              child: Text(
                _examples[_language]!,
                key: ValueKey(_language),
                style: const TextStyle(fontSize: 20, height: 1.5, fontWeight: FontWeight.w600, color: BahiColors.ink),
              ),
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Sirf udaharan — aawaz abhi record nahi hoti.',
              style: TextStyle(fontSize: 13, color: BahiColors.muted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    Widget labelled(Widget button, String label) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            button,
            const SizedBox(height: 6),
            Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
          ],
        );
    return Container(
      padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.lg, BahiSpacing.md),
      decoration: const BoxDecoration(
        color: BahiColors.card,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        boxShadow: [BoxShadow(color: Color(0x12000000), blurRadius: 16, offset: Offset(0, -4))],
      ),
      child: Row(
        children: [
          labelled(
            BahiCircleButton(
              icon: Icons.close,
              color: BahiColors.moneyOut,
              size: 64,
              tooltip: 'Cancel',
              onPressed: widget.onCancel,
            ),
            'Cancel',
          ),
          const SizedBox(width: BahiSpacing.md),
          labelled(
            BahiCircleButton(
              icon: _paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
              size: 64,
              tooltip: _paused ? 'Resume' : 'Pause',
              onPressed: _togglePause,
            ),
            _paused ? 'Resume' : 'Pause',
          ),
          const SizedBox(width: BahiSpacing.md),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 26),
              child: Material(
                color: BahiColors.brand,
                shape: const StadiumBorder(),
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  onTap: widget.onDone,
                  child: const SizedBox(
                    height: 72,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        CircleAvatar(
                          radius: 18,
                          backgroundColor: Color(0x33FFFFFF),
                          child: Icon(Icons.check_rounded, color: Colors.white),
                        ),
                        SizedBox(width: 12),
                        Text(
                          'Done',
                          style: TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Waveform on the left, a dotted path to a "helper" avatar, then onward to
/// the bill — the reference's "your words become a bill" motif.
class _FlowPainter extends CustomPainter {
  _FlowPainter(this.phase);
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final mid = size.height / 2;
    final bar = Paint()
      ..color = BahiColors.brand
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 6;
    const bars = 14;
    final waveWidth = size.width * 0.44;
    for (var i = 0; i < bars; i++) {
      final x = 14 + i * (waveWidth / bars);
      final wobble = (sin(phase * 2 * pi + i * 0.65) + 1) / 2;
      final height = 16 + wobble * (size.height - 40) * (0.4 + 0.6 * (i / bars));
      bar.color = BahiColors.brand.withValues(alpha: 0.35 + 0.65 * (i / bars));
      canvas.drawLine(Offset(x, mid - height / 2), Offset(x, mid + height / 2), bar);
    }

    final dot = Paint()..color = BahiColors.brand.withValues(alpha: 0.6);
    final avatarX = size.width * 0.72;
    for (var x = waveWidth + 30; x < avatarX - 34; x += 18) {
      canvas.drawCircle(Offset(x, mid), 4, dot);
    }

    final face = Paint()..color = Colors.white;
    final outline = Paint()
      ..color = BahiColors.brand
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4;
    final head = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(avatarX, mid), width: 56, height: 46),
      const Radius.circular(18),
    );
    canvas.drawRRect(head, face);
    canvas.drawRRect(head, outline);
    final eye = Paint()..color = BahiColors.ink;
    canvas.drawCircle(Offset(avatarX - 10, mid), 5, eye);
    canvas.drawCircle(Offset(avatarX + 10, mid), 5, eye);
    canvas.drawLine(Offset(avatarX, mid - 23), Offset(avatarX, mid - 33), outline);
    canvas.drawCircle(Offset(avatarX, mid - 36), 4, Paint()..color = BahiColors.brand);

    final green = Paint()..color = BahiColors.moneyIn.withValues(alpha: 0.75);
    for (var x = avatarX + 46; x < size.width; x += 18) {
      canvas.drawCircle(Offset(x, mid), 4, green);
    }
  }

  @override
  bool shouldRepaint(covariant _FlowPainter old) => old.phase != phase;
}

/// The grey bill outline: what the voice bill will fill in, with a torn
/// paper edge at the bottom.
class _ReceiptSkeleton extends StatelessWidget {
  const _ReceiptSkeleton();

  @override
  Widget build(BuildContext context) {
    Widget row(String label, {bool highlight = false, bool bold = false}) => Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: highlight ? BahiColors.brandTint : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 15,
                    color: BahiColors.ink,
                    fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
              ),
              Container(
                width: bold ? 70 : 46,
                height: 9,
                decoration: BoxDecoration(
                  color: BahiColors.cardBorder,
                  borderRadius: BorderRadius.circular(5),
                ),
              ),
            ],
          ),
        );

    return ClipPath(
      clipper: _TornEdgeClipper(),
      child: Container(
        width: 290,
        color: Colors.white,
        padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.md, BahiSpacing.md, 26),
        child: Column(
          children: [
            Row(
              children: [
                const CircleAvatar(radius: 10, backgroundColor: BahiColors.cardBorder),
                const SizedBox(width: 10),
                const Expanded(child: Text('Party name', style: TextStyle(fontSize: 15))),
                Container(
                  width: 80,
                  height: 9,
                  decoration: BoxDecoration(color: BahiColors.cardBorder, borderRadius: BorderRadius.circular(5)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const BahiDashedLine(),
            const SizedBox(height: 4),
            row('Item   qty × rate', highlight: true),
            row('Item   qty × rate'),
            row('Discount'),
            row('Delivery charge'),
            row('GST'),
            const SizedBox(height: 4),
            const BahiDashedLine(),
            const SizedBox(height: 4),
            row('Total', bold: true),
            row('Received'),
          ],
        ),
      ),
    );
  }
}

class _TornEdgeClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) {
    const tooth = 12.0;
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width, size.height - tooth);
    var x = size.width;
    var down = true;
    while (x > 0) {
      x -= tooth;
      path.lineTo(max(x, 0), down ? size.height : size.height - tooth);
      down = !down;
    }
    path.close();
    return path;
  }

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
