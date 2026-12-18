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
/// Hands-free (Phase A, D-062): [listenHandsFree] arms the microphone for a
/// short window after a reply. While *armed* the audio stays on the phone —
/// only the [EndpointDetector] measures it, and the last second is kept in
/// memory as pre-roll. When speech starts, the same ticket → socket path as a
/// press opens, the pre-roll is sent first, and the end of speech acts as the
/// release. No speech in the window: the mic turns off and nothing was sent.
///
///     idle ─listenHandsFree─► requestingPermission ─► armed ─speech─► requestingTicket ─ready─► listening ─silence─► finishing ─final─► done
///                                                       └── window passes ──► idle (nothing sent)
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
import 'endpoint_detector.dart';
import 'voice_io.dart';

enum VoicePhase { idle, requestingPermission, armed, requestingTicket, listening, finishing, done, error }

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
    EndpointDetector? detector,
  }) : detector = detector ?? EndpointDetector();

  /// Hears when speech starts and ends in hands-free listening.
  final EndpointDetector detector;

  /// Pre-roll kept while armed: the last second, so the first word is not lost
  /// while the stream opens. Memory only, cleared on every teardown.
  static const int kPreRollBytes = 32000;

  /// While the stream is opening, speech keeps arriving; it is held (up to
  /// 10 s) and sent the moment the server is ready.
  static const int kConnectBufferBytes = 320000;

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

  /// True for a hands-free utterance (no button involved).
  bool handsFree = false;

  /// The last hands-free window ended with nobody speaking (the screen shows
  /// "so gaya"). Nothing was sent.
  bool armedTimedOut = false;

  /// The per-recording cap: 60 s (owner decision), or less when the shop's
  /// daily voice time is nearly used up. Taken from the ticket and `ready`.
  int maxUtteranceMs = 60000;
  DateTime? listeningSince;

  VoiceSocket? _socket;
  StreamSubscription<Map<String, dynamic>>? _socketSub;
  StreamSubscription<Uint8List>? _micSub;
  Completer<void>? _ready;
  Timer? _finalTimer;
  Timer? _armTimer;
  final List<Uint8List> _held = [];
  int _heldBytes = 0;
  bool _speechEndedEarly = false;
  bool _releaseRequested = false;
  bool _disposed = false;
  bool _recorderStarting = false;
  int _attempt = 0;

  bool get busy =>
      phase == VoicePhase.requestingPermission ||
      phase == VoicePhase.armed ||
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
    handsFree = false;
    armedTimedOut = false;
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

  /// Hands-free listening for one utterance (Phase A). Arms the microphone for
  /// [window]; nothing leaves the phone unless speech starts in it.
  Future<void> listenHandsFree({
    String languageCode = 'hi-IN',
    Duration window = const Duration(seconds: 8),
  }) async {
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
    _speechEndedEarly = false;
    handsFree = true;
    armedTimedOut = false;
    problem = VoiceProblem.none;
    _clearHeld();
    detector.reset();

    _set(VoicePhase.requestingPermission);
    final permission = await permissions.request();
    if (!_current(attempt, VoicePhase.requestingPermission)) return;
    if (permission != MicPermission.granted) {
      _set(VoicePhase.error, why: _problemFor(permission));
      return;
    }

    _recorderStarting = true;
    final Stream<Uint8List> audio;
    try {
      audio = await recorder.start();
    } catch (_) {
      _recorderStarting = false;
      if (attempt != _attempt || _disposed) return;
      _set(VoicePhase.error, why: VoiceProblem.connection);
      return;
    }
    _recorderStarting = false;
    if (!_current(attempt, VoicePhase.requestingPermission)) {
      await _stopRecorderQuietly();
      if (_disposed) await _disposeRecorderQuietly();
      return;
    }
    _micSub = audio.listen((chunk) => _onHandsFreeAudio(attempt, languageCode, chunk));
    _armTimer = Timer(window, () {
      if (!_current(attempt, VoicePhase.armed)) return;
      armedTimedOut = true;
      _clearHeld();
      _stopMic();
      _set(VoicePhase.idle, why: VoiceProblem.none);
    });
    _set(VoicePhase.armed);
  }

  void _onHandsFreeAudio(int attempt, String languageCode, Uint8List chunk) {
    if (attempt != _attempt || _disposed) return;
    final events = detector.add(chunk);
    switch (phase) {
      case VoicePhase.armed:
        _hold(chunk, kPreRollBytes, dropOldest: true);
        if (events.contains(EndpointEvent.speechStart)) {
          _armTimer?.cancel();
          _armTimer = null;
          _connectHandsFree(attempt, languageCode);
        }
      case VoicePhase.requestingTicket:
        _hold(chunk, kConnectBufferBytes, dropOldest: false);
        if (events.contains(EndpointEvent.speechEnd)) _speechEndedEarly = true;
      case VoicePhase.listening:
        _forward(chunk);
        if (events.contains(EndpointEvent.speechEnd)) release();
      default:
        break;
    }
  }

  Future<void> _connectHandsFree(int attempt, String languageCode) async {
    _set(VoicePhase.requestingTicket);
    try {
      final ticket = await requestTicket(languageCode);
      if (!_current(attempt, VoicePhase.requestingTicket)) return;
      maxUtteranceMs = ticket.maxUtteranceMs;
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
      // The words said while connecting go first, in order.
      for (final chunk in _held) {
        _forward(chunk);
      }
      _clearHeld();
      listeningSince = DateTime.now();
      _set(VoicePhase.listening);
      if (_speechEndedEarly) await release();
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

  void _hold(Uint8List chunk, int maxBytes, {required bool dropOldest}) {
    if (!dropOldest && _heldBytes + chunk.length > maxBytes) return;
    _held.add(Uint8List.fromList(chunk));
    _heldBytes += chunk.length;
    while (dropOldest && _heldBytes > maxBytes && _held.length > 1) {
      _heldBytes -= _held.removeAt(0).length;
    }
  }

  void _clearHeld() {
    _held.clear();
    _heldBytes = 0;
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
    _armTimer?.cancel();
    _armTimer = null;
    _clearHeld();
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
