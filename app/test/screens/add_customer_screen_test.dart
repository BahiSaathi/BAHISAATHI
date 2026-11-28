// Widget tests for AddCustomerScreen. The network is a `MockClient` (from
// `package:http/testing.dart`, shipped with `http`, not an extra
// dependency) wired into a real `LedgerRepository` — the same pattern
// `test/widget_test.dart` already uses for `AuthRepository`. Nothing in
// `lib/` ever constructs a mock itself (CLAUDE.md rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/add_customer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

// RFC 4122 v4 UUID shape: 8-4-4-4-12 hex, version nibble 4, variant 8-b.
final _uuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

http.Response _json(Object body, int status) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

/// `createCustomer` now signs its request with the device key, which needs
/// somewhere to persist to — real `SecureStorage` talks to a platform
/// channel that does not exist under `flutter test`, so every test below
/// builds its `LedgerRepository` through here instead of constructing one
/// inline.
LedgerRepository _ledgerRepo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

/// Exactly what `POST /v1/customers` really answers: **201**, with the whole
/// created customer keyed `id`. The earlier mock here returned 200 and a
/// `customer_id`, which is what the written contract said and what the client
/// was coded against — so these tests passed green while the real app showed
/// the shopkeeper a failure on a customer that had been created. Mocks copied
/// from a contract test the contract, not the server.
const Map<String, Object?> _createdCustomer = {
  'id': 'c1',
  'name': 'Test Customer',
  'credit_limit_paise': 0,
  'balance_paise': 0,
  'created_at': '2026-11-28T11:38:17.059770+00:00',
};

