// Tap-to-talk with pause and stop (D-071): the texts of the stretches are joined,
// a pause really turns the microphone off, and discarding sends nothing.

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/voice/tap_recording.dart';
import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/core/voice/voice_io.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fakes/fake_voice.dart';

Future<void> _settle() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Like [VoiceRig], but every stretch gets its own socket, as on a phone.
class _Rig {
  _Rig({this.permission = MicPermission.granted}) {
    controller = VoiceController(
      requestTicket: (_) async {
        if (ticketError != null) throw ticketError!;
        return kTestTicket;
      },
      openSocket: (_) async {
        sockets.add(FakeSocket());
        return sockets.last;
      },
      recorder: recorder,
      permissions: FakePermissions(permission),
    );
    tap = TapRecording(controller, onText: texts.add, web: false);
  }

  final MicPermission permission;
  Object? ticketError;
  final recorder = FakeRecorder();
  final sockets = <FakeSocket>[];
  final texts = <String>[];
  late final VoiceController controller;
  late final TapRecording tap;

  Future<void> ready() async {
    await _settle();
    sockets.last.server({'type': 'ready', 'stream_id': 's', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await _settle();
  }

  Future<void> finalText(String text) async {
    sockets.last.server({'type': 'final', 'text': text, 'language': 'hi-IN'});
    await _settle();
  }
}

void main() {
  test('one tap records until stop; nothing is held', () async {
    final rig = _Rig();
    rig.tap.start();
    await rig.ready();
    expect(rig.tap.phase, TapPhase.recording);
    expect(rig.recorder.recording, isTrue);
    rig.sockets.last.server({'type': 'partial', 'text': 'Ramesh ko'});
    await _settle();
    expect(rig.tap.text, 'Ramesh ko');

    rig.tap.stop();
    await _settle();
    expect(rig.recorder.recording, isFalse);
    expect(rig.texts, isEmpty, reason: 'the last words are still being written');
    await rig.finalText('Ramesh ko 500 udhaar');
    expect(rig.texts, ['Ramesh ko 500 udhaar']);
    expect(rig.tap.phase, TapPhase.idle);
  });

  test('pause turns the mic off and sends no audio; resume joins the words', () async {
    final rig = _Rig();
    rig.tap.start();
    await rig.ready();
    rig.tap.pause();
    await rig.finalText('Ramesh ko');
    expect(rig.tap.phase, TapPhase.paused);
    expect(rig.recorder.recording, isFalse);
    expect(rig.sockets.single.closed, isTrue, reason: 'no paid stream stays open');
    final sent = rig.sockets.single.audio.length;
    rig.recorder.speak(List.filled(3200, 1));
    await _settle();
    expect(rig.sockets.single.audio, hasLength(sent));
    expect(rig.texts, isEmpty);

    rig.tap.resume();
    await rig.ready();
    expect(rig.recorder.recording, isTrue);
    rig.tap.stop();
    await rig.finalText('500 udhaar');
    expect(rig.texts, ['Ramesh ko 500 udhaar']);
  });

  test('stop while paused sends what was said', () async {
    final rig = _Rig();
    rig.tap.start();
    await rig.ready();
    rig.tap.pause();
    await rig.finalText('Suresh se 500 mile');
    rig.tap.stop();
    expect(rig.texts, ['Suresh se 500 mile']);
  });

  test('discard sends nothing, whenever it is pressed', () async {
    for (final paused in [false, true]) {
      final rig = _Rig();
      rig.tap.start();
      await rig.ready();
      if (paused) {
        rig.tap.pause();
        await rig.finalText('galat baat');
      }
      await rig.tap.cancel();
      await _settle();
      expect(rig.tap.phase, TapPhase.idle);
      expect(rig.recorder.recording, isFalse);
      expect(rig.texts, isEmpty);
    }
  });

  test('stop before the mic has opened: nothing recorded, and it says so', () async {
    final rig = _Rig();
    rig.tap.start();
    rig.tap.stop();
    await _settle();
    expect(rig.recorder.recording, isFalse);
    expect(rig.tap.phase, TapPhase.idle);
    expect(rig.tap.notice, startsWith('Kuch suna nahi'));
    expect(rig.texts, isEmpty);
  });

  test('the 60 s cap pauses and keeps the words', () async {
    final rig = _Rig();
    rig.tap.start();
    await rig.ready();
    rig.sockets.last.server({'type': 'limit', 'reason': 'utterance_cap'});
    await _settle();
    await rig.finalText('lambi baat');
    expect(rig.tap.phase, TapPhase.paused);
    expect(rig.tap.notice, contains('▶'));
    expect(rig.tap.text, 'lambi baat');
    expect(rig.texts, isEmpty, reason: 'only the user sends');
  });

  test('a failure after a pause keeps the earlier words', () async {
    final rig = _Rig();
    rig.tap.start();
    await rig.ready();
    rig.tap.pause();
    await rig.finalText('Ramesh ko');
    rig.ticketError = Exception('offline');
    rig.tap.resume();
    await _settle();
    expect(rig.tap.phase, TapPhase.paused);
    expect(rig.tap.notice, isNotNull);
    expect(rig.tap.text, 'Ramesh ko');
  });

  test("no permission, and the server's refusal, are said in words", () async {
    final denied = _Rig(permission: MicPermission.denied);
    await denied.tap.start();
    expect(denied.tap.phase, TapPhase.idle);
    expect(denied.tap.notice, contains('anumati'));

    final refused = _Rig()
      ..ticketError = const ApiException(
          statusCode: 429, code: 'X', messageEn: 'limit', messageHi: 'Aaj ki seema poori', details: {});
    await refused.tap.start();
    expect(refused.tap.notice, 'Aaj ki seema poori');
  });
}
