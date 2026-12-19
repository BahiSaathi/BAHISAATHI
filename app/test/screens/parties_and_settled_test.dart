// D-072: "Chunein" in Parties takes customers / suppliers off the list, after a
// read-back and the PIN. D-073: settled udhaar drops out of the khata's view.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/customer_ledger_screen.dart';
import 'package:bahisaathi/screens/parties_tab.dart';
import 'package:bahisaathi/theme/app_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(String code, int status, [Map<String, Object?> details = const {}]) => _json({
      'error': {'code': code, 'message_en': code, 'message_hi': code, 'details': details},
    }, status);

class _Shop {
  final archived = <String>{};
  final calls = <(String, Map<String, dynamic>)>[];
  bool pinDone = false;

  late final client = MockClient((r) async {
    final all = r.url.queryParameters['include_archived'] == 'true';
    List<Object> list(Map<String, (String, int)> rows) => [
          for (final e in rows.entries)
            if (all || !archived.contains(e.key))
              {
                'id': e.key,
                'name': e.value.$1,
                'balance_paise': e.value.$2,
                'archived': archived.contains(e.key),
              },
        ];
    switch ((r.method, r.url.path)) {
      case ('GET', '/v1/customers'):
        return _json(list({'a': ('Asha', 0), 'b': ('Bina', 0), 'o': ('Owes', 11000)}));
      case ('GET', '/v1/suppliers'):
        return _json(list({'s': ('Gupta Traders', 0)}));
      case ('POST', '/v1/auth/pin/verify'):
        pinDone = true;
        return _json({'ok': true, 'access_token': 't2', 'expires_in_s': 900});
      case ('POST', '/v1/customers/archive' || '/v1/suppliers/archive'):
        if (!pinDone) return _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        final body = jsonDecode(r.body) as Map<String, dynamic>;
        calls.add((r.url.path, body));
        final ids = (body['ids'] as List).cast<String>();
        body['archived'] == true ? archived.addAll(ids) : archived.removeAll(ids);
        return _json(body);
    }
    return _error('NOT_FOUND', 404);
  });

  LedgerRepository get repo => LedgerRepository(
        apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      );
}

