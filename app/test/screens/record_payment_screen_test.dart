// Widget tests for RecordPaymentScreen. Same MockClient + real-repository
// pattern as `record_udhaar_screen_test.dart` (CLAUDE.md rule 10: no test
// double in `lib/`). The read-back requirement (rule 5) and the
// idempotency-key lifecycle are both covered here, because this screen
// writes money exactly as the udhaar one does.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/record_payment_screen.dart';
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

Widget _screen({
  required http.Client client,
  VoidCallback? onSaved,
  int currentBalancePaise = 60000,
}) {
  return MaterialApp(
    home: RecordPaymentScreen(
      ledgerRepository: LedgerRepository(
        apiClient: BahiApiClient(client: client),
        // recordPayment now signs its request with the device key, which
        // needs somewhere to persist to — real `SecureStorage` talks to a
        // platform channel that does not exist under `flutter test`.
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      ),
      accessToken: 'token-123',
      customerId: 'c1',
      customerName: 'Rajesh',
      currentBalancePaise: currentBalancePaise,
      onSaved: onSaved ?? () {},
      onBack: () {},
    ),
  );
}

void main() {
  testWidgets('no Save button exists until a valid amount has been previewed', (
    tester,
  ) async {
    final mock = MockClient((request) async => _json({}, 404));
    await tester.pumpWidget(_screen(client: mock));

    expect(find.widgetWithText(ElevatedButton, 'Save'), findsNothing);
    expect(find.widgetWithText(ElevatedButton, 'Aage Dekhein'), findsOneWidget);
  });

  testWidgets(
    'the read-back shows the amount, method and predicted new balance, then '
    'Save sends exact integer paise with an idempotency key',
    (tester) async {
      Map<String, dynamic>? sentBody;
      final mock = MockClient((request) async {
        sentBody = jsonDecode(request.body) as Map<String, dynamic>;
        return _json({'txn_id': 't1', 'new_balance_paise': 10000}, 201);
      });

      var saved = false;
      await tester.pumpWidget(
        _screen(
          client: mock,
          onSaved: () => saved = true,
          currentBalancePaise: 60000,
        ),
      );

      await tester.enterText(find.byType(TextField).first, '500');
      await tester.tap(find.text('Digital'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();

      // 60000 paise (₹600.00) owed, less a ₹500.00 payment, is ₹100.00 left.
      expect(find.textContaining('₹500.00'), findsOneWidget);
      expect(find.textContaining('Digital'), findsWidgets);
      expect(find.textContaining('₹100.00'), findsOneWidget);
      expect(find.widgetWithText(ElevatedButton, 'Save'), findsOneWidget);

      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      expect(saved, isTrue);
      expect(sentBody!['amount_paise'], 50000);
      expect(sentBody!['amount_paise'], isA<int>());
      expect(sentBody!['method'], 'DIGITAL');
      expect(sentBody!['idempotency_key'], matches(_uuidV4));
    },
  );

  testWidgets(
    'a retry after a lost response reuses the SAME idempotency key and the '
    'same occurred_at',
    (tester) async {
      final keys = <String>[];
      final occurredAts = <String>[];
      var calls = 0;

      final mock = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        keys.add(body['idempotency_key'] as String);
        occurredAts.add(body['occurred_at'] as String);
        calls++;
        if (calls == 1) {
          // The committed write whose reply never came back.
          throw http.ClientException('connection closed before full header');
        }
        return _json({'txn_id': 't1', 'new_balance_paise': 10000}, 201);
      });

      var saved = false;
      await tester.pumpWidget(
        _screen(client: mock, onSaved: () => saved = true),
      );

      await tester.enterText(find.byType(TextField).first, '500');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();
      expect(saved, isFalse);
      expect(
        find.textContaining('Network se baat nahi ho payi'),
        findsOneWidget,
      );
      expect(find.textContaining('ClientException'), findsNothing);

      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      expect(calls, 2);
      expect(keys[1], keys[0]);
      expect(occurredAts[1], occurredAts[0]);
      expect(saved, isTrue);
    },
  );

  testWidgets(
    'changing method while prior write is unresolved replays the prior method',
    (tester) async {
      // `method` is hashed into the server's content_hash, so reusing the key
      // across a method change would be a 409 conflict, not a replay.
      final keys = <String>[];
      final methods = <String>[];
      final mock = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        keys.add(body['idempotency_key'] as String);
        methods.add(body['method'] as String);
        throw http.ClientException('offline');
      });

      await tester.pumpWidget(_screen(client: mock));

      await tester.enterText(find.byType(TextField).first, '500');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Digital'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      expect(methods, ['CASH', 'CASH']);
      expect(keys, hasLength(2));
      expect(keys[1], keys[0]);
    },
  );
}
