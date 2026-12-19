// Widget tests for RecordUdhaarScreen: the CLAUDE.md "nothing is saved
// without read-back" requirement (rule 5) and the idempotency-key
// requirement for every write (rule in the task brief: "prevent duplicate
// transaction submissions"). Same MockClient + real-repository pattern as
// the rest of this app's tests (CLAUDE.md rule 10: no test double in
// `lib/`).

import 'dart:async';
import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/record_udhaar_screen.dart';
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
  int currentBalancePaise = 10000,
}) {
  return MaterialApp(
    home: RecordUdhaarScreen(
      ledgerRepository: LedgerRepository(
        apiClient: BahiApiClient(client: client),
        // recordUdhaar now signs its request with the device key, which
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

  testWidgets('an invalid amount blocks the preview and shows no Save button', (
    tester,
  ) async {
    final mock = MockClient((request) async => _json({}, 404));
    await tester.pumpWidget(_screen(client: mock));

    await tester.enterText(find.byType(TextField).first, 'abc');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();

    expect(
      find.text('Sahi rashi likhein, jaise 500 ya 500.50'),
      findsOneWidget,
    );
    expect(find.widgetWithText(ElevatedButton, 'Save'), findsNothing);
  });

  testWidgets(
    'a valid amount shows the read-back preview (amount, customer, new '
    'balance) before Save appears, then Save calls the API with an '
    'idempotency key',
    (tester) async {
      Map<String, dynamic>? sentBody;
      // A Completer-backed mock so the response stays pending until this test
      // says otherwise — a MockClient that resolves immediately would let the
      // whole async save (including its `finally`) finish inside a single
      // `pump()`, making it impossible to observe the "disabled with a
      // spinner, mid-request" state this test exists to check.
      final responseCompleter = Completer<http.Response>();
      final mock = MockClient((request) async {
        sentBody = jsonDecode(request.body) as Map<String, dynamic>;
        return responseCompleter.future;
      });

      var saved = false;
      await tester.pumpWidget(
        _screen(
          client: mock,
          onSaved: () => saved = true,
          currentBalancePaise: 10000,
        ),
      );

      await tester.enterText(find.byType(TextField).first, '500');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();

      // The read-back: exactly what CLAUDE.md rule 5 requires before a write
      // commits. currentBalancePaise (10000 = ₹100.00) + 50000 paise (₹500)
      // = ₹600.00.
      expect(find.textContaining('₹500.00'), findsOneWidget);
      expect(find.textContaining('Rajesh'), findsWidgets);
      expect(find.textContaining('₹600.00'), findsOneWidget);

      expect(find.widgetWithText(ElevatedButton, 'Save'), findsOneWidget);

      // Found by type, not by its 'Save' text: once tapped, the button's
      // child becomes a spinner, so a text-based finder would stop matching
      // the very widget this test needs to keep inspecting. Only one
      // ElevatedButton exists on the preview step, so this is unambiguous.
      final saveButtonFinder = find.byType(ElevatedButton);

      await tester.tap(saveButtonFinder);
      await tester.pump(); // one frame: button must disable immediately.

      final disabledButton = tester.widget<ElevatedButton>(saveButtonFinder);
      expect(disabledButton.onPressed, isNull);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      responseCompleter.complete(
        _json({'txn_id': 't1', 'new_balance_paise': 60000}, 201),
      );
      await tester.pumpAndSettle();

      expect(saved, isTrue);
      expect(sentBody, isNotNull);
      expect(sentBody!['amount_paise'], 50000);
      expect(sentBody!['amount_paise'], isA<int>());
      expect(sentBody!['idempotency_key'], matches(_uuidV4));
      expect(
        sentBody!['business_date'],
        matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')),
      );
    },
  );

  testWidgets(
    'a retry after a lost response reuses the SAME idempotency key and the '
    'same occurred_at',
    (tester) async {
      // The defect this test exists for: the request reaches the server and
      // the udhaar commits, but the response is lost on the way back. The
      // shopkeeper sees an error and taps Save again. If that retry carried a
      // fresh key, the server would correctly treat it as a second, distinct
      // sale and the customer would be charged twice.
      final keys = <String>[];
      final occurredAts = <String>[];
      final amounts = <Object?>[];
      var calls = 0;

      final mock = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        keys.add(body['idempotency_key'] as String);
        occurredAts.add(body['occurred_at'] as String);
        amounts.add(body['amount_paise']);
        calls++;
        if (calls == 1) {
          // How `package:http` surfaces a connection dropped mid-response —
          // i.e. the committed write whose reply never arrived.
          throw http.ClientException('connection closed before full header');
        }
        return _json({'txn_id': 't1', 'new_balance_paise': 60000}, 201);
      });

      var saved = false;
      await tester.pumpWidget(
        _screen(client: mock, onSaved: () => saved = true),
      );

      await tester.enterText(find.byType(TextField).first, '500');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
      await tester.pumpAndSettle();

      // First attempt: the lost response.
      await tester.tap(find.byType(ElevatedButton));
      await tester.pumpAndSettle();
      expect(saved, isFalse);
      expect(
        find.textContaining('Network se baat nahi ho payi'),
        findsOneWidget,
      );
      expect(find.textContaining('ClientException'), findsNothing);

      // Save must be usable again for the retry to even be possible.
      final retryButton = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, 'Save'),
      );
      expect(retryButton.onPressed, isNotNull);

      // Second attempt: the retry.
      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      expect(calls, 2);
      expect(keys, hasLength(2));
      // The whole point of Fix 4.
      expect(keys[1], keys[0]);
      expect(keys[0], matches(_uuidV4));
      // occurred_at is hashed into the server's content_hash alongside the
      // key, so a retry that re-read the clock would be answered with a 409
      // IDEMPOTENCY_CONFLICT rather than an idempotent replay.
      expect(occurredAts[1], occurredAts[0]);
      expect(amounts, [50000, 50000]);
      expect(saved, isTrue);
    },
  );

  testWidgets(
    'going back and returning with an unchanged entry keeps the same key, '
    'but a changed amount cannot replace an unresolved write',
    (tester) async {
      final keys = <String>[];
      final mock = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        keys.add(body['idempotency_key'] as String);
        throw http.ClientException('still offline');
      });

      await tester.pumpWidget(_screen(client: mock));

      Future<void> previewAndSave() async {
        await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
        await tester.pumpAndSettle();
      }

      await tester.enterText(find.byType(TextField).first, '500');
      await previewAndSave();

      // Back to entry, change nothing, forward again: still the same logical
      // write attempt, so re-minting here would reopen the duplicate hole.
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      await previewAndSave();

      expect(keys, hasLength(2));
      expect(keys[1], keys[0]);

      // Back to entry, materially change the amount. The unresolved write must
      // be replayed with its original key; the changed amount is not posted.
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '600');
      await previewAndSave();

      expect(keys, hasLength(3));
      expect(keys[2], keys[1]);
    },
  );

  testWidgets('a server error is shown and the Save button re-enables', (
    tester,
  ) async {
    final mock = MockClient((request) async {
      return _json({
        'error': {
          'code': 'VALIDATION_FAILED',
          'message_en': 'Amount is invalid.',
          'message_hi': 'Rashi sahi nahi hai.',
          'details': {},
        },
      }, 400);
    });

    await tester.pumpWidget(_screen(client: mock));

    await tester.enterText(find.byType(TextField).first, '500');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Rashi sahi nahi hai.'), findsOneWidget);
    expect(find.text('Amount is invalid.'), findsOneWidget);

    final saveButton = tester.widget<ElevatedButton>(
      find.widgetWithText(ElevatedButton, 'Save'),
    );
    expect(saveButton.onPressed, isNotNull);
  });
}
