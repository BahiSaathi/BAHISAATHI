/// The three things voice needs from the device — microphone permission, a
/// PCM16 microphone stream, and a WebSocket — behind small interfaces, so the
/// [VoiceController] can be tested with fakes (rule 10: the fakes live in
/// `test/`, never here).
///
/// Audio is only ever held in memory on its way to the socket. Nothing here
/// writes it to a file: `record`'s stream mode is used, never its file mode.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:record/record.dart';
import 'package:web_socket_channel/io.dart';

// Speaking, playing and sharing: Android's own APIs on the phone, the browser's on web.
export 'platform_voice_io.dart' if (dart.library.js_interop) 'platform_voice_web.dart';

enum MicPermission { granted, denied, permanentlyDenied }

abstract interface class MicPermissionService {
  /// Asks for the microphone if it has not been granted. Never throws.
  Future<MicPermission> request();

  /// Opens this app's system settings page, where a permanently denied
  /// permission can be turned back on.
  Future<void> openSettings();
}

abstract interface class VoiceRecorder {
  /// Starts the microphone: 16 kHz, mono, 16-bit little-endian PCM chunks.
  Future<Stream<Uint8List>> start();

  Future<void> stop();

  Future<void> dispose();
}

abstract interface class VoiceSocket {
  /// Text frames from the server, as decoded JSON objects. Done when closed.
  Stream<Map<String, dynamic>> get messages;

  void sendAudio(Uint8List pcm16);

  void sendJson(Map<String, dynamic> message);

  Future<void> close();
}

/// After a refused request: did Android merely say no, or will it never ask
/// again (only the settings page can grant it)?
///
/// Android shows a rationale (`true`) once it has been refused and will still
/// ask. `false` after a refusal means "permanently denied" — but `false` is also
/// what a never-asked permission says, and what a dismissed dialog leaves
/// behind. So it counts as permanent only when there is evidence the dialog
/// was really answered before: the rationale was `true` before this request,
/// or this session has already seen a refusal (review L-8). An unknown answer
/// (no platform channel) is never "permanent".
MicPermission classifyMicRefusal({
  required bool? rationaleBefore,
  required bool? rationaleAfter,
  required bool refusedBefore,
}) {
  if (rationaleAfter == false && (rationaleBefore == true || refusedBefore)) {
    return MicPermission.permanentlyDenied;
  }
  return MicPermission.denied;
}

typedef VoiceSocketConnector = Future<VoiceSocket> Function(Uri uri, Map<String, String> headers);

// ----------------------------------------------------------- real devices

/// The phone's microphone through the `record` package, plus the Android
/// "permanently denied" check through a tiny platform channel in
/// `MainActivity.kt` (`record` reports only granted / not granted).
class DeviceMicrophone implements VoiceRecorder, MicPermissionService {
  DeviceMicrophone({AudioRecorder? recorder}) : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;
  static const _channel = MethodChannel('bahisaathi/mic_permission');

  /// A refusal already seen in this app session.
  bool _refusedBefore = false;

  @override
  Future<MicPermission> request() async {
    final rationaleBefore = await _rationale();
    try {
      if (await _recorder.hasPermission(request: true)) return MicPermission.granted;
    } catch (_) {
      return MicPermission.denied;
    }
    final result = classifyMicRefusal(
      rationaleBefore: rationaleBefore,
      rationaleAfter: await _rationale(),
      refusedBefore: _refusedBefore,
    );
    _refusedBefore = true;
    return result;
  }

  Future<bool?> _rationale() async {
    try {
      return await _channel.invokeMethod<bool>('shouldShowRationale');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> openSettings() async {
    try {
      await _channel.invokeMethod<bool>('openAppSettings');
    } on MissingPluginException {
      // Not on Android: nothing to open.
    } on PlatformException {
      // Nothing more the app can do; the screen still explains the steps.
    }
  }

  /// The phone's own echo cancellation, noise suppression and gain, and the
  /// voice-call microphone path on Android, so BahiSaathi's reply and the shop's
  /// background noise are kept out of what is heard (hands-free, D-062).
  @override
  Future<Stream<Uint8List>> start() => _recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
        autoGain: true,
        androidConfig: AndroidRecordConfig(audioSource: AndroidAudioSource.voiceCommunication),
      ));

  @override
  Future<void> stop() async {
    await _recorder.stop();
  }

  @override
  Future<void> dispose() => _recorder.dispose();
}

/// The real WebSocket, with the bearer token in the handshake headers.
Future<VoiceSocket> connectVoiceSocket(Uri uri, Map<String, String> headers) async {
  final channel = IOWebSocketChannel.connect(uri, headers: headers, connectTimeout: const Duration(seconds: 10));
  await channel.ready;
  return _ChannelVoiceSocket(channel);
}

class _ChannelVoiceSocket implements VoiceSocket {
  _ChannelVoiceSocket(this._channel);

  final IOWebSocketChannel _channel;

  @override
  Stream<Map<String, dynamic>> get messages => _channel.stream
      .where((frame) => frame is String)
      .map((frame) => jsonDecode(frame as String))
      .where((decoded) => decoded is Map<String, dynamic>)
      .cast<Map<String, dynamic>>();

  @override
  void sendAudio(Uint8List pcm16) => _channel.sink.add(pcm16);

  @override
  void sendJson(Map<String, dynamic> message) => _channel.sink.add(jsonEncode(message));

  @override
  Future<void> close() async {
    await _channel.sink.close();
  }
}

