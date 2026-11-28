import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../theme/app_theme.dart';

/// A UI shell only — there is no speech-to-text backend anywhere in this
/// project (voice/AI is explicitly out of scope project-wide). The waveform
/// is a cosmetic animation, not driven by any microphone input, and the
/// transcript shown is a fixed example string, never a real one. **Done**
/// routes through a processing screen into an *empty* manual entry form,
/// honestly — it must never imply a bill was actually transcribed. **Type**
/// is the one genuinely functional control, skipping the fake recording
/// entirely.
class VoiceRecordingScreen extends StatefulWidget {
  const VoiceRecordingScreen({
    super.key,
    required this.onCancel,
    required this.onDone,
    required this.onType,
  });

  final VoidCallback onCancel;
  final VoidCallback onDone;
  final VoidCallback onType;

  @override
  State<VoiceRecordingScreen> createState() => _VoiceRecordingScreenState();
}

class _VoiceRecordingScreenState extends State<VoiceRecordingScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _paused = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))
      ..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _togglePause() {
    setState(() {
      _paused = !_paused;
      if (_paused) {
        _controller.stop();
      } else {
        _controller.repeat();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BahiColors.brand,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(BahiSpacing.lg),
          child: Column(
            children: [
              Align(
                alignment: Alignment.topLeft,
                child: IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  tooltip: 'Cancel',
                  onPressed: widget.onCancel,
                ),
              ),
              const Spacer(),
              Text(
                _paused ? 'Pause' : 'Sun rahe hain...',
                style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: BahiSpacing.lg),
              SizedBox(
                height: 80,
                width: double.infinity,
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) => CustomPaint(
                    painter: _WaveformPainter(_controller.value),
                  ),
                ),
              ),
              const SizedBox(height: BahiSpacing.lg),
              Container(
                padding: const EdgeInsets.all(BahiSpacing.md),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Text(
                  '"200 rupaye ka chini, 50 rupaye ka chai patti"',
                  style: TextStyle(color: Colors.white, fontSize: 16, fontStyle: FontStyle.italic),
                  textAlign: TextAlign.center,
                ),
              ),
              const SizedBox(height: BahiSpacing.sm),
              const Text(
                'Udaharan ke liye — yeh ek sample hai, abhi aapki awaaz nahi suni ja rahi.',
                style: TextStyle(color: Colors.white70, fontSize: 12),
                textAlign: TextAlign.center,
              ),
              const Spacer(),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _RoundButton(icon: Icons.close, label: 'Cancel', onTap: widget.onCancel),
                  _RoundButton(
                    icon: _paused ? Icons.play_arrow : Icons.pause,
                    label: _paused ? 'Resume' : 'Pause',
                    onTap: _togglePause,
                  ),
                  _RoundButton(icon: Icons.check, label: 'Done', onTap: widget.onDone, filled: true),
                ],
              ),
              const SizedBox(height: BahiSpacing.md),
              TextButton(
                onPressed: widget.onType,
                child: const Text('Type karein', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.filled = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(32),
          onTap: onTap,
          child: CircleAvatar(
            radius: 28,
            backgroundColor: filled ? Colors.white : Colors.white.withValues(alpha: 0.15),
            child: Icon(icon, color: filled ? BahiColors.brand : Colors.white),
          ),
        ),
        const SizedBox(height: BahiSpacing.xs),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
      ],
    );
  }
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter(this.phase);
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    const barCount = 24;
    final barWidth = size.width / barCount;
    for (var i = 0; i < barCount; i++) {
      // A deterministic pseudo-random-looking height, not driven by audio.
      final seed = sin(phase * 2 * pi + i * 0.7);
      final height = (seed.abs() * 0.7 + 0.15) * size.height;
      final x = i * barWidth + barWidth / 2;
      canvas.drawLine(
        Offset(x, size.height / 2 - height / 2),
        Offset(x, size.height / 2 + height / 2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) => oldDelegate.phase != phase;
}
