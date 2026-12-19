/// Browser side of voice: the browser's own speech recognition (push-to-talk),
/// speech synthesis, audio playback and share. No key and no extra package —
/// only `dart:js_interop` from the SDK.
///
/// Speech recognition runs in the browser (Chrome sends the audio to its own
/// service); BahiSaathi never receives or stores audio on this path, only the
/// text, which then goes through the same propose -> read-back -> "Haan" flow.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

JSFunction? get _recognitionCtor =>
    (globalContext['SpeechRecognition'] ?? globalContext['webkitSpeechRecognition']) as JSFunction?;

/// True in browsers with speech recognition (Chrome, Edge).
bool get browserSpeechAvailable => _recognitionCtor != null;

JSObject? _recognition;
String _final = '';
String _interim = '';
Timer? _silence;
void Function(String text, String? error)? _onDone;

/// What a browser speech error means, in the shopkeeper's words.
String _errorText(String code) => switch (code) {
      'not-allowed' || 'service-not-allowed' =>
        'Mic ki permission nahi mili. Address bar mein mic icon par click karke "Allow" kijiye.',
      'audio-capture' => 'Mic nahi mila. Laptop/headset ka mic jodiye aur dobara try kijiye.',
      'no-speech' => 'Kuch suna nahi. Mic par tap karke thoda zor se boliye.',
      'network' => 'Browser ki awaaz-pehchaan ke liye internet chahiye.',
      'language-not-supported' => 'Is browser mein yeh bhasha nahi hai — Chrome use kijiye.',
      _ => 'Mic ruk gaya ($code). Dobara try kijiye.',
    };

void _finish([String? error]) {
  _silence?.cancel();
  _silence = null;
  final done = _onDone;
  _onDone = null;
  _recognition = null;
  done?.call('$_final $_interim'.replaceAll(RegExp(r'\s+'), ' ').trim(), error);
}

/// Start listening once. It stops by itself ~1.5 s after the speaker pauses (or
/// when [browserListenStop] is called) and then calls [onDone] with the text, or
/// with an error message the screen should show. With [autoStop] false a pause in
/// speaking does not end it.
///
/// "Hindi / Hinglish" (hi-IN) hears Indian names and Hindi words correctly and gives
/// Devanagari; "English" (en-IN) gives Roman script.
void browserListenStart(
  String language, {
  required void Function(String partial) onPartial,
  required void Function(String text, String? error) onDone,
  bool autoStop = true,
}) {
  final ctor = _recognitionCtor;
  if (ctor == null) {
    onDone('', 'Is browser mein mic se bolna nahi chalta — Chrome ya Edge use kijiye.');
    return;
  }
  try {
    _recognition?.callMethod('abort'.toJS);
  } catch (_) {}
  _final = '';
  _interim = '';
  _onDone = onDone;
  final r = ctor.callAsConstructor<JSObject>();
  // Hindi recognition hears Indian names and Hindi words correctly ("सुरेश", not
  // "Swedish"); the server reads Devanagari (Gemini, or basic mode's transliteration).
  r['lang'] = (language == 'en-IN' ? 'en-IN' : 'hi-IN').toJS;
  r['interimResults'] = true.toJS;
  r['continuous'] = true.toJS;
  r['maxAlternatives'] = 1.toJS;
  r['onresult'] = ((JSObject event) {
    final results = event['results'] as JSObject;
    final count = (results['length'] as JSNumber).toDartInt;
    var fin = '';
    var inter = '';
    for (var i = 0; i < count; i++) {
      final result = results.callMethod<JSObject>('item'.toJS, i.toJS);
      final best = result.callMethod<JSObject>('item'.toJS, 0.toJS);
      final text = (best['transcript'] as JSString).toDart;
      if ((result['isFinal'] as JSBoolean).toDart) {
        fin += ' $text';
      } else {
        inter += ' $text';
      }
    }
    _final = fin;
    _interim = inter;
    onPartial('$fin $inter'.replaceAll(RegExp(r'\s+'), ' ').trim());
    // The speaker paused: stop shortly after, so they need not press again.
    // Tap-to-talk (D-071) keeps listening until the user pauses or stops.
    _silence?.cancel();
    if (!autoStop) return;
    _silence = Timer(const Duration(milliseconds: 1500), () {
      try {
        r.callMethod('stop'.toJS);
      } catch (_) {
        _finish();
      }
    });
  }).toJS;
  r['onerror'] = ((JSObject event) {
    final code = (event['error'] as JSString?)?.toDart ?? 'unknown';
    // "aborted" is our own restart; "no-speech" with some text is just the end.
    if (code == 'aborted') return;
    final heard = '$_final$_interim'.trim();
    _finish(heard.isEmpty || code != 'no-speech' ? _errorText(code) : null);
  }).toJS;
  r['onend'] = (() => _finish()).toJS;
  _recognition = r;
  try {
    r.callMethod('start'.toJS);
  } catch (_) {
    _finish('Mic shuru nahi ho paya. Page refresh karke dobara try kijiye.');
  }
}

