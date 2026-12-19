// Charan C: Home → "Hisaab suniye". The server's sentence is shown and spoken
// (Sarvam through the backend; the phone's own voice when that is not there),
// and only the owner has the button. MockClient + in-memory storage only
// (CLAUDE.md rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

const _sentence = 'Aaj ki bikri ₹2260. Paise aaye ₹260, gaye ₹0. '
    'Abhi sabse zyada baaki: Ramesh ₹1300, Suresh ₹500, Mohan ₹200.';

Future<List<String>> _pump(WidgetTester tester, {required bool isOwner, List<String>? asked}) async {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final spoken = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('bahisaathi/mic_permission'),
    (call) async {
      if (call.method == 'speak') spoken.add((call.arguments as Map)['text'] as String);
      return true;
    },
  );
  final client = MockClient((r) async {
    asked?.add(r.url.path);
    if (r.url.path == '/v1/dashboard/briefing') asked?.add(r.url.queryParameters['day']!);
    return switch (r.url.path) {
      '/v1/bootstrap' => _json({'shop': {'name': 'Gupta Kirana'}, 'users': [], 'devices': []}, 200),
      '/v1/customers' => _json([], 200),
      '/v1/dashboard/summary' =>
        _json({'business_date': '2026-12-18', 'total_paise': 226000, 'money_in_paise': 26000, 'money_out_paise': 0}, 200),
      '/v1/dashboard/briefing' => _json({
          'business_date': '2026-12-18', 'text': _sentence, 'total_paise': 226000,
          'money_in_paise': 26000, 'money_out_paise': 0, 'top_dues': [],
        }, 200),
      // No voice key: the phone's own voice speaks instead.
      _ => _json({
          'error': {'code': 'VALIDATION_FAILED', 'message_en': 'x', 'message_hi': 'x', 'details': {}}
        }, 422),
    };
  });
  await tester.pumpWidget(MaterialApp(
    home: DashboardScreen(
      isOwner: isOwner,
      authRepository: AuthRepository(
        apiClient: BahiApiClient(client: client),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      ),
      ledgerRepository: LedgerRepository(
        apiClient: BahiApiClient(client: client),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      ),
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
  return spoken;
}

void main() {
  testWidgets("the owner hears the server's own sentence, and sees it", (tester) async {
    final spoken = await _pump(tester, isOwner: true);
    await tester.tap(find.byTooltip('Hisaab suniye'));
    await tester.pumpAndSettle();

    expect(find.text('Aaj ka hisaab'), findsOneWidget);
    expect(find.text(_sentence), findsOneWidget, reason: 'shown exactly as the server said it');
    expect(spoken, [_sentence], reason: 'spoken in the phone voice when Sarvam is not there');

    await tester.tap(find.text('Theek hai'));
    await tester.pumpAndSettle();
    expect(find.text(_sentence), findsNothing);
  });

  testWidgets("with 'This week' chosen, the week's hisaab is asked for", (tester) async {
    final asked = <String>[];
    await _pump(tester, isOwner: true, asked: asked);
    await tester.tap(find.text('This week'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Hisaab suniye'));
    await tester.pumpAndSettle();

    expect(asked, contains('week'));
    expect(asked, isNot(contains('today')));
    expect(find.text('Is hafte ka hisaab'), findsOneWidget);
  });

  testWidgets('a helper has no button and the briefing is never asked for', (tester) async {
    final asked = <String>[];
    await _pump(tester, isOwner: false, asked: asked);
    expect(find.byTooltip('Hisaab suniye'), findsNothing);
    expect(asked, isNot(contains('/v1/dashboard/briefing')));
  });
}
