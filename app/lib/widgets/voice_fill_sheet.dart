import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/voice/voice_controller.dart';
import '../core/voice/voice_io.dart';
import '../theme/app_theme.dart';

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

  // Web build: the browser's own speech recognition.
  bool _webListening = false;
  String _webPartial = '';

  /// Phone: press and hold. Browser: tap, speak, it stops when you pause.
  void _micDown() {
    if (_filling) return;
    if (kIsWeb) {
      if (_webListening) {
        browserListenStop();
        return;
      }
      setState(() {
        _webListening = true;
        _webPartial = '';
        _error = null;
      });
      browserListenStart(
        'hi-IN',
        onPartial: (p) {
          if (mounted) setState(() => _webPartial = p);
        },
        onDone: (text, error) {
          if (!mounted) return;
          setState(() {
            _webListening = false;
            _error = error;
            if (text.isNotEmpty) _webPartial = text;
          });
          if (error == null && text.isNotEmpty) _fill(text);
        },
      );
      return;
    }
    _voice.press(languageCode: 'hi-IN');
  }

  void _micUp() {
    if (!kIsWeb) _voice.release();
  }

  @override
  void initState() {
    super.initState();
    _voice.addListener(_changed);
  }

  void _changed() {
    if (!mounted) return;
    if (_voice.phase == VoicePhase.done && _voice.transcript.trim().isNotEmpty && !_filling) {
      _fill(_voice.transcript);
    }
    setState(() {});
  }

  @override
  void dispose() {
    _voice.removeListener(_changed);
    _voice.dispose();
    _typed.dispose();
    super.dispose();
  }

  Future<void> _fill(String text) async {
    if (text.trim().isEmpty) return;
    setState(() {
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
    final phase = _voice.phase;
    final listening = phase == VoicePhase.listening || _webListening;
    final heard = _webPartial.isNotEmpty
        ? _webPartial
        : (phase == VoicePhase.done ? _voice.transcript : _voice.partial);
    final status = _filling
        ? 'Bhar rahe hain…'
        : _webListening
            ? 'Sun rahe hain…'
            : switch (phase) {
            VoicePhase.listening => 'Sun rahe hain…',
            VoicePhase.finishing => 'Likh rahe hain…',
            VoicePhase.requestingTicket || VoicePhase.requestingPermission => 'Jod rahe hain…',
            VoicePhase.error => 'Ruk gaya — dobara dabaye rakhein',
            _ => kIsWeb ? 'Mic dabaiye aur boliye' : 'Mic dabaye rakhkar boliye',
          };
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
          if (_error != null) ...[
            const SizedBox(height: BahiSpacing.sm),
            Text(_error!, style: const TextStyle(color: BahiColors.moneyOut)),
          ],
          const SizedBox(height: BahiSpacing.md),
          Center(
            child: Listener(
              onPointerDown: (_) => _micDown(),
              onPointerUp: (_) => _micUp(),
              onPointerCancel: (_) => _micUp(),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: listening ? 96 : 84,
                height: listening ? 96 : 84,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: listening ? BahiColors.moneyOut : BahiColors.brand,
                ),
                child: _filling
                    ? const Padding(
                        padding: EdgeInsets.all(28),
                        child: CircularProgressIndicator(color: Colors.white, strokeWidth: 3),
                      )
                    : const Icon(Icons.mic_rounded, color: Colors.white, size: 40),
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
