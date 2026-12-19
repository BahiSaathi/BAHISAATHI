import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/voice/tap_recording.dart';
import '../core/voice/voice_controller.dart';
import '../core/voice/voice_io.dart';
import '../theme/app_theme.dart';
import 'tap_recording_bar.dart';

/// Voice V2 (prototype): speak (or type) what a form should hold, then get the
/// server's fields for that form (`CUSTOMER`, `ITEM` or `SALE`). Nothing is saved:
/// the form shows the filled fields and the shopkeeper taps its own Save (rule 5).
Future<Map<String, dynamic>?> showVoiceFill(
  BuildContext context, {
  required LedgerRepository ledgerRepository,
  required String accessToken,
  required String form,
  required String example,
}) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _VoiceFillSheet(
      ledgerRepository: ledgerRepository,
      accessToken: accessToken,
      form: form,
      example: example,
    ),
  );
}

class _VoiceFillSheet extends StatefulWidget {
  const _VoiceFillSheet({
    required this.ledgerRepository,
    required this.accessToken,
    required this.form,
    required this.example,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final String form;
  final String example;

  @override
  State<_VoiceFillSheet> createState() => _VoiceFillSheetState();
}

class _VoiceFillSheetState extends State<_VoiceFillSheet> {
  late final DeviceMicrophone _mic = DeviceMicrophone();
  late final VoiceController _voice = VoiceController(
    requestTicket: (languageCode) =>
        widget.ledgerRepository.requestVoiceTicket(widget.accessToken, languageCode: languageCode),
    openSocket: (ticket) async {
      final (uri, headers) = await widget.ledgerRepository.voiceStreamTarget(widget.accessToken, ticket);
      return connectVoiceSocket(uri, headers);
    },
    recorder: _mic,
    permissions: _mic,
  );
  final _typed = TextEditingController();
  bool _filling = false;
  String? _error;

  /// The finished sentence, shown while the form is being filled.
  String _heard = '';

  late final TapRecording _tap = TapRecording(_voice, onText: _fill);
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(onHide: _tap.cancel, onPause: _tap.cancel);

  @override
  void initState() {
    super.initState();
    _tap.addListener(_changed);
    _lifecycle; // created now, so leaving the app turns the mic off
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _tap.removeListener(_changed);
    _tap.dispose();
    _voice.dispose();
    _typed.dispose();
    super.dispose();
  }

  Future<void> _fill(String text) async {
    if (text.trim().isEmpty || !mounted) return;
    setState(() {
      _heard = text.trim();
      _filling = true;
      _error = null;
    });
    try {
      final fields = await widget.ledgerRepository.voiceFill(widget.accessToken, text.trim(), widget.form);
      if (mounted) Navigator.of(context).pop(fields);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _filling = false;
        _error = e.details['reason'] == 'llm_unavailable'
            ? 'Abhi samajh nahi paaye. Dobara boliye.'
            : e.messageHi;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _filling = false;
        _error = 'Server se baat nahi ho payi.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final heard = _tap.active ? _tap.text : _heard;
    final status = _filling
        ? 'Bhar rahe hain…'
        : switch (_tap.phase) {
            TapPhase.idle => 'Mic par tap karke boliye',
            TapPhase.starting => 'Jod rahe hain…',
            TapPhase.recording => 'Sun rahe hain…',
            TapPhase.paused => 'Ruka hua hai',
            TapPhase.finishing => 'Likh rahe hain…',
          };
    final error = _error ?? _tap.notice;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        BahiSpacing.lg, 0, BahiSpacing.lg, MediaQuery.of(context).viewInsets.bottom + BahiSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(status, textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text('Jaise: ${widget.example}', textAlign: TextAlign.center,
              style: const TextStyle(color: BahiColors.muted)),
          const SizedBox(height: BahiSpacing.md),
          Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: const EdgeInsets.all(BahiSpacing.md),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: BahiColors.cardBorder),
            ),
            child: Text(heard.isEmpty ? '…' : heard, style: const TextStyle(fontSize: 18)),
          ),
          if (error != null && !_tap.active) ...[
            const SizedBox(height: BahiSpacing.sm),
            Text(error, style: const TextStyle(color: BahiColors.moneyOut)),
          ],
          const SizedBox(height: BahiSpacing.md),
          if (_tap.active)
            TapRecordingBar(recording: _tap)
          else
            Center(
              child: Semantics(
                button: true,
                label: 'Bolne ke liye mic chalu karein',
                child: GestureDetector(
                  key: const ValueKey('fill-mic'),
                  onTap: _filling
                      ? null
                      : () {
                          setState(() {
                            _error = null;
                            _heard = '';
                          });
                          _tap.start();
                        },
                  child: Container(
                    width: 84,
                    height: 84,
                    decoration: const BoxDecoration(shape: BoxShape.circle, color: BahiColors.brand),
                    child: _filling
                        ? const Padding(
                            padding: EdgeInsets.all(28),
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 3),
                          )
                        : const Icon(Icons.mic_rounded, color: Colors.white, size: 40),
                  ),
                ),
              ),
            ),
          const SizedBox(height: BahiSpacing.md),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _typed,
                decoration: const InputDecoration(hintText: 'Ya yahan likhiye'),
                onSubmitted: _fill,
              ),
            ),
            const SizedBox(width: BahiSpacing.sm),
            FilledButton(
              onPressed: _filling ? null : () => _fill(_typed.text),
              child: const Text('Bharein'),
            ),
          ]),
        ],
      ),
    );
  }
}
