import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/ledger_repository.dart';
import '../core/voice/voice_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';
import '../widgets/voice_command_panel.dart';

/// Push-to-talk (Voice V1, D-057): hold the mic, speak, release — and the
/// words the server heard appear on screen, live.
///
/// That is all V1 does. It does not understand the words and fills in no
/// bill: after a transcript the only way on is **Khud bharein** (manual
/// entry), with a plain note saying so. Nothing is saved from this screen.
/// **Type** stays available at every moment as the manual fallback.
///
/// The screen owns [controller] and disposes it.
class VoiceRecordingScreen extends StatefulWidget {
  const VoiceRecordingScreen({
    super.key,
    required this.controller,
    required this.onCancel,
    required this.onManualEntry,
    required this.onType,
    required this.onWatchDemo,
    this.ledgerRepository,
    this.accessToken,
    this.onSaved,
    this.onNavigate,
    this.onSpeak,
    this.conversation,
  });

  /// Voice V2: the session's conversation memory (kept by the shell).
  final VoiceConversation? conversation;

  final VoiceController controller;

  /// Voice V2: when given, a finished transcript is understood and acted on (after a
  /// read-back and "Haan"). Absent (tests, V1), the screen only shows the transcript.
  final LedgerRepository? ledgerRepository;
  final String? accessToken;
  final VoidCallback? onSaved;
  final void Function(VoiceNavigation target)? onNavigate;
  final void Function(String text)? onSpeak;
  final VoidCallback onCancel;

  /// After a transcript: open the manual entry form (empty — V1 fills nothing).
  final VoidCallback onManualEntry;
  final VoidCallback onType;
  final VoidCallback onWatchDemo;

  @override
  State<VoiceRecordingScreen> createState() => _VoiceRecordingScreenState();
}

enum _SpokenLanguage { hindi, hinglish, english }

const _examples = {
  _SpokenLanguage.hindi: '“रमेश को 500 रुपये उधार” · “रमेश का खाता क्लियर है” · “2 किलो चावल का बिल बनाओ”',
  _SpokenLanguage.hinglish: '“Ramesh ko 500 udhaar” · “Suresh se 1000 mile” · “naya item Maggi 15 rupaye packet”',
  _SpokenLanguage.english: '“Bill for Ramesh, 2 kg rice” · “Add customer Mohan” · “How much does Ramesh owe”',
};

const _languageNames = {
  _SpokenLanguage.hindi: 'Hindi',
  _SpokenLanguage.hinglish: 'Hinglish',
  _SpokenLanguage.english: 'English',
};

/// Hindi and Hinglish are both recognised as hi-IN; English as en-IN.
String _languageCode(_SpokenLanguage language) => language == _SpokenLanguage.english ? 'en-IN' : 'hi-IN';

/// Shown after every transcript. V1 hears; it does not yet understand.
const kVoiceV1Note =
    'Abhi app sirf sunkar likhti hai — samajhkar entry bharna agle charan mein aayega. Kuch bhi save nahi hua.';

