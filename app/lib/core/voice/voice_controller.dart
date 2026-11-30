/// Push-to-talk, as a small state machine (Voice V1, D-057):
///
///     idle ─press─► requestingPermission ─► requestingTicket ─ready─► listening ─release─► finishing ─final─► done
///                     │ released before listening → idle (with a hint); the mic never starts
///                     │ cap reached → finishing
///                     └──────────────────── any failure ────────────────────► error
///
/// It only *hears*. The transcript is shown and that is all: nothing is
/// parsed, proposed or saved here (CLAUDE.md rules 1 and 5). Audio goes from
/// the microphone stream straight to the socket and is never kept.
///
/// The microphone is on only while the button is held (D-003). After every
/// `await` the controller re-checks that the same press is still current,
/// not cancelled, not disposed and in the expected phase — and turns the
/// microphone off if anything changed while it was starting (review HIGH-2).
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart' show ChangeNotifier;

import '../api_client.dart';
import 'voice_io.dart';

enum VoicePhase { idle, requestingPermission, requestingTicket, listening, finishing, done, error }

/// Why the controller is in [VoicePhase.error] — or, for [releasedEarly],
/// why it went back to idle.
enum VoiceProblem {
  none,
  micDenied,
  micPermanentlyDenied,
  server, // the server refused; its own Hindi/English message is shown
  connection,
  releasedEarly,
}

/// 100 ms of 16 kHz PCM16. The server refuses frames over 500 ms.
const int kVoiceFrameBytes = 3200;

class VoiceController extends ChangeNotifier {
  VoiceController({
    required this.requestTicket,
    required this.openSocket,
    required this.recorder,
    required this.permissions,
    this.readyTimeout = const Duration(seconds: 10),
    this.finalTimeout = const Duration(seconds: 15),
  });

  final Future<VoiceTicket> Function(String languageCode) requestTicket;
  final Future<VoiceSocket> Function(VoiceTicket ticket) openSocket;
  final VoiceRecorder recorder;
  final MicPermissionService permissions;
  final Duration readyTimeout;
  final Duration finalTimeout;

  VoicePhase phase = VoicePhase.idle;
  VoiceProblem problem = VoiceProblem.none;

  /// The utterance so far, while listening and finishing.
  String partial = '';

  /// What was heard, once [phase] is [VoicePhase.done]. May be empty.
  String transcript = '';

  /// The server's own messages for a refusal (Hindi first).
  String? messageHi;
  String? messageEn;
  String? errorCode;

  /// True when the server stopped the recording at its cap.
  bool limitReached = false;

  /// The per-recording cap: 60 s (owner decision), or less when the shop's
  /// daily voice time is nearly used up. Taken from the ticket and `ready`.
  int maxUtteranceMs = 60000;
  DateTime? listeningSince;

  VoiceSocket? _socket;
  StreamSubscription<Map<String, dynamic>>? _socketSub;
  StreamSubscription<Uint8List>? _micSub;
  Completer<void>? _ready;
  Timer? _finalTimer;
  bool _releaseRequested = false;
  bool _disposed = false;
  bool _recorderStarting = false;
  int _attempt = 0;

  bool get busy =>
      phase == VoicePhase.requestingPermission ||
      phase == VoicePhase.requestingTicket ||
      phase == VoicePhase.listening ||
      phase == VoicePhase.finishing;

  void _set(VoicePhase next, {VoiceProblem? why}) {
    phase = next;
    if (why != null) problem = why;
    if (!_disposed) notifyListeners();
  }

  /// Is press number [attempt] still the live one, in [expected]?
  bool _current(int attempt, VoicePhase expected) => attempt == _attempt && !_disposed && phase == expected;

