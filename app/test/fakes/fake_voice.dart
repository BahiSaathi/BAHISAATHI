import 'dart:async';
import 'dart:typed_data';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/core/voice/voice_io.dart';

/// Test doubles for voice (CLAUDE.md rule 10: confined to `test/`). They
/// stand in for the microphone, the permission dialog and the WebSocket,
/// none of which exist under `flutter test`.

class FakeRecorder implements VoiceRecorder {
  StreamController<Uint8List>? _mic;
  int starts = 0;
  int stops = 0;
  bool disposed = false;

  bool get recording => _mic != null;

  /// Simulates the microphone producing one chunk of PCM16.
  void speak(List<int> bytes) => _mic?.add(Uint8List.fromList(bytes));

  @override
  Future<Stream<Uint8List>> start() async {
    starts++;
    _mic = StreamController<Uint8List>();
    return _mic!.stream;
  }

  @override
  Future<void> stop() async {
    stops++;
    final mic = _mic;
    _mic = null;
    // Not awaited: a stream nobody listened to never delivers its done event.
    unawaited(mic?.close());
  }

  @override
  Future<void> dispose() async => disposed = true;
}

class FakePermissions implements MicPermissionService {
  FakePermissions([this.answer = MicPermission.granted]);

  MicPermission answer;
  int requests = 0;
  int settingsOpened = 0;

  @override
  Future<MicPermission> request() async {
    requests++;
    return answer;
  }

  @override
  Future<void> openSettings() async => settingsOpened++;
}

class FakeSocket implements VoiceSocket {
  final _incoming = StreamController<Map<String, dynamic>>();
  final List<Uint8List> audio = [];
  final List<Map<String, dynamic>> sent = [];
  bool closed = false;

  /// A frame from the server.
  void server(Map<String, dynamic> frame) => _incoming.add(frame);

  /// The server (or the network) closes the connection.
  Future<void> drop() => _incoming.close();

  @override
  Stream<Map<String, dynamic>> get messages => _incoming.stream;

  @override
  void sendAudio(Uint8List pcm16) => audio.add(pcm16);

  @override
  void sendJson(Map<String, dynamic> message) => sent.add(message);

  @override
  Future<void> close() async => closed = true;
}

const kTestTicket = VoiceTicket(
  ticket: 't.k.n',
  expiresInS: 60,
  maxUtteranceMs: 60000,
  sampleRateHz: 16000,
  streamPath: '/v1/voice/stream',
);

/// A controller wired to fakes, plus handles on each fake.
class VoiceRig {
  VoiceRig({MicPermission permission = MicPermission.granted, Object? ticketError})
      : permissions = FakePermissions(permission) {
    controller = VoiceController(
      requestTicket: (languageCode) async {
        languages.add(languageCode);
        if (ticketError != null) throw ticketError;
        return kTestTicket;
      },
      openSocket: (ticket) async {
        socketsOpened++;
        return socket;
      },
      recorder: recorder,
      permissions: permissions,
      finalTimeout: const Duration(seconds: 2),
    );
  }

  final recorder = FakeRecorder();
  final FakePermissions permissions;
  final socket = FakeSocket();
  final List<String> languages = [];
  int socketsOpened = 0;
  late final VoiceController controller;
}
