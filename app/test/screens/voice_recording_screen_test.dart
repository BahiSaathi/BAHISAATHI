// The push-to-talk screen (Voice V1, D-057) with a fake microphone and a fake
// socket. What matters: the live transcript is shown, nothing is done with it
// except offer manual entry (with an honest note), and Type always works.

import 'package:bahisaathi/core/voice/voice_io.dart';
import 'package:bahisaathi/screens/voice_recording_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_voice.dart';

class Calls {
  int cancel = 0, manual = 0, type = 0, demo = 0;
}

Widget _screen(VoiceRig rig, Calls calls) => MaterialApp(
      home: VoiceRecordingScreen(
        controller: rig.controller,
        onCancel: () => calls.cancel++,
        onManualEntry: () => calls.manual++,
        onType: () => calls.type++,
        onWatchDemo: () => calls.demo++,
      ),
    );

Future<TestGesture> _holdMic(WidgetTester tester, VoiceRig rig) async {
  final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('voice-mic'))));
  await tester.pump();
  await tester.pump();
  rig.socket.server({'type': 'ready', 'stream_id': 's', 'max_ms': 60000, 'sample_rate_hz': 16000});
  await tester.pump();
  await tester.pump();
  return gesture;
}

String _status(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('voice-status'))).data!;

void main() {
  testWidgets('hold, speak, release: live partial, then the final, then only manual entry', (tester) async {
    final rig = VoiceRig();
    final calls = Calls();
    await tester.pumpWidget(_screen(rig, calls));
    expect(_status(tester), 'Mic dabaye rakhein');

    final gesture = await _holdMic(tester, rig);
    expect(_status(tester), 'Sun rahe hain');
    expect(find.textContaining('/ 1:00'), findsOneWidget, reason: 'the 60 s cap is shown');
    expect(rig.recorder.recording, isTrue);

    rig.socket.server({'type': 'partial', 'text': 'Ramesh ko'});
    await tester.pump();
    expect(find.text('Ramesh ko'), findsOneWidget);

    await gesture.up();
    await tester.pump();
    expect(_status(tester), 'Likh rahe hain…');
    expect(rig.socket.sent, [
      {'type': 'end'}
    ]);

    rig.socket.server({'type': 'final', 'text': 'Ramesh ko paanch sau udhaar'});
    await tester.pump();
    expect(_status(tester), 'Yeh suna gaya');
    expect(find.text('Ramesh ko paanch sau udhaar'), findsOneWidget);
    expect(find.text(kVoiceV1Note), findsOneWidget, reason: 'V1 must say it did not understand or save');
    expect(calls.manual, 0, reason: 'a transcript must not navigate or act by itself');

    await tester.ensureVisible(find.text('Khud bharein'));
    await tester.pump();
    await tester.tap(find.text('Khud bharein'));
    await tester.pump();
    expect(calls.manual, 1);
    expect(calls.cancel + calls.type + calls.demo, 0);
    // Nothing else was asked of the server.
    expect(rig.languages.length, 1);
    expect(rig.socketsOpened, 1);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Type is the fallback at any moment, including while listening', (tester) async {
    final rig = VoiceRig();
    final calls = Calls();
    await tester.pumpWidget(_screen(rig, calls));
    await tester.tap(find.text('Type'));
    expect(calls.type, 1);

    final gesture = await _holdMic(tester, rig);
    expect(_status(tester), 'Sun rahe hain');
    await tester.tap(find.text('Type'));
    expect(calls.type, 2);
    await gesture.up();
    await tester.pumpWidget(const SizedBox());
    expect(rig.recorder.recording, isFalse, reason: 'leaving the screen turns the microphone off');
  });

  testWidgets('microphone denied asks again; permanently denied opens settings', (tester) async {
    final rig = VoiceRig(permission: MicPermission.denied);
    await tester.pumpWidget(_screen(rig, Calls()));
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('voice-mic'))));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(find.textContaining('mic ki anumati chahiye'), findsOneWidget);
    expect(find.text('Phir se anumati maangein'), findsOneWidget);
    expect(rig.languages, isEmpty);

    rig.permissions.answer = MicPermission.permanentlyDenied;
    await tester.tap(find.text('Phir se anumati maangein'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('anumati band hai'), findsOneWidget);
    await tester.tap(find.text('Settings kholein'));
    await tester.pump();
    expect(rig.permissions.settingsOpened, 1);
    expect(rig.languages, isEmpty, reason: 'no ticket without the microphone');
    expect(rig.recorder.starts, 0, reason: 'asking again never records (review HIGH-2 A)');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("the server's refusal is shown in Hindi", (tester) async {
    final rig = VoiceRig();
    await tester.pumpWidget(_screen(rig, Calls()));
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('voice-mic'))));
    await tester.pump();
    await tester.pump();
    rig.socket.server({
      'type': 'error',
      'code': 'VOICE_RATE_LIMITED',
      'message_en': 'Too many voice requests just now. Please wait a moment.',
      'message_hi': 'अभी बहुत बार आवाज़ इस्तेमाल हुई है। थोड़ी देर रुकें।',
    });
    await tester.pump();
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(_status(tester), 'Ruk gaya');
    expect(find.text('अभी बहुत बार आवाज़ इस्तेमाल हुई है। थोड़ी देर रुकें।'), findsOneWidget);
    expect(rig.recorder.starts, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the cap notice shows when the server stops the utterance', (tester) async {
    final rig = VoiceRig();
    await tester.pumpWidget(_screen(rig, Calls()));
    final gesture = await _holdMic(tester, rig);
    rig.socket.server({'type': 'limit', 'reason': 'utterance_cap'});
    await tester.pump();
    expect(find.text('Samay seema poori — itna hi suna gaya.'), findsOneWidget);
    expect(rig.recorder.recording, isFalse);
    rig.socket.server({'type': 'final', 'text': 'lamba vakya'});
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(find.text('lamba vakya'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
