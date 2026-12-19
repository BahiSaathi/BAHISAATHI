// Baat-cheet mode (hands-free, D-062): a "haan" heard without a button press may
// come from anyone at the counter, so it cannot save money or stock — the
// read-back stays on screen and only a tap saves (owner decision). Push-to-talk
// and typing keep the spoken "haan".

import 'dart:convert';
import 'dart:typed_data';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/core/voice/voice_controller.dart';
import 'package:bahisaathi/screens/voice_chat_screen.dart';
import 'package:bahisaathi/theme/app_theme.dart';
import 'package:bahisaathi/widgets/voice_command_panel.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';
import '../fakes/fake_voice.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

const _execute = {
  'kind': 'execute',
  'intent': 'UDHAAR',
  'say': 'Ramesh ko ₹500 udhaar.',
  'reply': null,
  'action': {'customer_id': 'c1', 'customer_name': 'Ramesh', 'amount_paise': 50000},
  'pending': null,
};

List<int> _frame(int amplitude) {
  final data = ByteData(3200);
  for (var i = 0; i < 1600; i++) {
    data.setInt16(i * 2, i.isEven ? amplitude : -amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

void main() {
  test('requiresTapConfirm: money and stock need a tap only when hands-free', () {
    for (final intent in ['SALE', 'UDHAAR', 'PAYMENT', 'CLEAR_KHATA', 'ADD_STOCK', 'SET_PRICE']) {
      expect(requiresTapConfirm(intent, handsFree: true), isTrue, reason: intent);
      expect(requiresTapConfirm(intent, handsFree: false), isFalse, reason: intent);
    }
    expect(requiresTapConfirm('ADD_CUSTOMER', handsFree: true), isFalse);
    expect(requiresTapConfirm('ASK_BALANCE', handsFree: true), isFalse);
  });

  test('handsFreeCommand: "baat-cheet mode on/band karo", Roman and Devanagari', () {
    for (final said in [
      'baat-cheet mode on karo',
      'Baatcheet mode chalu kar do',
      'batcheet mode start karo',
      'बातचीत मोड ऑन करो।',
      'बात-चीत मोड चालू कर दो',
      'hands free mode on',
    ]) {
      expect(handsFreeCommand(said, handsFreeOn: false), isTrue, reason: said);
      expect(handsFreeCommand(said, handsFreeOn: true), isTrue, reason: said);
    }
    for (final said in [
      'baat cheet mode band karo',
      'Baatcheet mode off kar do',
      'बातचीत मोड बंद कर दो।',
      'बातचीत मोड ऑफ करो',
    ]) {
      expect(handsFreeCommand(said, handsFreeOn: true), isFalse, reason: said);
      expect(handsFreeCommand(said, handsFreeOn: false), isFalse, reason: said);
    }
    // A bare "band karo" stops the mode only while it is on.
    for (final said in ['band karo', 'Band kar do.', 'बंद करो।', 'बंद कर दो', 'bas', 'stop', 'ruk jao']) {
      expect(handsFreeCommand(said, handsFreeOn: true), isFalse, reason: said);
      expect(handsFreeCommand(said, handsFreeOn: false), isNull, reason: said);
    }
    // Shop commands are never taken for the mode switch.
    for (final said in [
      'Ramesh ko 500 udhaar',
      'Ramesh ka khata band karo',
      'dukaan band karo',
      'Suresh se 1000 mile',
      'bas 2 kilo chawal',
      'मोड',
      '',
    ]) {
      expect(handsFreeCommand(said, handsFreeOn: true), isNull, reason: said);
      expect(handsFreeCommand(said, handsFreeOn: false), isNull, reason: said);
    }
  });

  testWidgets('saying "baat-cheet mode on/band karo" switches the mode on the phone', (tester) async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return _json({
        'error': {'code': 'VALIDATION_FAILED', 'message_en': 'x', 'message_hi': 'x', 'details': {}}
      }, 422);
    });
    final repo = LedgerRepository(
      apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );
    final rig = VoiceRig();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('bahisaathi/mic_permission'),
      (call) async => true,
    );
    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(), // the real button sizes (a bare Row once broke them)
      home: VoiceChatScreen(
        controller: rig.controller,
        ledgerRepository: repo,
        accessToken: 'tok',
        conversation: VoiceConversation(),
        onClose: () {},
        onSaved: () {},
        onNavigate: (_) {},
      ),
    ));

    // "On" through the same path as a push-to-talk transcript (_send); the
    // hands-free "band" below goes through the microphone.
    await tester.enterText(find.byType(TextField), 'बातचीत मोड ऑन करो।');
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pump();
    expect(find.byTooltip('Baat-cheet mode band karein'), findsOneWidget, reason: 'mode is on');
    expect(find.text('Baat-cheet mode on hai. Kripya boliye, kya karna hai?'), findsOneWidget);
    expect(paths, isNot(contains('/v1/voice/interpret')), reason: 'decided on the phone');

    // The mic arms itself after the greeting; "band karo" hands-free turns it off.
    for (var i = 0; i < 10 && rig.controller.phase != VoicePhase.armed; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(rig.controller.phase, VoicePhase.armed);
    Future<void> frames(List<int> amps) async {
      for (final a in amps) {
        rig.recorder.speak(_frame(a));
        await tester.pump();
      }
    }

    await frames([100, 100, 100, 3000, 3000]);
    await tester.pump();
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await tester.pump();
    await frames([3000, ...List.filled(8, 100)]);
    rig.socket.server({'type': 'final', 'text': 'बंद कर दो।', 'language': 'hi-IN'});
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byTooltip('Baat-cheet mode (bina tap kiye bolein)'), findsOneWidget, reason: 'mode is off');
    expect(find.textContaining('Baat-cheet mode band'), findsOneWidget);
    expect(paths, isNot(contains('/v1/voice/interpret')));

    // It stays off: no follow-up window opens after that reply.
    await tester.pump(const Duration(seconds: 2));
    expect(rig.controller.phase, isNot(VoicePhase.armed));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
    expect(rig.recorder.recording, isFalse);
  });

  testWidgets('a hands-free "haan" does not save udhaar; tapping "Haan" does', (tester) async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      switch (request.url.path) {
        case '/v1/voice/interpret':
          return _json(_execute, 200);
        case '/v1/customers/c1/udhaar':
          return _json({'txn_id': 't1', 'new_balance_paise': 50000}, 201);
        default: // /v1/voice/speak: no voice key in tests
          return _json({
            'error': {'code': 'VALIDATION_FAILED', 'message_en': 'x', 'message_hi': 'x', 'details': {}}
          }, 422);
      }
    });
    final repo = LedgerRepository(
      apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );
    final rig = VoiceRig();
    var saved = 0;
    // The phone's side of speaking: "awaitIdle" answers at once (nothing playing).
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('bahisaathi/mic_permission'),
      (call) async => true,
    );

    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(), // the real button sizes (a bare Row once broke them)
      home: VoiceChatScreen(
        controller: rig.controller,
        ledgerRepository: repo,
        accessToken: 'tok',
        conversation: VoiceConversation(),
        onClose: () {},
        onSaved: () => saved++,
        onNavigate: (_) {},
      ),
    ));

    // Baat-cheet mode on: the greeting is "spoken", then the mic arms itself.
    await tester.tap(find.byTooltip('Baat-cheet mode (bina tap kiye bolein)'));
    for (var i = 0; i < 10 && rig.controller.phase != VoicePhase.armed; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(rig.controller.phase, VoicePhase.armed);
    expect(rig.socketsOpened, 0, reason: 'nothing sent before speech');

    // Someone says "haan" (quiet room, then speech, then silence).
    Future<void> frames(List<int> amps) async {
      for (final a in amps) {
        rig.recorder.speak(_frame(a));
        await tester.pump();
      }
    }

    await frames([100, 100, 100, 3000, 3000]);
    await tester.pump();
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await tester.pump();
    await frames([3000, ...List.filled(8, 100)]);
    expect(rig.controller.phase, VoicePhase.finishing);
    rig.socket.server({'type': 'final', 'text': 'haan', 'language': 'hi-IN'});
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(paths, contains('/v1/voice/interpret'));
    expect(paths, isNot(contains('/v1/customers/c1/udhaar')), reason: 'a spoken haan saved nothing');
    expect(find.textContaining('save karne ke liye neeche'), findsOneWidget);

    await tester.tap(find.text('Haan, save karein'));
    for (var i = 0; i < 10 && !paths.contains('/v1/customers/c1/udhaar'); i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(paths, contains('/v1/customers/c1/udhaar'), reason: 'the tap saves');
    expect(saved, 1);

    // Leave the screen: the mic turns off and no timer is left running.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
    expect(rig.recorder.recording, isFalse);
  });

  testWidgets('one tap on the mic records without holding; stop sends', (tester) async {
    final said = <String>[];
    final client = MockClient((request) async {
      if (request.url.path == '/v1/voice/interpret') {
        said.add((jsonDecode(request.body) as Map)['transcript'] as String);
        return _json({'kind': 'chat', 'intent': 'CHAT', 'say': 'Theek hai.', 'reply': null, 'action': null, 'pending': null}, 200);
      }
      return _json({
        'error': {'code': 'VALIDATION_FAILED', 'message_en': 'x', 'message_hi': 'x', 'details': {}}
      }, 422);
    });
    final rig = VoiceRig();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('bahisaathi/mic_permission'),
      (call) async => true,
    );
    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(),
      home: VoiceChatScreen(
        controller: rig.controller,
        ledgerRepository: LedgerRepository(
          apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
          secureStorage: SecureStorage(store: FakeKeyValueStore()),
        ),
        accessToken: 'tok',
        conversation: VoiceConversation(),
        onClose: () {},
        onSaved: () {},
        onNavigate: (_) {},
      ),
    ));

    await tester.tap(find.byKey(const ValueKey('chat-mic')));
    await tester.pump();
    await tester.pump();
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await tester.pump();
    await tester.pump();
    expect(rig.recorder.recording, isTrue, reason: 'on after the finger has left the button');
    expect(find.byTooltip('Pause karein'), findsOneWidget);
    expect(find.byTooltip('Radd karein'), findsOneWidget);

    await tester.tap(find.byTooltip('Rokein aur bhejein'));
    await tester.pump();
    rig.socket.server({'type': 'final', 'text': 'Ramesh ka balance', 'language': 'hi-IN'});
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(said, ['Ramesh ka balance']);
    expect(find.byKey(const ValueKey('chat-mic')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('the mic turns off when the app leaves the screen mid-recording', (tester) async {
    final rig = VoiceRig();
    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(),
      home: VoiceChatScreen(
        controller: rig.controller,
        ledgerRepository: LedgerRepository(
          apiClient: BahiApiClient(client: MockClient((_) async => _json({}, 500)), baseUrl: 'http://test'),
          secureStorage: SecureStorage(store: FakeKeyValueStore()),
        ),
        accessToken: 'tok',
        conversation: VoiceConversation(),
        onClose: () {},
        onSaved: () {},
        onNavigate: (_) {},
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('chat-mic')));
    await tester.pump();
    await tester.pump();
    rig.socket.server({'type': 'ready', 'stream_id': 's1', 'max_ms': 60000, 'sample_rate_hz': 16000});
    await tester.pump();
    await tester.pump();
    expect(rig.recorder.recording, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(rig.recorder.recording, isFalse);
    expect(rig.socket.sent, contains(containsPair('type', 'cancel')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });
}
