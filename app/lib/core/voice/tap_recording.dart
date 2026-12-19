import 'package:flutter/foundation.dart';

import 'voice_controller.dart';
import 'voice_io.dart' show browserListenStart, browserListenStop;

enum TapPhase {
  idle,

  /// Permission, ticket, connection: the mic is not on yet.
  starting,
  recording,

  /// The mic is off; what was said so far is kept.
  paused,

  /// The mic is off and the last words are still being written down.
  finishing,
}

/// Tap-to-talk (D-071, owner request 20 Dec 2026): one tap starts, then pause /
/// resume / stop / discard, as in ChatGPT. Nothing has to be held down.
///
/// Each stretch between a start and a pause is one ordinary [VoiceController]
/// utterance, and the texts are joined here. So a pause really turns the mic
/// off, keeps no paid speech stream open, and the server needs no change. The
/// per-utterance cap (60 s) pauses instead of losing anything.
class TapRecording extends ChangeNotifier {
  TapRecording(this._voice, {required this.onText, this.web = kIsWeb}) {
    _voice.addListener(_onVoice);
  }

  final VoiceController _voice;

  /// The whole text, once the user has pressed stop. Never called with ''.
  final void Function(String text) onText;

  /// Browser build: the browser's own speech recognition, not the streamed mic.
  final bool web;

  TapPhase phase = TapPhase.idle;

  /// What went wrong or why it paused by itself, in the shopkeeper's words.
  String? notice;

  final List<String> _said = [];
  String _live = '';
  String _language = 'hi-IN';
  bool _stopping = false;
  bool _disposed = false;
  int _webGen = 0;
  Duration _before = Duration.zero;
  DateTime? _since;

  bool get active => phase != TapPhase.idle;

  /// Everything heard so far, the live words included.
  String get text => [..._said, if (_live.isNotEmpty) _live].join(' ');

  /// How long the mic has been on, pauses left out.
  Duration get elapsed => _before + (_since == null ? Duration.zero : DateTime.now().difference(_since!));

  void _set(TapPhase next, {String? why}) {
    if (next == TapPhase.recording) {
      _since ??= DateTime.now();
    } else if (_since != null) {
      _before += DateTime.now().difference(_since!);
      _since = null;
    }
    phase = next;
    notice = why;
    if (!_disposed) notifyListeners();
  }

  Future<void> start({String languageCode = 'hi-IN'}) async {
    if (active) return;
    _said.clear();
    _live = '';
    _before = Duration.zero;
    _language = languageCode;
    await _listen();
  }

  Future<void> resume() async {
    if (phase == TapPhase.paused) await _listen();
  }

  Future<void> _listen() async {
    _stopping = false;
    _live = '';
    _set(TapPhase.starting);
    if (web) {
      final gen = ++_webGen;
      browserListenStart(_language, autoStop: false, onPartial: (p) {
        if (gen != _webGen) return;
        _live = p;
        if (!_disposed) notifyListeners();
      }, onDone: (text, error) {
        if (gen == _webGen) _segmentDone(text, error);
      });
      if (gen == _webGen && phase == TapPhase.starting) _set(TapPhase.recording);
      return;
    }
    await _voice.press(languageCode: _language);
  }

  void pause() {
    if (phase == TapPhase.starting || phase == TapPhase.recording) _endSegment();
  }

  /// Stop and hand over everything that was said.
  void stop() {
    switch (phase) {
      case TapPhase.starting || TapPhase.recording:
        _stopping = true;
        _endSegment();
      case TapPhase.finishing:
        _stopping = true;
      case TapPhase.paused:
        _deliver();
      case TapPhase.idle:
        break;
    }
  }

  void _endSegment() {
    _set(TapPhase.finishing);
    if (web) {
      browserListenStop();
    } else {
      _voice.release();
    }
  }

  /// Throw it all away: the mic goes off and nothing is sent on.
  Future<void> cancel() async {
    if (!active) return;
    _said.clear();
    _live = '';
    _stopping = false;
    _set(TapPhase.idle);
    if (web) {
      _webGen++;
      browserListenStop();
    } else {
      await _voice.cancel();
    }
  }

  void _segmentDone(String text, [String? problem]) {
    _live = '';
    if (text.trim().isNotEmpty) _said.add(text.trim());
    if (problem != null && _said.isEmpty) {
      _set(TapPhase.idle, why: problem);
    } else if (problem == null && _stopping) {
      _deliver();
    } else {
      // Paused by the user, by the 60 s cap, or by a failure after earlier
      // words: those are kept, and the user decides.
      _set(TapPhase.paused, why: problem);
    }
  }

  void _deliver() {
    final whole = _said.join(' ');
    _said.clear();
    _live = '';
    _stopping = false;
    _set(TapPhase.idle, why: whole.isEmpty ? 'Kuch suna nahi. Mic par tap karke dobara boliye.' : null);
    if (whole.isNotEmpty) onText(whole);
  }

  void _onVoice() {
    // Hands-free listening shares the controller; that is the chat screen's.
    if (web || !active || phase == TapPhase.paused || _voice.handsFree) return;
    switch (_voice.phase) {
      case VoicePhase.listening:
        _live = _voice.partial;
        if (phase == TapPhase.starting) {
          _set(TapPhase.recording);
        } else if (!_disposed) {
          notifyListeners();
        }
      case VoicePhase.finishing:
        _live = _voice.partial;
        if (phase != TapPhase.finishing) {
          _set(TapPhase.finishing);
        } else if (!_disposed) {
          notifyListeners();
        }
      case VoicePhase.done:
        _segmentDone(_voice.transcript);
        if (_voice.limitReached && phase == TapPhase.paused) {
          _set(TapPhase.paused, why: 'Ek baar mein itna hi. Aage bolne ke liye ▶ dabaiye.');
        }
      case VoicePhase.idle:
        _segmentDone(''); // let go before the mic had opened
      case VoicePhase.error:
        _segmentDone('', _problemWords());
      default:
        break;
    }
  }

  String _problemWords() => switch (_voice.problem) {
        VoiceProblem.micDenied => 'Bolne ke liye mic ki anumati chahiye. Mic par tap karke anumati dein.',
        VoiceProblem.micPermanentlyDenied =>
          'Mic ki anumati band hai. Phone ki Settings → Apps → BahiSaathi → Permissions mein chalu karein.',
        VoiceProblem.server => _voice.messageHi ?? 'Abhi sun nahi paaye. Dobara koshish karein.',
        _ => 'Internet dekh kar dobara koshish karein.',
      };

  @override
  void dispose() {
    _disposed = true;
    _voice.removeListener(_onVoice);
    if (web && active) {
      _webGen++;
      browserListenStop();
    }
    super.dispose();
  }
}
