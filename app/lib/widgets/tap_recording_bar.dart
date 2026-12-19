import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/voice/tap_recording.dart';
import '../theme/app_theme.dart';

/// Shown in place of the mic while a tapped recording runs (D-071): discard,
/// the time, pause / resume, and stop (which sends what was said).
class TapRecordingBar extends StatefulWidget {
  const TapRecordingBar({super.key, required this.recording});

  final TapRecording recording;

  @override
  State<TapRecordingBar> createState() => _TapRecordingBarState();
}

class _TapRecordingBarState extends State<TapRecordingBar> {
  // Only moves the clock.
  late final Timer _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _ticker;
    widget.recording.addListener(_changed);
  }

  void _changed() => setState(() {});

  @override
  void dispose() {
    _ticker.cancel();
    widget.recording.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.recording;
    final seconds = r.elapsed.inSeconds;
    final clock = '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    final recording = r.phase == TapPhase.recording;
    final finishing = r.phase == TapPhase.finishing;
    final status = switch (r.phase) {
      TapPhase.starting => 'Ek second…',
      TapPhase.recording => 'Sun raha hun…',
      TapPhase.paused => 'Ruka hua hai',
      TapPhase.finishing => 'Likh raha hun…',
      TapPhase.idle => '',
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (r.notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(r.notice!, style: const TextStyle(color: BahiColors.attention)),
          ),
        Row(children: [
          IconButton(
            tooltip: 'Radd karein',
            iconSize: 28,
            icon: const Icon(Icons.close_rounded),
            onPressed: r.cancel,
          ),
          Expanded(
            child: Row(children: [
              Icon(recording ? Icons.graphic_eq_rounded : Icons.mic_off_rounded,
                  color: recording ? BahiColors.moneyOut : BahiColors.muted),
              const SizedBox(width: 8),
              Text(clock, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(status,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: BahiColors.muted)),
              ),
            ]),
          ),
          IconButton.outlined(
            tooltip: r.phase == TapPhase.paused ? 'Phir se bolein' : 'Pause karein',
            iconSize: 28,
            icon: Icon(r.phase == TapPhase.paused ? Icons.play_arrow_rounded : Icons.pause_rounded),
            onPressed: finishing ? null : (r.phase == TapPhase.paused ? r.resume : r.pause),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            tooltip: 'Rokein aur bhejein',
            iconSize: 32,
            style: IconButton.styleFrom(
              backgroundColor: BahiColors.moneyOut,
              foregroundColor: Colors.white,
              minimumSize: const Size(56, 56),
            ),
            icon: finishing
                ? const SizedBox(
                    width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white))
                : const Icon(Icons.stop_rounded),
            onPressed: r.stop,
          ),
        ]),
      ],
    );
  }
}
