// Review HIGH-2: the microphone is on only while the button is held. These
// are the reviewer's probes (A–D, plus dispose during start), turned into
// regression tests. And L-8: "permanently denied" only with evidence.

import 'dart:async';
import 'dart:typed_data';

import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/core/voice/voice_io.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fakes/fake_voice.dart';

Future<void> settle() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// A recorder whose start() waits for [gate]: the platform is slow to open the mic.
class SlowRecorder extends FakeRecorder {
  final gate = Completer<void>();
  bool startEntered = false;

  @override
  Future<Stream<Uint8List>> start() async {
    startEntered = true;
    await gate.future;
    return super.start();
  }
}

/// A permission dialog that stays open until [gate] completes.
class SlowPermissions extends FakePermissions {
  final gate = Completer<void>();

  @override
  Future<MicPermission> request() async {
    requests++;
    await gate.future;
    return answer;
  }
}

VoiceController controllerWith({
  required VoiceRecorder recorder,
  required MicPermissionService permissions,
  required FakeSocket socket,
  List<String>? tickets,
}) =>
    VoiceController(
      requestTicket: (lang) async {
        tickets?.add(lang);
        return kTestTicket;
      },
      openSocket: (_) async => socket,
      recorder: recorder,
      permissions: permissions,
    );

const _ready = {'type': 'ready', 'stream_id': 's', 'max_ms': 60000, 'sample_rate_hz': 16000};

void main() {
  test('A: "ask again" only asks for the permission; it never records', () async {
    final rig = VoiceRig(permission: MicPermission.denied);
    await rig.controller.press();
    expect(rig.controller.problem, VoiceProblem.micDenied);

    rig.permissions.answer = MicPermission.granted;
    await rig.controller.requestPermissionAgain();
    await settle();
    expect(rig.permissions.requests, 2);
    expect(rig.controller.phase, VoicePhase.idle);
    expect(rig.languages, isEmpty, reason: 'no ticket');
    expect(rig.socketsOpened, 0);
    expect(rig.recorder.starts, 0, reason: 'the microphone never came on');
    rig.controller.dispose();
  });

  test('A: "ask again" refused again stays an error, still no recording', () async {
    final rig = VoiceRig(permission: MicPermission.denied);
    await rig.controller.press();
    rig.permissions.answer = MicPermission.permanentlyDenied;
    await rig.controller.requestPermissionAgain();
    expect(rig.controller.problem, VoiceProblem.micPermanentlyDenied);
    expect(rig.recorder.starts, 0);
    rig.controller.dispose();
  });

  test('B: a release during the permission dialog is honoured', () async {
    final perms = SlowPermissions();
    final rec = FakeRecorder();
    final socket = FakeSocket();
    final tickets = <String>[];
    final c = controllerWith(recorder: rec, permissions: perms, socket: socket, tickets: tickets);
    final pressing = c.press();
    await settle();
    expect(c.phase, VoicePhase.requestingPermission);
    await c.release(); // the system dialog took the pointer away
    perms.gate.complete();
    await pressing;
    await settle();
    socket.server(_ready);
    await settle();
    expect(c.phase, VoicePhase.idle);
    expect(c.problem, VoiceProblem.releasedEarly);
    expect(tickets, isEmpty);
    expect(rec.starts, 0);
    c.dispose();
  });

  test('C: cancel while the recorder is starting leaves the mic off', () async {
    final rec = SlowRecorder();
    final socket = FakeSocket();
    final c = controllerWith(recorder: rec, permissions: FakePermissions(), socket: socket);
    final pressing = c.press();
    await settle();
    socket.server(_ready);
    await settle();
    expect(rec.startEntered, isTrue);
    await c.cancel();
    rec.gate.complete();
    await pressing;
    await settle();
    expect(c.phase, VoicePhase.idle);
    expect(rec.recording, isFalse);
    expect(rec.stops, greaterThanOrEqualTo(1));
    expect(socket.audio, isEmpty);
    c.dispose();
  });

  test('D: a server error while the recorder is starting is not overwritten by listening', () async {
    final rec = SlowRecorder();
    final socket = FakeSocket();
    final c = controllerWith(recorder: rec, permissions: FakePermissions(), socket: socket);
    final pressing = c.press();
    await settle();
    socket.server(_ready);
    await settle();
    socket.server({'type': 'error', 'code': 'VOICE_STT_UNAVAILABLE', 'message_hi': 'x', 'message_en': 'x'});
    await settle();
    rec.gate.complete();
    await pressing;
    await settle();
    expect(c.phase, VoicePhase.error);
    expect(c.errorCode, 'VOICE_STT_UNAVAILABLE');
    expect(rec.recording, isFalse);
    expect(socket.closed, isTrue);
    c.dispose();
  });

  test('dispose while the recorder is starting: the mic is stopped and disposed', () async {
    final rec = SlowRecorder();
    final socket = FakeSocket();
    final c = controllerWith(recorder: rec, permissions: FakePermissions(), socket: socket);
    final pressing = c.press();
    await settle();
    socket.server(_ready);
    await settle();
    c.dispose(); // the screen went away
    expect(rec.disposed, isFalse, reason: 'not disposed under a start in flight');
    rec.gate.complete();
    await pressing;
    await settle();
    expect(rec.recording, isFalse);
    expect(rec.disposed, isTrue);
  });

  test('audio is sent in frames of at most 100 ms', () async {
    final rig = VoiceRig();
    final pressing = rig.controller.press();
    await settle();
    rig.socket.server(_ready);
    await pressing;
    rig.recorder.speak(List<int>.filled(8000, 1)); // 250 ms in one platform chunk
    await settle();
    expect(rig.socket.audio.map((f) => f.length), [3200, 3200, 1600]);
    rig.controller.dispose();
  });

  group('L-8: permanently denied needs evidence', () {
    test('a dismissed first dialog is only "denied"', () {
      expect(
        classifyMicRefusal(rationaleBefore: false, rationaleAfter: false, refusedBefore: false),
        MicPermission.denied,
      );
    });
    test('a first refusal (Android will ask again) is "denied"', () {
      expect(
        classifyMicRefusal(rationaleBefore: false, rationaleAfter: true, refusedBefore: false),
        MicPermission.denied,
      );
    });
    test('refused after a rationale was showing: "permanently denied"', () {
      expect(
        classifyMicRefusal(rationaleBefore: true, rationaleAfter: false, refusedBefore: false),
        MicPermission.permanentlyDenied,
      );
    });
    test('no rationale after an earlier refusal this session: "permanently denied"', () {
      expect(
        classifyMicRefusal(rationaleBefore: false, rationaleAfter: false, refusedBefore: true),
        MicPermission.permanentlyDenied,
      );
    });
    test('no platform answer is never "permanently denied"', () {
      expect(
        classifyMicRefusal(rationaleBefore: null, rationaleAfter: null, refusedBefore: true),
        MicPermission.denied,
      );
    });
  });
}
