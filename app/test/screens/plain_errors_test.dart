// Found in the finale check (19 Dec 2026): raw exception text on the load-error
// screens, "N din se baaki" missing until a refresh, and a wrong PIN said in two
// scripts. MockClient + in-memory storage only (CLAUDE.md rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/customer_ledger_screen.dart';
import 'package:bahisaathi/screens/customer_list_screen.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
import 'package:bahisaathi/screens/login_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(String code, String hi, int status) => _json({
      'error': {'code': code, 'message_en': code, 'message_hi': hi, 'details': {}}
    }, status);

SecureStorage _storage() => SecureStorage(store: FakeKeyValueStore());

LedgerRepository _ledger(MockClient c) =>
    LedgerRepository(apiClient: BahiApiClient(client: c), secureStorage: _storage());

AuthRepository _auth(MockClient c) =>
    AuthRepository(apiClient: BahiApiClient(client: c), secureStorage: _storage());

MockClient _offline() => MockClient((r) async => throw http.ClientException('Connection failed (OS Error)', r.url));

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  test("loadErrorWords: the server's words when it answered, never the exception", () {
    expect(loadErrorWords(http.ClientException('Connection failed')), 'Internet dekh kar dobara koshish karein.');
    expect(loadErrorWords(const ApiProtocolException('bad json')), 'Internet dekh kar dobara koshish karein.');
    expect(
      loadErrorWords(const ApiException(
          statusCode: 403, code: 'FORBIDDEN', messageEn: 'no', messageHi: 'ijazat nahi', details: {})),
      'ijazat nahi',
    );
  });

  testWidgets('khata and customer list offline: plain words only', (tester) async {
    _tall(tester);
    for (final (screen, words) in [
      (
        CustomerLedgerScreen(
          ledgerRepository: _ledger(_offline()),
          accessToken: 't',
          customerId: 'c1',
          customerName: 'Ramesh',
          onBack: () {},
          onRecordUdhaar: (_) {},
          onRecordPayment: (_) {},
        ),
        'Ledger load nahi hua.',
      ),
      (
        CustomerListScreen(
          ledgerRepository: _ledger(_offline()),
          accessToken: 't',
          title: 'Customer chunein',
          onSelectCustomer: (_) {},
          onAddCustomer: () {},
          onBack: () {},
        ),
        'Customers load nahi hue.',
      ),
    ]) {
      await tester.pumpWidget(MaterialApp(home: screen));
      await tester.pumpAndSettle();
      expect(find.text('$words\nInternet dekh kar dobara koshish karein.'), findsOneWidget);
      expect(find.textContaining('Exception'), findsNothing);
    }
  });

  testWidgets('Home: the ageing is asked for when the owner role arrives after the first build', (tester) async {
    _tall(tester);
    var ageingReads = 0;
    final client = MockClient((r) async {
      switch (r.url.path) {
        case '/v1/bootstrap':
          return _json({'shop': {'name': 'Judge Kirana'}, 'users': [], 'devices': []}, 200);
        case '/v1/customers':
          return _json([
            {'id': 'c1', 'name': 'Ramesh', 'phone': null, 'credit_limit_paise': 0,
             'balance_paise': 130000, 'created_at': 'x'},
          ], 200);
        case '/v1/dues-ageing':
          ageingReads++;
          return _json([
            {'customer_id': 'c1', 'name': 'Ramesh', 'balance_paise': 130000, 'oldest_date': '2026-11-04',
             'days': 45, 'd0_30_paise': 0, 'd31_60_paise': 130000, 'd61_plus_paise': 0},
          ], 200);
        case '/v1/dashboard/summary':
          return _json({'business_date': '2026-12-19', 'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0}, 200);
      }
      return _error('NOT_FOUND', 'x', 404);
    });
    final auth = _auth(client);
    final ledger = _ledger(client);
    final version = ValueNotifier(0);
    Widget home({required bool isOwner}) => MaterialApp(
          home: DashboardScreen(
            isOwner: isOwner,
            authRepository: auth,
            ledgerRepository: ledger,
            accessToken: 't',
            dataVersion: version,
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
        );
    await tester.pumpWidget(home(isOwner: false)); // the shell's first build: role not known yet
    await tester.pumpAndSettle();
    expect(ageingReads, 0, reason: 'never asked for a helper');

    await tester.pumpWidget(home(isOwner: true));
    await tester.pumpAndSettle();
    expect(ageingReads, 1);
    expect(find.text('45 din se baaki'), findsOneWidget);
  });

  testWidgets('sign-in: a wrong PIN is one plain line; a lock-out keeps the server words', (tester) async {
    _tall(tester);
    var answer = _error('PIN_INVALID', 'यह PIN सही नहीं है।', 400);
    final client = MockClient((r) async =>
        r.url.path == '/v1/auth/demo/enabled' ? _json({'enabled': true}, 200) : answer);
    await tester.pumpWidget(MaterialApp(
      home: LoginScreen(
        authRepository: _auth(client),
        onSignedIn: (_) {},
        onCreateShop: (_) {},
        onBack: () {},
      ),
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Login ID'), 'judge_demo1');
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '1234');

    await tester.tap(find.text('Sign in').last);
    await tester.pumpAndSettle();
    expect(find.text('Login ID ya PIN galat hai.'), findsOneWidget);

    answer = _error('PIN_LOCKED', 'PIN lock hai', 429);
    await tester.tap(find.text('Sign in').last);
    await tester.pumpAndSettle();
    expect(find.text('PIN lock hai'), findsOneWidget);
    expect(find.textContaining('galat hai'), findsNothing);
  });
}