class _VoiceRecordingScreenState extends State<VoiceRecordingScreen> with SingleTickerProviderStateMixin {
  late final AnimationController _wave =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1200));
  Timer? _ticker;
  _SpokenLanguage _language = _SpokenLanguage.hindi;

  VoiceController get _voice => widget.controller;

  @override
  void initState() {
    super.initState();
    _voice.addListener(_onVoice);
  }

  void _onVoice() {
    if (!mounted) return;
    final listening = _voice.phase == VoicePhase.listening;
    if (listening && !_wave.isAnimating) {
      _wave.repeat();
      _ticker ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (mounted) setState(() {});
      });
    } else if (!listening) {
      _wave.stop();
      _ticker?.cancel();
      _ticker = null;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _voice.removeListener(_onVoice);
    _voice.dispose();
    _wave.dispose();
    super.dispose();
  }

  /// A command typed instead of spoken (Voice V2 fallback): understood and confirmed
  /// exactly like a spoken one.
  String? _typed;
  final _localConversation = VoiceConversation();

  void _press() {
    if (_typed != null) setState(() => _typed = null);
    _voice.press(languageCode: _languageCode(_language));
  }

  Future<void> _typeCommand() async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Command likhiye'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 1,
          maxLines: 3,
          decoration: const InputDecoration(hintText: 'Ramesh ko 500 udhaar'),
          onSubmitted: (v) => Navigator.pop(dialog, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Rehne dein')),
          FilledButton(onPressed: () => Navigator.pop(dialog, controller.text), child: const Text('Aage')),
        ],
      ),
    );
    if (text != null && text.trim().isNotEmpty && mounted) setState(() => _typed = text.trim());
  }

  void _release() => _voice.release();

  static String _mmss(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

  /// "0:07 / 1:00" — elapsed against the per-recording cap (60 s, or what is
  /// left of the shop's day).
  String get _clock {
    final since = _voice.listeningSince;
    final elapsed = since == null ? 0 : DateTime.now().difference(since).inSeconds;
    final max = _voice.maxUtteranceMs ~/ 1000;
    return '${_mmss(min(elapsed, max))} / ${_mmss(max)}';
  }

  String get _status => switch (_voice.phase) {
        VoicePhase.idle => 'Mic dabaye rakhein',
        VoicePhase.requestingPermission => 'Mic ki anumati…',
        VoicePhase.armed => 'Boliye, sun raha hun',
        VoicePhase.requestingTicket => 'Jod rahe hain…',
        VoicePhase.listening => 'Sun rahe hain',
        VoicePhase.finishing => 'Likh rahe hain…',
        VoicePhase.done => 'Yeh suna gaya',
        VoicePhase.error => 'Ruk gaya',
      };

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
                      onPressed: widget.ledgerRepository != null ? _typeCommand : widget.onType,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: BahiSpacing.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (_voice.phase == VoicePhase.listening) ...[
                    const CircleAvatar(radius: 7, backgroundColor: BahiColors.moneyOut),
                    const SizedBox(width: 10),
                  ],
                  Text(
                    _status,
                    key: const ValueKey('voice-status'),
                    style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w600, color: BahiColors.ink),
                  ),
                  if (_voice.phase == VoicePhase.listening)
                    Text('  ·  $_clock', style: const TextStyle(fontSize: 22, color: BahiColors.muted)),
                ],
              ),
              const SizedBox(height: BahiSpacing.md),
              SizedBox(
                height: 90,
                child: AnimatedBuilder(
                  animation: _wave,
                  builder: (context, _) => CustomPaint(
                    size: const Size(double.infinity, 90),
                    painter: _WavePainter(_wave.value, active: _voice.phase == VoicePhase.listening),
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: BahiSpacing.md),
                      _body(),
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

  Widget _body() {
    if (_typed != null && widget.ledgerRepository != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TranscriptCard(text: _typed!, hint: '', finalText: true),
          const SizedBox(height: BahiSpacing.sm),
          VoiceCommandPanel(
            key: ValueKey('typed:$_typed'),
            transcript: _typed!,
            ledgerRepository: widget.ledgerRepository!,
            accessToken: widget.accessToken!,
            onSaved: widget.onSaved ?? () {},
            onNavigate: widget.onNavigate ?? (_) {},
            onManualEntry: widget.onManualEntry,
            onSpeak: widget.onSpeak,
            conversation: widget.conversation ?? _localConversation,
          ),
        ],
      );
    }
    switch (_voice.phase) {
      case VoicePhase.idle:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_voice.problem == VoiceProblem.releasedEarly)
              const _Notice(
                text: 'Mic ko bolte samay dabaye rakhein, phir chhodein.',
                color: BahiColors.attention,
              ),
            _exampleCard(),
          ],
        );
      case VoicePhase.requestingPermission:
        return const _TranscriptCard(text: '', hint: 'Mic ki anumati maang rahe hain…');
      case VoicePhase.armed:
        return const _TranscriptCard(text: '', hint: 'Boliye — bolna shuru hote hi sunenge.');
      case VoicePhase.requestingTicket:
        return const _TranscriptCard(text: '', hint: 'Server se jud rahe hain…');
      case VoicePhase.listening:
      case VoicePhase.finishing:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _TranscriptCard(text: _voice.partial, hint: 'Boliye — jo suna jaayega woh yahan dikhega.'),
            if (_voice.limitReached)
              const _Notice(text: 'Samay seema poori — itna hi suna gaya.', color: BahiColors.attention),
          ],
        );
      case VoicePhase.done:
        return _doneView();
      case VoicePhase.error:
        return _errorView();
    }
  }

  Widget _doneView() {
    final heard = _voice.transcript;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TranscriptCard(
          key: const ValueKey('voice-transcript'),
          text: heard,
          hint: 'Kuch sunai nahi diya. Phir se bolein, ya khud bharein.',
          finalText: true,
        ),
        if (_voice.limitReached)
          const _Notice(text: 'Samay seema poori — itna hi suna gaya.', color: BahiColors.attention),
        if (widget.ledgerRepository != null && heard.trim().isNotEmpty) ...[
          const SizedBox(height: BahiSpacing.sm),
          VoiceCommandPanel(
            key: ValueKey(heard),
            transcript: heard,
            ledgerRepository: widget.ledgerRepository!,
            accessToken: widget.accessToken!,
            onSaved: widget.onSaved ?? () {},
            onNavigate: widget.onNavigate ?? (_) {},
            onManualEntry: widget.onManualEntry,
            onSpeak: widget.onSpeak,
            conversation: widget.conversation ?? _localConversation,
          ),
        ] else ...[
          const _Notice(text: kVoiceV1Note, color: BahiColors.brand),
          const SizedBox(height: BahiSpacing.md),
          FilledButton.icon(
            onPressed: widget.onManualEntry,
            icon: const Icon(Icons.edit_note_rounded),
            label: const Text('Khud bharein'),
          ),
        ],
      ],
    );
  }

  Widget _errorView() {
    switch (_voice.problem) {
      case VoiceProblem.micDenied:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _Notice(
              text: 'Bolne ke liye mic ki anumati chahiye. Neeche dabakar anumati dein, phir mic dabaye rakhkar '
                  'boliye — ya Type karein.',
              color: BahiColors.moneyOut,
            ),
            OutlinedButton(
              onPressed: _voice.requestPermissionAgain,
              child: const Text('Phir se anumati maangein'),
            ),
          ],
        );
      case VoiceProblem.micPermanentlyDenied:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _Notice(
              text: 'Mic ki anumati band hai. Settings → Permissions → Microphone mein jaakar chalu karein — '
                  'ya Type karein.',
              color: BahiColors.moneyOut,
            ),
            OutlinedButton(onPressed: _voice.openSettings, child: const Text('Settings kholein')),
          ],
        );
      case VoiceProblem.server:
        return _Notice(
          text: _voice.messageHi ?? _voice.messageEn ?? 'Aawaz abhi kaam nahi kar rahi. Type karein.',
          color: BahiColors.moneyOut,
        );
      default:
        return const _Notice(
          text: 'Server se sampark toot gaya. Internet dekhein aur phir se bolein — ya Type karein.',
          color: BahiColors.moneyOut,
        );
    }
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
                PopupMenuButton<_SpokenLanguage>(
                  initialValue: _language,
                  onSelected: (lang) => setState(() => _language = lang),
                  itemBuilder: (_) => [
                    for (final lang in _SpokenLanguage.values)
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
            Text(
              _examples[_language]!,
              style: const TextStyle(fontSize: 20, height: 1.5, fontWeight: FontWeight.w600, color: BahiColors.ink),
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Jo aap bolenge woh likhkar dikhaya jaayega. Entry abhi khud bharni hogi.',
              style: TextStyle(fontSize: 13, color: BahiColors.muted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    final listening = _voice.phase == VoicePhase.listening;
    final waiting = _voice.phase == VoicePhase.requestingPermission ||
        _voice.phase == VoicePhase.requestingTicket ||
        _voice.phase == VoicePhase.finishing;
    final label = switch (_voice.phase) {
      VoicePhase.listening => 'Chhodein jab bol chukein',
      VoicePhase.done || VoicePhase.error => 'Phir se bolne ke liye dabaye rakhein',
      _ => 'Bolne ke liye dabaye rakhein',
    };
    return Container(
      padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.lg, BahiSpacing.md),
      decoration: const BoxDecoration(
        color: BahiColors.card,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        boxShadow: [BoxShadow(color: Color(0x12000000), blurRadius: 16, offset: Offset(0, -4))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: 'Mic: bolne ke liye dabaye rakhein',
            child: Listener(
              key: const ValueKey('voice-mic'),
              onPointerDown: (_) => _press(),
              onPointerUp: (_) => _release(),
              onPointerCancel: (_) => _release(),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: listening ? 96 : 84,
                height: listening ? 96 : 84,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: listening ? BahiColors.moneyOut : BahiColors.brand,
                  boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 12, offset: Offset(0, 4))],
                ),
                child: waiting
                    ? const Padding(
                        padding: EdgeInsets.all(28),
                        child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
                      )
                    : const Icon(Icons.mic_rounded, color: Colors.white, size: 44),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(label, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
        ],
      ),
    );
  }
}