/// True while the browser is listening.
bool get browserListening => _recognition != null;

/// Stop now; [browserListenStart]'s onDone still delivers what was heard.
void browserListenStop() {
  final r = _recognition;
  if (r == null) return;
  try {
    r.callMethod('stop'.toJS);
  } catch (_) {
    _finish();
  }
}

/// Completes when the current reply has finished playing (hands-free, D-062).
Completer<void>? _speaking;

void _startSpeaking() {
  _doneSpeaking();
  _speaking = Completer<void>();
}

void _doneSpeaking() {
  final c = _speaking;
  _speaking = null;
  if (c != null && !c.isCompleted) c.complete();
}

/// Waits until the reply has finished, so hands-free listening never hears it.
Future<void> waitUntilSilent({Duration timeout = const Duration(minutes: 3)}) async {
  final c = _speaking;
  if (c == null) return;
  try {
    await c.future.timeout(timeout);
  } catch (_) {}
}

/// Speak with the browser's own voice (Hindi if the browser has one).
Future<void> speakText(String text) async {
  if (text.trim().isEmpty) return;
  try {
    final synth = globalContext['speechSynthesis'] as JSObject?;
    final ctor = globalContext['SpeechSynthesisUtterance'] as JSFunction?;
    if (synth == null || ctor == null) return;
    final utterance = ctor.callAsConstructor<JSObject>(text.toJS);
    utterance['lang'] = 'hi-IN'.toJS;
    synth.callMethod('cancel'.toJS);
    _startSpeaking();
    utterance['onend'] = (() => _doneSpeaking()).toJS;
    utterance['onerror'] = ((JSObject _) => _doneSpeaking()).toJS;
    synth.callMethod('speak'.toJS, utterance);
  } catch (_) {
    _doneSpeaking();
  }
}

JSObject? _audio;

/// Play a WAV reply (base64) from the backend's Sarvam voice.
Future<bool> playAudioB64(String audioB64) async {
  try {
    await stopAudio();
    final ctor = globalContext['Audio'] as JSFunction;
    final audio = ctor.callAsConstructor<JSObject>('data:audio/wav;base64,$audioB64'.toJS);
    _audio = audio;
    _startSpeaking();
    audio['onended'] = (() => _doneSpeaking()).toJS;
    audio['onerror'] = ((JSObject _) => _doneSpeaking()).toJS;
    final played = audio.callMethod<JSPromise?>('play'.toJS);
    if (played != null) await played.toDart;
    return true;
  } catch (_) {
    _doneSpeaking();
    return false;
  }
}

/// Stop a reply that is still playing.
Future<void> stopAudio() async {
  try {
    _audio?.callMethod('pause'.toJS);
    _audio = null;
    (globalContext['speechSynthesis'] as JSObject?)?.callMethod('cancel'.toJS);
  } catch (_) {}
  _doneSpeaking();
}

/// The browser's share sheet where there is one (phones); otherwise the text is
/// copied to the clipboard.
Future<void> shareText(String text) async {
  try {
    final navigator = globalContext['navigator'] as JSObject;
    if (navigator.has('share')) {
      final data = JSObject();
      data['text'] = text.toJS;
      await navigator.callMethod<JSPromise>('share'.toJS, data).toDart;
      return;
    }
    final clipboard = navigator['clipboard'] as JSObject?;
    if (clipboard != null) {
      await clipboard.callMethod<JSPromise>('writeText'.toJS, text.toJS).toDart;
    }
  } catch (_) {}
}