void _phone(WidgetTester tester) {
  // A real phone's width: "Parties", "Chunein" and "Add Customer" share one line.
  tester.view.physicalSize = const Size(412, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _openParties(WidgetTester tester, _Shop shop, {bool isOwner = true, VoidCallback? onChanged}) async {
  _phone(tester);
  final version = ValueNotifier(0);
  addTearDown(version.dispose);
  await tester.pumpWidget(MaterialApp(
    theme: buildBahiTheme(),
    home: PartiesTab(
      ledgerRepository: shop.repo,
      accessToken: 't',
      dataVersion: version,
      isOwner: isOwner,
      onSelectCustomer: (_) {},
      onSelectSupplier: (_) {},
      onAddParty: (_) {},
      onAddNewSale: () {},
      onChanged: onChanged,
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _pin(WidgetTester tester) async {
  await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
  await tester.tap(find.text('Aage badhein'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('choose, read back, PIN: off the list; then brought back', (tester) async {
    final shop = _Shop();
    var changed = 0;
    await _openParties(tester, shop, onChanged: () => changed++);
    await tester.tap(find.text('Chunein'));
    await tester.pumpAndSettle();

    final owes = tester.widget<CheckboxListTile>(find.widgetWithText(CheckboxListTile, 'Owes'));
    expect(owes.onChanged, isNull, reason: 'money is owed: this one cannot go');
    expect(find.textContaining('₹110.00) — abhi nahi hat sakta'), findsOneWidget);

    await tester.tap(find.text('Asha'));
    await tester.tap(find.text('Bina'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('List se hatayein (2)'));
    await tester.pumpAndSettle();
    expect(find.text('2 customer list se hatayein?'), findsOneWidget);
    expect(find.textContaining('Asha\nBina'), findsOneWidget);
    expect(shop.calls, isEmpty, reason: 'nothing before the read-back is answered');
    await tester.tap(find.text('Haan, hatayein'));
    await tester.pumpAndSettle();
    expect(shop.calls, isEmpty, reason: 'nor before the PIN');
    await _pin(tester);
    expect(shop.calls.single.$1, '/v1/customers/archive');
    expect(shop.calls.single.$2, {'ids': ['a', 'b'], 'archived': true});
    expect(changed, 1);
    expect(find.text('Asha'), findsNothing);
    expect(find.text('Owes'), findsOneWidget);

    await tester.tap(find.text('Hataye gaye dikhayein'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Wapas laayein').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Haan, wapas laayein'));
    await tester.pumpAndSettle();
    expect(shop.calls.last.$2, {'ids': ['a'], 'archived': false});
    expect(shop.archived, {'b'});
  });

  testWidgets('suppliers go through their own route; "Nahi" sends nothing', (tester) async {
    final shop = _Shop()..pinDone = true;
    await _openParties(tester, shop);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chunein'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gupta Traders'));
    await tester.pumpAndSettle();
    for (final answer in ['Nahi', 'Haan, hatayein']) {
      await tester.tap(find.text('List se hatayein (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(answer));
      await tester.pumpAndSettle();
      expect(shop.calls, hasLength(answer == 'Nahi' ? 0 : 1));
    }
    expect(shop.calls.single.$1, '/v1/suppliers/archive');
  });

  testWidgets('a helper is not offered it', (tester) async {
    await _openParties(tester, _Shop(), isOwner: false);
    expect(find.text('Chunein'), findsNothing);
    expect(find.text('Hataye gaye dikhayein'), findsNothing);
  });

  Map<String, Object?> entry(String id, int amount, int open, bool settled) => {
        'txn_id': id, 'kind': amount > 0 ? 'SALE' : 'PAYMENT_IN', 'amount_paise': amount, 'note': id,
        'occurred_at': '2026-12-18T10:00:00+05:30', 'recorded_at': '2026-12-18T04:30:00+00:00',
        'open_paise': open, 'settled': settled, 'reversible': true,
      };

  Future<void> openKhata(WidgetTester tester, int balance, List<Object> entries) async {
    _phone(tester);
    final client = MockClient((r) async => switch (r.url.path) {
          '/v1/customers/c' =>
            _json({'id': 'c', 'name': 'Rahul', 'credit_limit_paise': 0, 'balance_paise': balance, 'created_at': 'x'}),
          '/v1/customers/c/ledger' => _json(entries),
          _ => _error('NOT_FOUND', 404),
        });
    await tester.pumpWidget(MaterialApp(
      theme: buildBahiTheme(),
      home: CustomerLedgerScreen(
        ledgerRepository: LedgerRepository(
          apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
          secureStorage: SecureStorage(store: FakeKeyValueStore()),
        ),
        accessToken: 't',
        customerId: 'c',
        customerName: 'Rahul',
        onBack: () {},
        onRecordUdhaar: (_) {},
        onRecordPayment: (_) {},
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('paid-up udhaar and its payment leave the khata; part paid says what is left', (tester) async {
    await openKhata(tester, 3000, [
      entry('purana', 10000, 0, true),
      entry('naya', 5000, 3000, false),
      entry('jama', -12000, 0, true),
    ]);
    expect(find.text('naya'), findsOneWidget);
    expect(find.text('₹50.00 mein se ₹30.00 baaki'), findsOneWidget);
    expect(find.text('purana'), findsNothing);
    expect(find.text('jama'), findsNothing);
    await tester.tap(find.text('Chukta entries dikhayein (2)'));
    await tester.pumpAndSettle();
    expect(find.text('purana'), findsOneWidget);
    expect(find.text('jama'), findsOneWidget);
    expect(find.text('Chukta'), findsNWidgets(2));
  });

  testWidgets('all settled: it says so, and a wrong settled entry can still be chosen', (tester) async {
    await openKhata(tester, 0, [entry('udhaar', 4000, 0, true), entry('jama', -4000, 0, true)]);
    expect(find.text('Hisaab barabar — koi udhaar baaki nahi.'), findsOneWidget);
    expect(find.text('udhaar'), findsNothing);
    await tester.tap(find.byTooltip('Aur'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Galat entry hatayein'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(2));
  });
}
