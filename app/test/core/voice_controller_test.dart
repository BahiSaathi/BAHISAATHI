// The push-to-talk state machine (Voice V1, D-057), with a fake microphone,
// permission dialog and socket. V1 only hears: nothing here may parse, save
// or act on a transcript.

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/core/voice/voice_io.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fakes/fake_voice.dart';

Future<void> settle() => Future<void>.delayed(Duration.zero);

/// Press, let the server say ready, and wait until listening.
Future<void> startListening(VoiceRig rig, {String languageCode = 'hi-IN'}) async {
  final pressing = rig.controller.press(languageCode: languageCode);
  await settle();
  await settle();
  rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
  await pressing;
  expect(rig.controller.phase, VoicePhase.listening);
}

void main() {
  test('idle -> requesting ticket -> listening -> finishing -> done', () async {
    final rig = VoiceRig();
    final phases = <VoicePhase>[];
    rig.controller.addListener(() {
      if (phases.isEmpty || phases.last != rig.controller.phase) phases.add(rig.controller.phase);
    });

    await startListening(rig, languageCode: 'en-IN');
    expect(rig.languages, ['en-IN']);
    expect(rig.recorder.starts, 1);

    rig.recorder.speak([1, 0, 2, 0]);
    await settle();
    expect(rig.socket.audio.single, [1, 0, 2, 0], reason: 'audio goes straight to the socket');

    rig.socket.server({'type': 'partial', 'text': 'Ramesh ko'});
    await settle();
    expect(rig.controller.partial, 'Ramesh ko');

    await rig.controller.release();
    expect(rig.controller.phase, VoicePhase.finishing);
    expect(rig.recorder.recording, isFalse);
    expect(rig.socket.sent, [
      {'type': 'end'}
    ]);

    rig.socket.server({'type': 'final', 'text': 'Ramesh ko paanch sau', 'language': 'hi-IN'});
    await settle();
    expect(rig.controller.phase, VoicePhase.done);
    expect(rig.controller.transcript, 'Ramesh ko paanch sau');
    expect(rig.socket.closed, isTrue);
    expect(phases, [
      VoicePhase.requestingPermission,
      VoicePhase.requestingTicket,
      VoicePhase.listening,
      VoicePhase.finishing,
      VoicePhase.done,
    ]);
    // A transcript triggers nothing: no second ticket, no second socket.
    expect(rig.languages.length, 1);
    expect(rig.socketsOpened, 1);
    rig.controller.dispose();
  });

  test('microphone denied: no ticket is requested', () async {
    final rig = VoiceRig(permission: MicPermission.denied);
    await rig.controller.press();
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.controller.problem, VoiceProblem.micDenied);
    expect(rig.languages, isEmpty);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('microphone permanently denied: points to settings', () async {
    final rig = VoiceRig(permission: MicPermission.permanentlyDenied);
    await rig.controller.press();
    expect(rig.controller.problem, VoiceProblem.micPermanentlyDenied);
    await rig.controller.openSettings();
    expect(rig.permissions.settingsOpened, 1);
    expect(rig.languages, isEmpty);
    rig.controller.dispose();
  });

  test("the server's refusal is shown in its own words", () async {
    final rig = VoiceRig(
      ticketError: const ApiException(
        statusCode: 429,
        code: 'VOICE_DAILY_LIMIT',
        messageEn: "Today's voice limit for this shop is used up.",
        messageHi: 'इस दुकान की आज की आवाज़ सीमा पूरी हो गई।',
        details: {},
      ),
    );
    await rig.controller.press();
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.controller.problem, VoiceProblem.server);
    expect(rig.controller.errorCode, 'VOICE_DAILY_LIMIT');
    expect(rig.controller.messageHi, contains('सीमा'));
    expect(rig.socketsOpened, 0);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('an error frame while listening stops the microphone', () async {
    final rig = VoiceRig();
    await startListening(rig);
    rig.socket.server({
      'type': 'error',
      'code': 'VOICE_STT_UNAVAILABLE',
      'message_en': 'Speech recognition is not available right now.',
      'message_hi': 'आवाज़ पहचान अभी उपलब्ध नहीं है।',
    });
    await settle();
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.controller.errorCode, 'VOICE_STT_UNAVAILABLE');
    expect(rig.recorder.recording, isFalse);
    expect(rig.socket.closed, isTrue);
    rig.controller.dispose();
  });

  test('a refusal before ready (for example a used ticket) is an error, not listening', () async {
    final rig = VoiceRig();
    final pressing = rig.controller.press();
    await settle();
    await settle();
    rig.socket.server({'type': 'error', 'code': 'VOICE_TICKET_INVALID', 'message_hi': 'दोबारा कोशिश करें।'});
    await pressing;
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('a dropped connection while listening is a connection error', () async {
    final rig = VoiceRig();
    await startListening(rig);
    await rig.socket.drop();
    await settle();
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.controller.problem, VoiceProblem.connection);
    expect(rig.recorder.recording, isFalse);
    rig.controller.dispose();
  });

  test('the server cap stops the microphone and still gives the final', () async {
    final rig = VoiceRig();
    await startListening(rig);
    rig.socket.server({'type': 'limit', 'reason': 'utterance_cap'});
    await settle();
    expect(rig.controller.phase, VoicePhase.finishing);
    expect(rig.controller.limitReached, isTrue);
    expect(rig.recorder.recording, isFalse);
    rig.socket.server({'type': 'final', 'text': 'bahut lamba vakya'});
    await settle();
    expect(rig.controller.phase, VoicePhase.done);
    expect(rig.controller.transcript, 'bahut lamba vakya');
    rig.controller.dispose();
  });

  test('releasing before the stream is ready goes back to idle, mic never on', () async {
    final rig = VoiceRig();
    final pressing = rig.controller.press();
    await settle();
    await rig.controller.release(); // still requesting the ticket
    await settle();
    rig.socket.server({'type': 'ready', 'max_ms': 60000});
    await pressing;
    expect(rig.controller.phase, VoicePhase.idle);
    expect(rig.controller.problem, VoiceProblem.releasedEarly);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('no final in time is an error, never a made-up transcript', () async {
    final rig = VoiceRig();
    await startListening(rig);
    await rig.controller.release();
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(rig.controller.phase, VoicePhase.error);
    expect(rig.controller.transcript, isEmpty);
    rig.controller.dispose();
  });

  test('cancel sends cancel and closes, nothing is kept', () async {
    final rig = VoiceRig();
    await startListening(rig);
    rig.socket.server({'type': 'partial', 'text': 'Ram'});
    await settle();
    await rig.controller.cancel();
    expect(rig.controller.phase, VoicePhase.idle);
    expect(rig.controller.partial, isEmpty);
    expect(rig.socket.sent.last, {'type': 'cancel'});
    expect(rig.socket.closed, isTrue);
    expect(rig.recorder.recording, isFalse);
    rig.controller.dispose();
    expect(rig.recorder.disposed, isTrue);
  });
}