void main() {
  testWidgets('empty name is rejected before any request is sent', (tester) async {
    var requestSent = false;
    final mock = MockClient((request) async {
      requestSent = true;
      return _json(_createdCustomer, 201);
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Customer ka naam likhein'), findsOneWidget);
    expect(requestSent, isFalse);
  });

  testWidgets(
      'a non-zero opening balance shows a read-back step and sends nothing '
      'until it is confirmed', (tester) async {
    // CLAUDE.md rule 5 applied to this screen (D-042): a non-zero opening
    // balance makes the server write an `OPENING` transaction and an AR
    // ledger line, which the append-only ledger can never edit away, so it
    // must be read back and explicitly confirmed first.
    var requestSent = false;
    final mock = MockClient((request) async {
      requestSent = true;
      return _json(_createdCustomer, 201);
    });

    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Rajesh Kumar');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '500.50');
    await tester.pump();

    // The button must stop promising a save once there is money to read back.
    expect(find.widgetWithText(ElevatedButton, 'Save'), findsNothing);
    expect(find.widgetWithText(ElevatedButton, 'Aage Dekhein'), findsOneWidget);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();

    // The read-back itself, and nothing written yet.
    expect(find.text('Yeh save hoga'), findsOneWidget);
    expect(find.textContaining('Rajesh Kumar'), findsOneWidget);
    expect(find.textContaining('₹500.50'), findsOneWidget);
    expect(find.textContaining('aapko milega'), findsOneWidget);
    expect(requestSent, isFalse);
    expect(saved, isFalse);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(requestSent, isTrue);
    expect(saved, isTrue);
  });

  testWidgets('a zero opening balance writes no transaction, so one tap saves',
      (tester) async {
    // No `OPENING` txn is written when the balance is zero -- only a
    // customer row -- so there is no financial read-back to show (D-042).
    Map<String, dynamic>? sentBody;
    final mock = MockClient((request) async {
      sentBody = jsonDecode(request.body) as Map<String, dynamic>;
      return _json(_createdCustomer, 201);
    });

    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Zero Balance');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '0');
    await tester.pump();

    expect(find.widgetWithText(ElevatedButton, 'Save'), findsOneWidget);
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Yeh save hoga'), findsNothing);
    expect(sentBody!['opening_balance_paise'], 0);
    expect(saved, isTrue);
  });

  testWidgets('an invalid balance string is rejected before any request is sent',
      (tester) async {
    var requestSent = false;
    final mock = MockClient((request) async {
      requestSent = true;
      return _json(_createdCustomer, 201);
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Rajesh Kumar');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '12.345');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Sahi rashi likhein, jaise 500 ya 500.50'), findsOneWidget);
    expect(requestSent, isFalse);
  });

  testWidgets(
      '"You will give" sends a negative opening_balance_paise, in exact paise',
      (tester) async {
    Map<String, dynamic>? sentBody;
    final mock = MockClient((request) async {
      sentBody = jsonDecode(request.body) as Map<String, dynamic>;
      return _json(_createdCustomer, 201);
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Rajesh Kumar');
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Mobile number (optional)'),
      '9876543210',
    );
    await tester.tap(find.text('You will give'));
    await tester.pump();
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '500.50');
    await tester.pump();

    // Non-zero, so it goes through the read-back step first.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();
    expect(find.textContaining('aapko dena hoga'), findsOneWidget);
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(sentBody, isNotNull);
    expect(sentBody!['name'], 'Rajesh Kumar');
    expect(sentBody!['phone'], '9876543210');
    // Negative because "You will give" was selected, exact integer paise.
    expect(sentBody!['opening_balance_paise'], -50050);
    expect(sentBody!['opening_balance_paise'], isA<int>());
  });

  testWidgets('"You will get" (the default) sends a positive opening_balance_paise',
      (tester) async {
    Map<String, dynamic>? sentBody;
    final mock = MockClient((request) async {
      sentBody = jsonDecode(request.body) as Map<String, dynamic>;
      return _json(_createdCustomer, 201);
    });

    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Sunita Devi');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '200');
    await tester.pump();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(sentBody!['opening_balance_paise'], 20000);
    expect(saved, isTrue);
  });

  testWidgets('an empty balance defaults to zero, not an error', (tester) async {
    Map<String, dynamic>? sentBody;
    final mock = MockClient((request) async {
      sentBody = jsonDecode(request.body) as Map<String, dynamic>;
      return _json(_createdCustomer, 201);
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'No Balance');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(sentBody!['opening_balance_paise'], 0);
  });

  testWidgets(
      'every create-customer request includes a non-empty idempotency_key, '
      'zero balance or not', (tester) async {
    Map<String, dynamic>? sentBody;
    final mock = MockClient((request) async {
      sentBody = jsonDecode(request.body) as Map<String, dynamic>;
      return _json(_createdCustomer, 201);
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    // The zero-balance path -- no read-back, straight to a single tap.
    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'No Balance');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(sentBody!['idempotency_key'], isA<String>());
    expect(sentBody!['idempotency_key'], matches(_uuidV4));
  });

  testWidgets(
      'a retry after a lost response reuses the SAME idempotency key '
      '(zero-balance, single-tap path)', (tester) async {
    // Even with no transaction to replay, the field is required
    // unconditionally -- and a lost *response* can still happen on a
    // zero-balance create, so the retry it invites must resend the same key.
    final keys = <String>[];
    var calls = 0;
    final mock = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      keys.add(body['idempotency_key'] as String);
      calls++;
      if (calls == 1) {
        throw http.ClientException('connection closed before full header');
      }
      return _json(_createdCustomer, 201);
    });

    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Retry Customer');

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(saved, isFalse);
    expect(find.textContaining('Network se baat nahi ho payi'), findsOneWidget);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(keys, hasLength(2));
    expect(keys[1], keys[0]);
    expect(keys[0], matches(_uuidV4));
    expect(saved, isTrue);
  });

  testWidgets(
      'a retry after a lost response reuses the SAME idempotency key, '
      'through the read-back step (non-zero opening balance)', (tester) async {
    final keys = <String>[];
    var calls = 0;
    final mock = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      keys.add(body['idempotency_key'] as String);
      calls++;
      if (calls == 1) {
        throw http.ClientException('connection closed before full header');
      }
      return _json(_createdCustomer, 201);
    });

    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Rajesh Kumar');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '500.50');
    await tester.pump();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(saved, isFalse);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(keys, hasLength(2));
    expect(keys[1], keys[0]);
    expect(keys[0], matches(_uuidV4));
    expect(saved, isTrue);
  });

  testWidgets('a materially changed entry mints a new idempotency key',
      (tester) async {
    final keys = <String>[];
    final mock = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      keys.add(body['idempotency_key'] as String);
      throw http.ClientException('still offline');
    });

    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _ledgerRepo(mock),
        accessToken: 'token-123',
        onSaved: () {},
        onBack: () {},
      ),
    ));

    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'First Name');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    // A materially different entry -- the name changed -- must not be
    // deduplicated against the previous, failed attempt.
    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Second Name');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(keys, hasLength(2));
    expect(keys[1], isNot(keys[0]));
    expect(keys[1], matches(_uuidV4));
  });
}
