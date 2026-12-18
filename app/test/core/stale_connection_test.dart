// Found on the emulator, 19 Dec 2026: Home opened on "Shop ki jaankari nahi mil
// payi. ClientException: Connection closed before full header was received"
// (/v1/bootstrap). An idle pooled connection had already been closed by the
// server (uvicorn keeps one for 5 s). A GET is now sent once more on such a
// drop; a write never is (it has its own idempotent retry, F7.5). Home shows
// plain words and a retry button, not the exception. MockClient only (rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

const _drop = 'Connection closed before full header was received';

final _bootstrap = {'shop': {'name': 'Gupta Kirana'}, 'users': [], 'devices': []};

void main() {
  test('a GET whose connection dropped is sent once more and succeeds', () async {
    final calls = <String>[];
    final client = MockClient((r) async {
      calls.add('${r.method} ${r.url.path}');
      if (calls.length == 1) throw http.ClientException(_drop, r.url);
      return _json(_bootstrap, 200);
    });
    final body = await BahiApiClient(client: client, baseUrl: 'http://test').bootstrap('t');
    expect((body['shop'] as Map)['name'], 'Gupta Kirana');
    expect(calls, ['GET /v1/bootstrap', 'GET /v1/bootstrap']);
  });

  test('list GETs are resent the same way', () async {
    var n = 0;
    final client = MockClient((r) async {
      if (n++ == 0) throw http.ClientException(_drop, r.url);
      return _json([], 200);
    });
    final list = await BahiApiClient(client: client, baseUrl: 'http://test').listCustomers('t');
    expect(list, isEmpty);
    expect(n, 2);
  });

  test('a GET is resent only once: a second drop reaches the caller', () async {
    var n = 0;
    final client = MockClient((r) async {
      n++;
      throw http.ClientException(_drop, r.url);
    });
    await expectLater(
      BahiApiClient(client: client, baseUrl: 'http://test').bootstrap('t'),
      throwsA(isA<http.ClientException>()),
    );
    expect(n, 2);
  });

  test('a POST is never resent by this path', () async {
    var n = 0;
    final client = MockClient((r) async {
      n++;
      throw http.ClientException(_drop, r.url);
    });
    await expectLater(
      BahiApiClient(client: client, baseUrl: 'http://test')
          .interpretVoice(accessToken: 't', transcript: 'Ramesh ko 500 udhaar'),
      throwsA(isA<http.ClientException>()),
    );
    expect(n, 1);
  });

  testWidgets('Home: plain words and a retry button, never the exception text', (tester) async {
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var serverUp = false;
    var bootstraps = 0;
    final client = MockClient((r) async {
      if (r.url.path == '/v1/bootstrap') {
        bootstraps++;
        if (!serverUp) throw http.ClientException(_drop, r.url);
        return _json(_bootstrap, 200);
      }
      return switch (r.url.path) {
        '/v1/customers' => _json([], 200),
        '/v1/dues-ageing' => _json([], 200),
        _ => _json({'business_date': '2026-12-19', 'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0},
            200),
      };
    });
    await tester.pumpWidget(MaterialApp(
      home: DashboardScreen(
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

    expect(bootstraps, 2, reason: 'sent once more before giving up');
    expect(find.textContaining('Shop ki jaankari nahi mil payi'), findsOneWidget);
    expect(find.textContaining('ClientException'), findsNothing);
    expect(find.textContaining(_drop), findsNothing);

    serverUp = true;
    await tester.tap(find.text('Dobara koshish karein'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Shop ki jaankari nahi mil payi'), findsNothing);
    expect(find.text('Gupta Kirana'), findsWidgets);
  });
}
