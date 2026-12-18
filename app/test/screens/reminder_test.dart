// Charan C (D-067): udhaar ageing and the WhatsApp/SMS reminder.
// - Khata: "Sabse purana baaki 45 din se" and "Yaad dilayein" → read-back →
//   the phone's share sheet with the server's own text. "Nahi" sends nothing.
// - Home: each dues row says how old it is; over 60 days is shown in red.
// - Chat: a reminder by voice is a draft with a "Bhejein" button.
// - A helper never asks for any of it.
// MockClient + in-memory storage only (CLAUDE.md rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/customer_ledger_screen.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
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

http.Response _error(int status) => _json({
      'error': {'code': 'X', 'message_en': 'x', 'message_hi': 'x', 'details': {}}
    }, status);

const _text = 'Namaste Ramesh ji, Judge Kirana mein aapka ₹1300 baaki hai (45 din se). '
    'Suvidha ho to jama kar dijiye. Dhanyavaad.';

/// The phone side: what was handed to the share sheet.
List<String> _shareChannel(WidgetTester tester) {
  final shared = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('bahisaathi/mic_permission'),
    (call) async {
      if (call.method == 'share') shared.add((call.arguments as Map)['text'] as String);
      return true;
    },
  );
  return shared;
}

LedgerRepository _repo(MockClient client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<List<String>> _khata(WidgetTester tester, {required bool isOwner, List<String>? asked}) async {
  _tall(tester);
  final client = MockClient((r) async {
    asked?.add(r.url.path);
    return switch (r.url.path) {
      '/v1/customers/c1' => _json({
          'id': 'c1', 'name': 'Ramesh', 'phone': null, 'credit_limit_paise': 0,
          'balance_paise': 130000, 'created_at': 'x',
        }, 200),
      '/v1/customers/c1/ledger' => _json([], 200),
      '/v1/customers/c1/reminder' => _json({
          'customer_id': 'c1', 'name': 'Ramesh', 'balance_paise': 130000,
          'oldest_date': '2026-11-03', 'days': 45, 'text': _text,
        }, 200),
      _ => _error(404),
    };
  });
  final shared = _shareChannel(tester);
  await tester.pumpWidget(MaterialApp(
    theme: buildBahiTheme(),
    home: CustomerLedgerScreen(
      ledgerRepository: _repo(client),
      accessToken: 't',
      customerId: 'c1',
      customerName: 'Ramesh',
      isOwner: isOwner,
      onBack: () {},
      onRecordUdhaar: (_) {},
      onRecordPayment: (_) {},
    ),
  ));
  await tester.pumpAndSettle();
  return shared;
}

void main() {
  testWidgets('khata: how old, then read-back, then the share sheet with the server text',
      (tester) async {
    final shared = await _khata(tester, isOwner: true);
    expect(find.text('Sabse purana baaki 45 din se'), findsOneWidget);

    await tester.tap(find.text('Yaad dilayein'));
    await tester.pumpAndSettle();
    expect(find.text('Ramesh ko yaad dilayein?'), findsOneWidget);
    expect(find.text(_text), findsOneWidget, reason: 'read-back before anything leaves');
    expect(shared, isEmpty);

    await tester.tap(find.text('Bhejein'));
    await tester.pumpAndSettle();
    expect(shared, [_text]);
  });

  testWidgets('khata: "Nahi" sends nothing', (tester) async {
    final shared = await _khata(tester, isOwner: true);
    await tester.tap(find.text('Yaad dilayein'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nahi'));
    await tester.pumpAndSettle();
    expect(shared, isEmpty);
  });

  testWidgets('a helper never asks for the reminder and sees no button', (tester) async {
    final asked = <String>[];
    await _khata(tester, isOwner: false, asked: asked);
    expect(find.text('Yaad dilayein'), findsNothing);
    expect(asked, isNot(contains('/v1/customers/c1/reminder')));
  });

  testWidgets('Home: each dues row says how old it is; over 60 days in red', (tester) async {
    _tall(tester);
    final client = MockClient((r) async => switch (r.url.path) {
          '/v1/bootstrap' => _json({'shop': {'name': 'Judge Kirana'}, 'users': [], 'devices': []}, 200),
          '/v1/customers' => _json([
              {'id': 'c1', 'name': 'Ramesh', 'phone': null, 'credit_limit_paise': 0,
               'balance_paise': 130000, 'created_at': 'x'},
              {'id': 'c2', 'name': 'Suresh', 'phone': null, 'credit_limit_paise': 0,
               'balance_paise': 50000, 'created_at': 'x'},
            ], 200),
          '/v1/dues-ageing' => _json([
              {'customer_id': 'c1', 'name': 'Ramesh', 'balance_paise': 130000,
               'oldest_date': '2026-10-01', 'days': 78, 'd0_30_paise': 0, 'd31_60_paise': 0,
               'd61_plus_paise': 130000},
              {'customer_id': 'c2', 'name': 'Suresh', 'balance_paise': 50000,
               'oldest_date': '2026-12-08', 'days': 10, 'd0_30_paise': 50000, 'd31_60_paise': 0,
               'd61_plus_paise': 0},
            ], 200),
          '/v1/dashboard/summary' =>
            _json({'business_date': '2026-12-18', 'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0}, 200),
          _ => _error(404),
        });
    await tester.pumpWidget(MaterialApp(
      home: DashboardScreen(
        authRepository: AuthRepository(
          apiClient: BahiApiClient(client: client),
          secureStorage: SecureStorage(store: FakeKeyValueStore()),
        ),
        ledgerRepository: _repo(client),
        accessToken: 't',
        dataVersion: ValueNotifier(0),
        onShopLoaded: (_) {},
        onAddCustomer: () {},
        onRecordUdhaarNoCustomerSelected: () {},
        onViewAllCustomers: () {},
        onSelectCustomer: (_) {},
        onAddNewSale: () {},
        onDaybook: () {},
        onSaleReport: () {},
        onPaymentIn: () {},
        onItems: () {},
        onHelp: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('78 din se baaki'), findsOneWidget);
    expect(find.text('10 din se baaki'), findsOneWidget);
    expect(tester.widget<Text>(find.text('78 din se baaki')).style?.color, BahiColors.moneyOut);
    expect(tester.widget<Text>(find.text('10 din se baaki')).style?.color, isNot(BahiColors.moneyOut));
  });

  testWidgets('chat: a reminder by voice is a draft with a "Bhejein" button', (tester) async {
    _tall(tester);
    final client = MockClient((r) async => switch (r.url.path) {
          '/v1/voice/interpret' => _json({
              'kind': 'reminder', 'intent': 'REMIND_CUSTOMER',
              'say': "Ramesh ke liye message taiyaar hai. Bhejne ke liye neeche 'Bhejein' dabaiye.",
              'reply': null, 'pending': null, 'customer_id': 'c1',
              'action': {'customer_id': 'c1', 'customer_name': 'Ramesh', 'text': _text},
            }, 200),
          _ => _error(422),
        });
    final shared = _shareChannel(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(),
      home: VoiceChatScreen(
        controller: VoiceRig().controller,
        ledgerRepository: _repo(client),
        accessToken: 't',
        conversation: VoiceConversation(),
        onClose: () {},
        onSaved: () {},
        onNavigate: (_) {},
      ),
    ));
    await tester.enterText(find.byType(TextField), 'ramesh ko yaad dilao');
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pumpAndSettle();

    expect(find.text(_text), findsOneWidget);
    expect(shared, isEmpty, reason: 'nothing leaves without the tap');
    await tester.tap(find.text('Bhejein'));
    await tester.pumpAndSettle();
    expect(shared, [_text]);
  });
}
