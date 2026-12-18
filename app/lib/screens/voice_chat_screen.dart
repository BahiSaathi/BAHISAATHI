import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/voice/voice_controller.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../core/voice/voice_io.dart'
    show browserListenStart, browserListenStop, playAudioB64, shareText, stopAudio, waitUntilSilent;
import '../theme/app_theme.dart';
import '../widgets/voice_command_panel.dart';

/// One bubble in the BahiSaathi chat.
class ChatMessage {
  ChatMessage.user(this.text)
      : fromUser = true,
        proposal = null;
  ChatMessage.bot(this.text, {this.proposal}) : fromUser = false;

  final bool fromUser;
  final String text;

  /// The server's proposal behind a bot message (read-back, question, ...).
  final Map<String, dynamic>? proposal;

  /// Set once a read-back/question has been answered, so its buttons go away.
  bool answered = false;

  /// A saved result (green) or a failure (red) note under a bot message.
  bool? ok;
}

final _modeWord = RegExp(r'baa?t\s*(chee?t|chit)|hands?\s*free|बात\s*(चीत|चित)');
final _onWord = RegExp(r'\b(on|chalu|chaalu|shuru|start|chalao|kholo)\b|ऑन|ओन|चालू|शुरू|स्टार्ट|चलाओ|खोलो');
final _offWord = RegExp(r'\b(off|band|bandh|bnd|stop|roko|hatao)\b|बंद|बन्द|ऑफ|स्टॉप|रोको|हटाओ');
final _bareStop = RegExp(
    r'^(band|bandh|bnd|stop|bas|बंद|बन्द|स्टॉप|बस)'
    r'( (karo|kar do|kardo|krdo|kr do|kar dijiye|karein|करो|कर दो|करदो|कर दीजिए|करें))?$'
    r'|^(ruk jao|रुक जाओ)$');