  /// The button went down.
  Future<void> press({String languageCode = 'hi-IN'}) async {
    if (busy) return;
    final attempt = ++_attempt;
    partial = '';
    transcript = '';
    messageHi = null;
    messageEn = null;
    errorCode = null;
    limitReached = false;
    listeningSince = null;
    _releaseRequested = false;
    problem = VoiceProblem.none;

    _set(VoicePhase.requestingPermission);
    final permission = await permissions.request();
    if (!_current(attempt, VoicePhase.requestingPermission)) return;
    if (permission != MicPermission.granted) {
      _set(VoicePhase.error, why: _problemFor(permission));
      return;
    }
    // A system permission dialog takes the finger off the button: that
    // release counts. Nothing is recorded until the user presses again.
    if (_releaseRequested) {
      _set(VoicePhase.idle, why: VoiceProblem.releasedEarly);
      return;
    }

    _set(VoicePhase.requestingTicket);
    try {
      final ticket = await requestTicket(languageCode);
      if (!_current(attempt, VoicePhase.requestingTicket)) return;
      maxUtteranceMs = ticket.maxUtteranceMs;
      if (_releaseRequested) {
        await _backToIdleEarly();
        return;
      }

      final socket = await openSocket(ticket);
      if (!_current(attempt, VoicePhase.requestingTicket)) {
        await socket.close();
        return;
      }
      _socket = socket;
      _ready = Completer<void>();
      _socketSub = socket.messages.listen(_onMessage, onDone: _onSocketClosed, onError: (_) => _onSocketClosed());
      await _ready!.future.timeout(readyTimeout);
      if (!_current(attempt, VoicePhase.requestingTicket)) return;
      if (_releaseRequested) {
        await _backToIdleEarly();
        return;
      }

      _recorderStarting = true;
      final Stream<Uint8List> audio;
      try {
        audio = await recorder.start();
      } finally {
        _recorderStarting = false;
      }
      if (!_current(attempt, VoicePhase.requestingTicket)) {
        // Cancelled, refused by the server, or disposed while the microphone
        // was starting: it must not stay on.
        await _stopRecorderQuietly();
        if (_disposed) await _disposeRecorderQuietly();
        return;
      }
      _micSub = audio.listen(_forward);
      listeningSince = DateTime.now();
      _set(VoicePhase.listening);
      if (_releaseRequested) await release();
    } on ApiException catch (e) {
      if (attempt != _attempt || _disposed) return;
      await _teardown();
      errorCode = e.code;
      messageHi = e.messageHi;
      messageEn = e.messageEn;
      _set(VoicePhase.error, why: VoiceProblem.server);
    } on SessionEndedException {
      if (attempt != _attempt || _disposed) return;
      await _teardown();
      _set(VoicePhase.error, why: VoiceProblem.connection);
    } catch (_) {
      if (attempt != _attempt || _disposed || phase == VoicePhase.error) return;
      await _teardown();
      _set(VoicePhase.error, why: VoiceProblem.connection);
    }
  }

  /// Sends audio in frames of at most [kVoiceFrameBytes].
  void _forward(Uint8List chunk) {
    final socket = _socket;
    if (socket == null) return;
    for (var start = 0; start < chunk.length; start += kVoiceFrameBytes) {
      socket.sendAudio(Uint8List.sublistView(chunk, start, math.min(start + kVoiceFrameBytes, chunk.length)));
    }
  }

  static VoiceProblem _problemFor(MicPermission permission) =>
      permission == MicPermission.permanentlyDenied ? VoiceProblem.micPermanentlyDenied : VoiceProblem.micDenied;

  /// The "ask again" button: asks for the microphone, and nothing else. It
  /// never starts a recording — only holding the mic does (review HIGH-2 A).
  Future<void> requestPermissionAgain() async {
    if (busy) return;
    final attempt = ++_attempt;
    final permission = await permissions.request();
    if (attempt != _attempt || _disposed) return;
    if (permission == MicPermission.granted) {
      _set(VoicePhase.idle, why: VoiceProblem.none);
    } else {
      _set(VoicePhase.error, why: _problemFor(permission));
    }
  }

