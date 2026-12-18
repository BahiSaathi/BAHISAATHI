// Hands-free listening (Phase A, D-062): the microphone is armed for a short
// window, nothing leaves the phone until speech starts, the pre-roll is sent
// first, and the end of speech acts as the release.

import 'dart:typed_data';

import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/core/voice/voice_io.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fakes/fake_voice.dart';

Future<void> settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// 100 ms of PCM16 at a given loudness (square wave, RMS = amplitude).
List<int> frame(int amplitude) {
  final data = ByteData(3200);
  for (var i = 0; i < 1600; i++) {
    data.setInt16(i * 2, i.isEven ? amplitude : -amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

Future<void> say(VoiceRig rig, List<int> amplitudes) async {
  for (final a in amplitudes) {
    rig.recorder.speak(frame(a));
    await settle();
  }
}

int sentBytes(VoiceRig rig) => rig.socket.audio.fold(0, (n, c) => n + c.length);

void main() {
  test('while armed nothing is sent: no ticket, no socket', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree();
    expect(rig.controller.phase, VoicePhase.armed);
    expect(rig.controller.handsFree, isTrue);
    expect(rig.recorder.recording, isTrue);

    await say(rig, List.filled(20, 100)); // a quiet shop
    expect(rig.languages, isEmpty, reason: 'no ticket before speech');
    expect(rig.socketsOpened, 0);
    expect(rig.socket.audio, isEmpty);
    rig.controller.dispose();
  });

  test('speech opens the stream, sends the pre-roll first, and silence ends it', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree(languageCode: 'hi-IN');
    await say(rig, [100, 100, 100, 100]); // calibration + a quiet moment
    await say(rig, [3000, 3000]); // speech starts
    expect(rig.controller.phase, VoicePhase.requestingTicket);
    expect(rig.languages, ['hi-IN']);

    await say(rig, [3000]); // said while connecting: held, not lost
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await settle();
    expect(rig.controller.phase, VoicePhase.listening);
    final flushed = sentBytes(rig);
    expect(flushed, greaterThanOrEqualTo(3 * 3200), reason: 'pre-roll and connect-time speech sent');
    expect(flushed, lessThanOrEqualTo(VoiceController.kPreRollBytes + 3200));

    await say(rig, [3000, 3000]);
    expect(sentBytes(rig), flushed + 2 * 3200, reason: 'live audio forwarded');

    await say(rig, List.filled(8, 100)); // 800 ms of silence = the release
    expect(rig.controller.phase, VoicePhase.finishing);
    expect(rig.socket.sent, [
      {'type': 'end'}
    ]);
    expect(rig.recorder.recording, isFalse);

    rig.socket.server({'type': 'final', 'text': 'Ramesh ka balance', 'language': 'hi-IN'});
    await settle();
    expect(rig.controller.phase, VoicePhase.done);
    expect(rig.controller.transcript, 'Ramesh ka balance');
    rig.controller.dispose();
  });

  test('speech that ends while connecting is released as soon as the server is ready', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree();
    await say(rig, [100, 100, 100, 3000, 3000]);
    await say(rig, [3000, ...List.filled(8, 100)]); // "haan" and done, before ready
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await settle();
    expect(rig.controller.phase, VoicePhase.finishing);
    expect(rig.socket.sent, [
      {'type': 'end'}
    ]);
    rig.controller.dispose();
  });

  test('nobody speaks in the window: mic off, back to idle, nothing sent', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree(window: const Duration(milliseconds: 50));
    await say(rig, [100, 100, 100]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await settle();
    expect(rig.controller.phase, VoicePhase.idle);
    expect(rig.controller.armedTimedOut, isTrue);
    expect(rig.recorder.recording, isFalse);
    expect(rig.socketsOpened, 0);
    rig.controller.dispose();
  });

  test('cancel and dispose while armed turn the microphone off', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree();
    await rig.controller.cancel();
    expect(rig.controller.phase, VoicePhase.idle);
    expect(rig.recorder.recording, isFalse);

    await rig.controller.listenHandsFree();
    expect(rig.recorder.recording, isTrue);
    rig.controller.dispose();
    await settle();
    expect(rig.recorder.recording, isFalse);
    expect(rig.recorder.disposed, isTrue);
  });

  test('microphone denied: never armed', () async {
    final rig = VoiceRig(permission: MicPermission.denied);
    await rig.controller.listenHandsFree();
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('a press while armed is refused (the screen cancels first)', () async {
    final rig = VoiceRig();
    await rig.controller.listenHandsFree();
    await rig.controller.press();
    expect(rig.controller.phase, VoicePhase.armed);
    expect(rig.recorder.starts, 1);
    rig.controller.dispose();
  });
}