/// A spoken or typed "Baat-cheet mode on karo" (true) / "... band karo" (false);
/// null for anything else, which goes to the server as usual. While the mode is
/// on, a bare "band karo" / "bas" / "stop" also turns it off. Roman and Devanagari,
/// since the recogniser writes Hindi in either.
bool? handsFreeCommand(String text, {required bool handsFreeOn}) {
  final t = text.toLowerCase().replaceAll(RegExp(r'[।.,!?"\x27\-]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.isEmpty) return null;
  if (_modeWord.hasMatch(t)) {
    if (_offWord.hasMatch(t)) return false;
    if (_onWord.hasMatch(t)) return true;
    return null;
  }
  if (handsFreeOn && _bareStop.hasMatch(t)) return false;
  return null;
}

/// Voice V2: a two-way conversation with BahiSaathi, like a chat — every message
/// stays on screen; replies are also spoken. The mic is push-to-talk; typing works too.
///
/// "Baat-cheet mode" (hands-free, D-062): after each reply has finished playing,
/// the mic opens by itself for 8 seconds; speaking is enough, and silence sends.
/// Nobody speaks → it goes to sleep until the mic is pressed. A spoken "haan"
/// heard this way cannot save money or stock (a tap is needed, owner decision).
///
/// The server only proposes (rule 1). Every write is read back (shown and spoken) and is
/// saved only on the shopkeeper's "haan" — spoken or tapped (rule 5).
class VoiceChatScreen extends StatefulWidget {
  const VoiceChatScreen({
    super.key,
    required this.controller,
    required this.ledgerRepository,
    required this.accessToken,
    required this.conversation,
    required this.onClose,
    required this.onSaved,
    required this.onNavigate,
    this.onSpeak,
  });

  final VoiceController controller;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoiceConversation conversation;
  final VoidCallback onClose;
  final VoidCallback onSaved;
  final void Function(VoiceNavigation target) onNavigate;
  final void Function(String text)? onSpeak;

  @override
  State<VoiceChatScreen> createState() => _VoiceChatScreenState();
}

class _VoiceChatScreenState extends State<VoiceChatScreen> {
  VoiceController get _voice => widget.controller;
  final _scroll = ScrollController();
  final _input = TextEditingController();
  bool _thinking = false;
  String _language = 'hi-IN';

  List<ChatMessage> get _messages => widget.conversation.messages.cast<ChatMessage>();

  /// The transcript of the current press has been sent (one send per recording).
  bool _handled = false;

  // Web build: the browser's own speech recognition instead of the streamed mic.
  bool _webListening = false;
  String _webPartial = '';

  /// Baat-cheet mode is on (hands-free follow-up listening after each reply).
  bool _handsFree = false;

  /// The last follow-up window passed in silence; the mic waits for a press.
  bool _asleep = false;

  /// The current web listening was opened automatically (not by a tap).
  bool _webAuto = false;
  Timer? _webWindow;

  /// Only the latest reply may open the mic after it has been spoken.
  int _sayGen = 0;

  /// Follow-up windows in a row that heard noise but no words.
  int _emptyTurns = 0;

  /// The mic button is held down (phone push-to-talk).
  bool _pressing = false;

  static const _window = Duration(seconds: 8);

  late final AppLifecycleListener _lifecycle = AppLifecycleListener(
    onHide: () => _setHandsFree(false),
    onPause: () => _setHandsFree(false),
  );

  /// [announce]: say so when it is turned off (a tap or a spoken "band karo"),
  /// but not when the app is merely leaving the screen.
  void _setHandsFree(bool on, {bool announce = false}) {
    if (!mounted || _handsFree == on) return;
    setState(() {
      _handsFree = on;
      _asleep = false;
      _emptyTurns = 0;
    });
    if (on) {
      // Short on purpose (owner, 18 Dec 2026): it is shown and spoken every time.
      _bot('Baat-cheet mode on hai. Kripya boliye, kya karna hai?');
    } else {
      _stopAutoListening();
      if (announce) _bot('Baat-cheet mode band. Ab bolne ke liye mic dabaiye.', listenAfter: false);
    }
  }

  /// "Baat-cheet mode on karo" / "band karo", heard or typed: switched here on the
  /// phone. It is an app setting, not a shop action, so it never goes to the server.
  void _voiceToggle(bool on) {
    if (on == _handsFree) {
      _bot(on ? 'Baat-cheet mode pehle se chalu hai — boliye.' : 'Baat-cheet mode pehle se band hai.',
          listenAfter: on);
      return;
    }
    _setHandsFree(on, announce: true);
  }

  void _stopAutoListening() {
    _webWindow?.cancel();
    if (_webAuto && _webListening) browserListenStop();
    if (_voice.phase == VoicePhase.armed) _voice.cancel();
  }

  /// After a reply has been spoken: listen for the next sentence, hands-free.
  Future<void> _listenAgain() async {
    if (!mounted || !_handsFree || _thinking) return;
    setState(() => _asleep = false);
    if (kIsWeb) {
      if (_webListening) return;
      _webAuto = true;
      setState(() {
        _webListening = true;
        _webPartial = '';
      });
      // The browser waits for speech on its own; give up after the window.
      _webWindow?.cancel();
      _webWindow = Timer(_window, () {
        if (_webListening && _webPartial.isEmpty) browserListenStop();
      });
      browserListenStart(_language, onPartial: (p) {
        if (mounted) setState(() => _webPartial = p);
      }, onDone: (text, error) {
        _webWindow?.cancel();
        if (!mounted) return;
        setState(() {
          _webListening = false;
          _webPartial = '';
          _webAuto = false;
        });
        if (text.isNotEmpty && error == null) {
          _send(text, handsFree: true);
        } else {
          setState(() => _asleep = true);
        }
      });
      return;
    }
    if (_voice.busy) return;
    await _voice.listenHandsFree(languageCode: _language, window: _window);
  }

  /// Phone: press and hold. Browser: tap to start, it stops by itself when the
  /// speaker pauses (or tap again to stop now).
  Future<void> _micDown() async {
    stopAudio(); // the shopkeeper talks over the reply
    _sayGen++; // a reply still on its way must not open the mic afterwards
    if (mounted && _asleep) setState(() => _asleep = false);
    if (kIsWeb) {
      if (_webAuto && _webListening) {
        browserListenStop(); // hands-free already listening: this tap sends now
        return;
      }
      if (_webListening) {
        browserListenStop();
        return;
      }
      if (_thinking) return;
      setState(() {
        _webListening = true;
        _webPartial = '';
      });
      browserListenStart(
        _language,
        onPartial: (p) {
          if (mounted) setState(() => _webPartial = p);
        },
        onDone: (text, error) {
          if (!mounted) return;
          setState(() {
            _webListening = false;
            _webPartial = '';
          });
          if (error != null) {
            _bot(error, speak: false);
          } else if (text.isNotEmpty) {
            _send(text);
          }
        },
      );
      return;
    }
    if (_thinking) return;
    _pressing = true;
    // A press while hands-free is armed takes over as an ordinary press.
    if (_voice.phase == VoicePhase.armed) await _voice.cancel();
    if (!_pressing) return; // let go while the armed mic was being turned off
    await _voice.press(languageCode: _language);
  }

  void _micUp() {
    if (kIsWeb || !_pressing) return;
    _pressing = false;
    _voice.release();
  }

  @override
  void initState() {
    super.initState();
    _voice.addListener(_onVoice);
    _lifecycle; // created now, so leaving the app turns Baat-cheet mode off
    if (_messages.isEmpty) {
      _messages.add(ChatMessage.bot(
        'Namaste! Main BahiSaathi hun. Boliye kya karna hai — jaise "Ramesh ka 2 kilo '
        'chawal ka bill banao", "Suresh se 500 mile", ya "naya item Maggi 15 rupaye packet".',
      ));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _webWindow?.cancel();
    _voice.removeListener(_onVoice);
    _voice.dispose();
    _scroll.dispose();
    _input.dispose();
    super.dispose();
  }

  void _onVoice() {
    if (!mounted) return;
    if (_voice.phase != VoicePhase.done) _handled = false;
    if (_voice.phase == VoicePhase.done && !_handled) {
      final heard = _voice.transcript.trim();
      if (heard.isNotEmpty && !_thinking) {
        _handled = true;
        _emptyTurns = 0;
        _send(heard, handsFree: _voice.handsFree);
        return;
      }
      // Noise opened the stream but no words came: listen once more, then sleep
      // (a noisy shop must not keep a paid stream opening forever).
      if (heard.isEmpty && _voice.handsFree && _handsFree) {
        _handled = true;
        if (++_emptyTurns < 2) {
          _listenAgain();
        } else {
          _emptyTurns = 0;
          _asleep = true;
        }
      }
    }
    if (_voice.phase == VoicePhase.idle && _voice.armedTimedOut && _handsFree) _asleep = true;
    if (_voice.phase == VoicePhase.error && _voice.handsFree && _handsFree) _asleep = true;
    setState(() {});
    _toBottom();
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent + 200,
            duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  /// Speak a reply: Sarvam's natural voice through the backend; Android's own voice if
  /// that is unavailable. Never blocks the chat. In Baat-cheet mode the mic opens
  /// once the latest reply has finished playing — never while it is still talking.
  Future<void> _say(String text, {bool listenAfter = true}) async {
    if (text.trim().isEmpty) return;
    final gen = ++_sayGen;
    var played = false;
    try {
      final audio = await widget.ledgerRepository.speakAudio(widget.accessToken, text, language: _language);
      played = gen == _sayGen && await playAudioB64(audio);
    } catch (_) {}
    if (gen != _sayGen) return; // a newer reply (or a mic press) took over
    if (!played) widget.onSpeak?.call(text);
    await Future<void>.delayed(const Duration(milliseconds: 300)); // playback starts
    await waitUntilSilent();
    if (listenAfter && gen == _sayGen && mounted) await _listenAgain();
  }

  void _bot(String text, {Map<String, dynamic>? proposal, bool speak = true, bool listenAfter = true}) {
    setState(() => _messages.add(ChatMessage.bot(text, proposal: proposal)));
    if (speak) _say(text, listenAfter: listenAfter);
    _toBottom();
  }

  /// Retire the buttons on every earlier question/read-back.
  void _closeOpen() {
    for (final m in _messages) {
      m.answered = true;
    }
  }

  Future<void> _send(String text, {bool handsFree = false}) async {
    final conv = widget.conversation;
    final toggle = handsFreeCommand(text, handsFreeOn: _handsFree);
    if (toggle != null) {
      setState(() => _messages.add(ChatMessage.user(text)));
      _voiceToggle(toggle);
      _toBottom();
      return;
    }
    setState(() {
      _closeOpen();
      _messages.add(ChatMessage.user(text));
      _thinking = true;
    });
    _toBottom();
    try {
      final p = await widget.ledgerRepository.interpretVoice(
        widget.accessToken,
        text,
        history: List.of(conv.turns),
        pending: conv.pending,
      );
      if (!mounted) return;
      conv.add('user', text);
      conv.add('assistant', p['say'] as String? ?? '');
      conv.pending = (p['pending'] as Map?)?.cast<String, dynamic>();
      setState(() => _thinking = false);
      final kind = p['kind'] as String? ?? 'answer';
      if (kind == 'execute') {
        final intent = p['intent'] as String? ?? '';
        if (requiresTapConfirm(intent, handsFree: handsFree)) {
          // Heard hands-free: anyone at the counter could have said "haan". The
          // read-back stays, with its buttons; saving needs a tap (D-062).
          _bot('Paise ya stock ka kaam hai — save karne ke liye neeche "Haan, save karein" dabaiye.',
              proposal: {...p, 'kind': 'confirm'}, listenAfter: false);
          return;
        }
        await _execute(p);
        return;
      }
      final reply = (p['reply'] as String?)?.trim() ?? '';
      final say = p['say'] as String? ?? '';
      // A friendly spoken acknowledgement first ("Haan ji, Rahul ka bill bana raha hun."),
      // then what needs a decision -- both shown and spoken.
      _bot(reply.isEmpty ? say : '$reply\n$say', proposal: p);
      if (kind == 'navigate') {
        final action = (p['action'] as Map?)?.cast<String, dynamic>();
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        if (!mounted) return;
        widget.onNavigate(VoiceNavigation(
          p['screen'] as String? ?? 'HOME',
          customerId: p['customer_id'] as String? ?? action?['customer_id'] as String?,
          customerName: action?['customer_name'] as String?,
        ));
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _thinking = false);
      final reason = e.details['reason'];
      _bot(reason == 'llm_unavailable' || reason == 'llm_not_configured'
          ? 'Maaf kijiye, abhi samajh nahi paaya. Dobara boliye.'
          : e.messageHi);
    } catch (_) {
      if (!mounted) return;
      setState(() => _thinking = false);
      _bot('Server se baat nahi ho payi. Internet dekh kar dobara boliye.');
    }
  }

  /// Save a confirmed proposal. The keys are frozen on the proposal map, so pressing
  /// "Haan" twice -- or a retry -- can never save twice.
  Future<void> _execute(Map<String, dynamic> p) async {
    final action = (p['action'] as Map).cast<String, dynamic>();
    final key = (p['_key'] ??= newIdempotencyKey()) as String;
    final customerKey = (p['_customerKey'] ??= newIdempotencyKey()) as String;
    setState(() => _thinking = true);
    try {
      final done = await runVoiceAction(
        widget.ledgerRepository,
        widget.accessToken,
        p['intent'] as String,
        Map.of(action),
        key: key,
        customerKey: customerKey,
      );
      widget.conversation.pending = null;
      widget.conversation.add('assistant', done);
      if (!mounted) return;
      setState(() => _thinking = false);
      _bot('✅ $done');
      widget.onSaved();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _thinking = false);
      _bot(e.code == 'FORBIDDEN'
          ? 'Yeh kaam sirf dukaan ke maalik kar sakte hain.'
          : 'Save nahi hua: ${e.messageHi}');
    } catch (_) {
      if (!mounted) return;
      setState(() => _thinking = false);
      _bot('Server se jawab nahi aaya. "Haan" dobara boliye — do baar save nahi hoga.');
    }
  }

  void _sendTyped() {
    final text = _input.text.trim();
    if (text.isEmpty || _thinking) return;
    _input.clear();
    _send(text);
  }

  @override
  Widget build(BuildContext context) {
    final listening = _voice.phase == VoicePhase.listening ||
        _voice.phase == VoicePhase.armed ||
        _webListening;
    final busyMic = _voice.phase == VoicePhase.requestingTicket ||
        _voice.phase == VoicePhase.requestingPermission ||
        _voice.phase == VoicePhase.finishing;
    final live = _webListening
        ? _webPartial
        : (listening || _voice.phase == VoicePhase.finishing) ? _voice.partial : '';
    return Scaffold(
      backgroundColor: BahiColors.canvas,
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.close), tooltip: 'Band karein', onPressed: widget.onClose),
        title: const Row(children: [
          CircleAvatar(radius: 16, backgroundColor: BahiColors.brand,
              child: Icon(Icons.auto_awesome, color: Colors.white, size: 18)),
          SizedBox(width: 10),
          Text('BahiSaathi'),
        ]),
        actions: [
          IconButton(
            tooltip: _handsFree ? 'Baat-cheet mode band karein' : 'Baat-cheet mode (bina dabaye bolein)',
            isSelected: _handsFree,
            onPressed: () => _setHandsFree(!_handsFree, announce: true),
            icon: const Icon(Icons.hearing_disabled_rounded),
            selectedIcon: const Icon(Icons.hearing_rounded, color: BahiColors.brand),
          ),
          PopupMenuButton<String>(
            tooltip: 'Bhasha',
            initialValue: _language,
            onSelected: (v) => setState(() => _language = v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'hi-IN', child: Text('Hindi / Hinglish')),
              PopupMenuItem(value: 'en-IN', child: Text('English')),
            ],
            icon: const Icon(Icons.translate_rounded),
          ),
          IconButton(
            tooltip: 'Nayi baat',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => setState(() {
              widget.conversation.clear();
              _messages.add(ChatMessage.bot('Nayi baat shuru. Boliye kya karna hai?'));
            }),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              itemCount: _messages.length + (live.isNotEmpty || _thinking ? 1 : 0),
              itemBuilder: (context, i) {
                if (i >= _messages.length) {
                  return live.isNotEmpty
                      ? _Bubble(text: live, fromUser: true, faded: true)
                      : const _TypingBubble();
                }
                return _message(_messages[i]);
              },
            ),
          ),
          _composer(listening: listening, busyMic: busyMic),
        ],
      ),
    );
  }

  Widget _message(ChatMessage m) {
    if (m.fromUser) return _Bubble(text: m.text, fromUser: true);
    final p = m.proposal;
    final kind = p?['kind'] as String?;
    final action = (p?['action'] as Map?)?.cast<String, dynamic>();
    final lines = (action?['lines'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    final open = !m.answered && !_thinking;
    return _Bubble(
      text: m.text,
      fromUser: false,
      extra: [
        if (kind == 'confirm' && lines.isNotEmpty) ...[
          const SizedBox(height: 8),
          for (final l in lines)
            Row(children: [
              Expanded(child: Text('${l['qty']} ${l['unit'] ?? ''}  ${l['description']}',
                  style: const TextStyle(fontSize: 14))),
              Text('₹${formatPaiseAsRupees(l['line_total_paise'] as int)}',
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            ]),
          if (action?['total_paise'] is int)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('Kul ₹${formatPaiseAsRupees(action!['total_paise'] as int)}',
                  style: const TextStyle(fontWeight: FontWeight.w800)),
            ),
        ],
        if (open && kind == 'confirm') ...[
          const SizedBox(height: 10),
          // Expanded: the app theme gives buttons an infinite minimum width
          // (Size.fromHeight), which a bare Row cannot lay out.
          Row(children: [
            Expanded(
              flex: 3,
              child: FilledButton(
                onPressed: () {
                  setState(() => m.answered = true);
                  widget.conversation.add('user', 'haan');
                  _execute(p!);
                },
                child: const Text('Haan, save karein'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: OutlinedButton(onPressed: () => _send('nahi'), child: const Text('Nahi')),
            ),
          ]),
        ],
        if (open && kind == 'ask') ...[
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 6, children: [
            FilledButton(onPressed: () => _send('haan, jod do'), child: const Text('Haan, jodiye')),
            OutlinedButton(onPressed: () => _send('nahi, sirf bill'), child: const Text('Nahi, sirf bill')),
          ]),
        ],
        // Charan C (D-067): a reminder draft — read here, sent by the owner's own
        // tap through the phone's share sheet (WhatsApp / SMS). Never sent by voice.
        if (kind == 'reminder' && action?['text'] is String) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: BahiColors.canvas,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(action!['text'] as String, style: const TextStyle(fontSize: 15)),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: FilledButton.icon(
                icon: const Icon(Icons.send_rounded),
                label: const Text('Bhejein'),
                onPressed: () => shareText(action['text'] as String),
              ),
            ),
          ]),
        ],
      ],
    );
  }

  String _status({required bool listening}) {
    final auto = _webAuto || _voice.handsFree;
    if (_voice.phase == VoicePhase.armed || (_webAuto && _webListening && _webPartial.isEmpty)) {
      return 'Boliye, sun raha hun…';
    }
    if (listening) return auto ? 'Sun raha hun… rukte hi bhej dunga' : 'Sun raha hun… chhodte hi bhej dunga';
    if (_handsFree && _asleep) return 'So gaya — bolne ke liye mic dabaiye';
    return 'Ek second…';
  }

  Widget _composer({required bool listening, required bool busyMic}) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: BahiColors.cardBorder)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (listening || busyMic || (_handsFree && _asleep))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                _status(listening: listening),
                style: const TextStyle(color: BahiColors.muted),
              ),
            ),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _input,
                maxLines: 1,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendTyped(),
                decoration: InputDecoration(
                  hintText: kIsWeb ? 'Likhiye ya mic dabakar boliye' : 'Likhiye ya mic dabaye rakhkar boliye',
                  filled: true,
                  fillColor: BahiColors.canvas,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                  suffixIcon: IconButton(icon: const Icon(Icons.send_rounded), onPressed: _sendTyped),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Listener(
              onPointerDown: (_) => _micDown(),
              onPointerUp: (_) => _micUp(),
              onPointerCancel: (_) => _micUp(),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: listening ? 64 : 56,
                height: listening ? 64 : 56,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: listening ? BahiColors.moneyOut : BahiColors.brand,
                  boxShadow: listening
                      ? [BoxShadow(color: BahiColors.moneyOut.withValues(alpha: 0.35), blurRadius: 16, spreadRadius: 4)]
                      : null,
                ),
                child: Icon(listening ? Icons.graphic_eq_rounded : Icons.mic_rounded, color: Colors.white, size: 28),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.text, required this.fromUser, this.extra = const [], this.faded = false});

  final String text;
  final bool fromUser;
  final List<Widget> extra;
  final bool faded;

  @override
  Widget build(BuildContext context) {
    final bubble = Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.8),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: fromUser ? BahiColors.brand.withValues(alpha: faded ? 0.55 : 1) : Colors.white,
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(18),
          topRight: const Radius.circular(18),
          bottomLeft: Radius.circular(fromUser ? 18 : 4),
          bottomRight: Radius.circular(fromUser ? 4 : 18),
        ),
        border: fromUser ? null : Border.all(color: BahiColors.cardBorder),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(text, style: TextStyle(fontSize: 16, color: fromUser ? Colors.white : BahiColors.ink)),
        ...extra,
      ]),
    );
    return Align(alignment: fromUser ? Alignment.centerRight : Alignment.centerLeft, child: bubble);
  }
}

class _TypingBubble extends StatelessWidget {
  const _TypingBubble();

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: BahiColors.cardBorder),
        ),
        child: const Row(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          SizedBox(width: 10),
          Text('Soch raha hun…', style: TextStyle(color: BahiColors.muted)),
        ]),
      ),
    );
  }
}