  /// The button came up.
  Future<void> release() async {
    if (phase == VoicePhase.requestingPermission || phase == VoicePhase.requestingTicket) {
      _releaseRequested = true;
      return;
    }
    if (phase != VoicePhase.listening) return;
    // Forwarding stops at once (synchronously) — no audio follows "end" — and
    // the screen shows "finishing" while the recorder winds down.
    final stopping = _stopMic();
    _socket?.sendJson({'type': 'end'});
    _enterFinishing();
    await stopping;
  }

  /// Abandon the utterance: nothing more is sent, nothing is shown.
  Future<void> cancel() async {
    _attempt++;
    _socket?.sendJson({'type': 'cancel'});
    await _teardown();
    partial = '';
    _set(VoicePhase.idle, why: VoiceProblem.none);
  }

  void _enterFinishing() {
    _finalTimer?.cancel();
    _finalTimer = Timer(finalTimeout, () {
      if (phase == VoicePhase.finishing) {
        _teardown();
        _set(VoicePhase.error, why: VoiceProblem.connection);
      }
    });
    _set(VoicePhase.finishing);
  }

  Future<void> _backToIdleEarly() async {
    await _teardown();
    _set(VoicePhase.idle, why: VoiceProblem.releasedEarly);
  }

  void _onMessage(Map<String, dynamic> message) {
    switch (message['type']) {
      case 'ready':
        final max = message['max_ms'];
        if (max is int) maxUtteranceMs = max;
        if (!(_ready?.isCompleted ?? true)) _ready!.complete();
      case 'partial':
        partial = (message['text'] as String?) ?? '';
        if (!_disposed) notifyListeners();
      case 'limit':
        limitReached = true;
        if (phase == VoicePhase.listening) {
          _stopMic();
          _enterFinishing();
        } else if (!_disposed) {
          notifyListeners();
        }
      case 'final':
        transcript = ((message['text'] as String?) ?? '').trim();
        partial = transcript;
        _teardown();
        _set(VoicePhase.done, why: VoiceProblem.none);
      case 'error':
        errorCode = message['code'] as String?;
        messageHi = message['message_hi'] as String?;
        messageEn = message['message_en'] as String?;
        if (!(_ready?.isCompleted ?? true)) _ready!.complete();
        _teardown();
        _set(VoicePhase.error, why: VoiceProblem.server);
    }
  }

  void _onSocketClosed() {
    if (phase == VoicePhase.done || phase == VoicePhase.error || phase == VoicePhase.idle) return;
    if (!(_ready?.isCompleted ?? true)) {
      _ready!.completeError(StateError('closed before ready'));
      return; // press() reports it
    }
    _teardown();
    _set(VoicePhase.error, why: VoiceProblem.connection);
  }

  /// Detaches the microphone from the socket before its first `await`, so a
  /// caller that does not wait still knows no more audio will be sent.
  Future<void> _stopMic() async {
    final sub = _micSub;
    _micSub = null;
    final cancelled = sub?.cancel();
    if (sub != null) await _stopRecorderQuietly();
    await cancelled;
  }

  Future<void> _stopRecorderQuietly() async {
    try {
      await recorder.stop();
    } catch (_) {}
  }

  Future<void> _disposeRecorderQuietly() async {
    try {
      await recorder.dispose();
    } catch (_) {}
  }

  Future<void> _teardown() async {
    _finalTimer?.cancel();
    _finalTimer = null;
    await _stopMic();
    final sub = _socketSub;
    _socketSub = null;
    final socket = _socket;
    _socket = null;
    await sub?.cancel();
    try {
      await socket?.close();
    } catch (_) {}
  }

  Future<void> openSettings() => permissions.openSettings();

  @override
  void dispose() {
    _disposed = true;
    _attempt++;
    _teardown();
    // A recorder still starting is stopped and disposed by press() when its
    // start returns; disposing it under the start would race the platform.
    if (!_recorderStarting) _disposeRecorderQuietly();
    super.dispose();
  }
}