class _TranscriptCard extends StatelessWidget {
  const _TranscriptCard({super.key, required this.text, required this.hint, this.finalText = false});

  final String text;
  final String hint;
  final bool finalText;

  @override
  Widget build(BuildContext context) {
    final empty = text.isEmpty;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Text(
          empty ? hint : text,
          style: TextStyle(
            fontSize: empty ? 16 : 22,
            height: 1.4,
            fontWeight: finalText && !empty ? FontWeight.w700 : FontWeight.w500,
            fontStyle: empty ? FontStyle.italic : FontStyle.normal,
            color: empty ? BahiColors.muted : BahiColors.ink,
          ),
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: BahiSpacing.sm, bottom: BahiSpacing.sm),
      padding: const EdgeInsets.all(BahiSpacing.md),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(text, style: const TextStyle(fontSize: 15, color: BahiColors.ink)),
    );
  }
}

/// Bars that move only while the microphone is actually on.
class _WavePainter extends CustomPainter {
  _WavePainter(this.phase, {required this.active});
  final double phase;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final mid = size.height / 2;
    const bars = 21;
    final gap = size.width / (bars + 1);
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 6;
    for (var i = 0; i < bars; i++) {
      final x = gap * (i + 1);
      final wobble = active ? (sin(phase * 2 * pi + i * 0.65) + 1) / 2 : 0.0;
      final height = 10 + wobble * (size.height - 30);
      paint.color = BahiColors.brand.withValues(alpha: active ? 0.4 + 0.6 * wobble : 0.25);
      canvas.drawLine(Offset(x, mid - height / 2), Offset(x, mid + height / 2), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _WavePainter old) => old.phase != phase || old.active != active;
}
