// F7.6 (D-064): the owner takes back wrong khata entries from the customer's
// ledger. ⋮ → Galat entry hatayein → tick → read-back (what goes, what the balance becomes) →
// PIN → one signed call, retried exactly once after the PIN with the same key.
// Taken-back entries are hidden unless the owner asks to see them. A helper has
// no way in. MockClient + in-memory storage only (CLAUDE.md rule 10).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/customer_ledger_screen.dart';
import 'package:bahisaathi/theme/app_theme.dart';
import 'package:bahisaathi/widgets/pin_check.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(String code, int status, [Map<String, Object?> details = const {}]) => _json({
      'error': {'code': code, 'message_en': code, 'message_hi': code, 'details': details},
    }, status);

class _Tokens implements AccessTokenSource {
  String current = 'plain-token';

  @override
  Future<String> currentToken(String fallback) async => current;

  @override
  Future<String> renewAfterRejection(String rejected) async => current;

  @override
  Future<void> endSession(String reason) async {}

  @override
  void useReauthenticated(String accessToken) => current = accessToken;
}

Map<String, Object?> _entry(String id, String kind, int amount,
        {bool reversible = true, String? reversedBy, String? reverses, String? note}) =>
    {
      'txn_id': id,
      'kind': kind,
      'amount_paise': amount,
      'note': note,
      'occurred_at': '2026-12-18T10:00:00+05:30',
      'recorded_at': '2026-12-18T04:30:00+00:00',
      'running_balance_paise': 0,
      'reverses_txn_id': reverses,
      'reversed_by_txn_id': reversedBy,
      'reversed_at': reversedBy == null ? null : '2026-12-18T06:00:00+00:00',
      'reversed_by_name': reversedBy == null ? null : 'Shourya',
      'reversal_reason': reversedBy == null ? null : 'galat rakam',
      'reversible': reversible,
    };

/// A shop with Ramesh: opening ₹1,000, udhaar ₹500, payment ₹200, and an
/// itemised bill ₹100 that cannot be taken back here. After a reversal the
/// server answers with the taken-back entries and their reversals.
class _Shop {
  final tokens = _Tokens();
  final reversalBodies = <Map<String, dynamic>>[];
  final signed = <bool>[];
  final authorizations = <String>[];
  var ledgerReads = 0;
  bool reversed = false;
  late final MockClient client = MockClient((r) async {
    switch ((r.method, r.url.path)) {
      case ('GET', '/v1/customers/c1'):
        return _json({
          'id': 'c1', 'name': 'Ramesh', 'phone': null, 'credit_limit_paise': 0,
          'balance_paise': reversed ? 1_000_00 + 100_00 : 1_300_00 + 100_00, 'created_at': 'x',
        }, 200);
      case ('GET', '/v1/customers/c1/ledger'):
        ledgerReads++;
        return _json([
          _entry('o1', 'OPENING', 1_000_00),
          _entry('u1', 'SALE', 500_00,
              reversible: !reversed, reversedBy: reversed ? 'r1' : null, note: 'chawal udhaar'),
          _entry('p1', 'PAYMENT_IN', -200_00, reversible: !reversed, reversedBy: reversed ? 'r2' : null),
          _entry('b1', 'SALE', 100_00, reversible: false, note: 'Bill A-1'),
          if (reversed) ...[
            _entry('r1', 'REVERSAL', -500_00, reversible: false, reverses: 'u1'),
            _entry('r2', 'REVERSAL', 200_00, reversible: false, reverses: 'p1'),
          ],
        ], 200);
      case ('POST', '/v1/auth/pin/verify'):
        final pin = (jsonDecode(r.body) as Map)['pin'];
        return pin == '4321'
            ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
            : _error('PIN_INVALID', 400);
      case ('POST', '/v1/customers/c1/reversals'):
        reversalBodies.add(jsonDecode(r.body) as Map<String, dynamic>);
        signed.add(r.headers.containsKey('X-Device-Assertion'));
        authorizations.add(r.headers['Authorization'] ?? '');
        if (r.headers['Authorization'] != 'Bearer pin-token') {
          return _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        reversed = true;
        return _json({
          'reversals': [
            {'txn_id': 'u1', 'reversal_txn_id': 'r1'},
            {'txn_id': 'p1', 'reversal_txn_id': 'r2'},
          ],
          'new_balance_paise': 1_100_00,
        }, 201);
    }
    return _error('NOT_FOUND', 404);
  });

  LedgerRepository repo() => LedgerRepository(
        apiClient: BahiApiClient(client: client),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      )..tokenSource = tokens;
}

Future<void> _open(WidgetTester tester, _Shop shop, {bool isOwner = true, VoidCallback? onChanged}) async {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: buildBahiTheme(), // the real button sizes
    home: CustomerLedgerScreen(
      ledgerRepository: shop.repo(),
      accessToken: 'plain-token',
      customerId: 'c1',
      customerName: 'Ramesh',
      isOwner: isOwner,
      onBack: () {},
      onRecordUdhaar: (_) {},
      onRecordPayment: (_) {},
      onChanged: onChanged,
    ),
  ));
  await tester.pumpAndSettle();
}

/// Taking back a wrong entry sits behind ⋮ since "Chunein" moved to Parties (D-072).
Future<void> _chooseWrongEntries(WidgetTester tester) async {
  expect(find.text('Chunein'), findsNothing);
  await tester.tap(find.byTooltip('Aur'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Galat entry hatayein'));
  await tester.pumpAndSettle();
}

Finder _checkboxIn(String title) =>
    find.descendant(of: find.widgetWithText(ListTile, title), matching: find.byType(Checkbox));

void main() {
  testWidgets('owner: tick two entries, read-back, PIN, one retry with the same key; then hidden',
      (tester) async {
    final shop = _Shop();
    var changed = 0;
    await _open(tester, shop, onChanged: () => changed++);

    await _chooseWrongEntries(tester);
    // The itemised bill has a checkbox that cannot be ticked.
    final billBox = tester.widget<Checkbox>(
        find.descendant(of: find.widgetWithText(ListTile, 'Bill A-1'), matching: find.byType(Checkbox)));
    expect(billBox.onChanged, isNull, reason: 'an itemised bill is undone by a return, not here');

    await tester.tap(_checkboxIn('chawal udhaar'));
    await tester.tap(_checkboxIn('Payment'));
    await tester.pumpAndSettle();
    expect(find.text('2 chuni gayi'), findsOneWidget);
    await tester.tap(find.text('Hatayein (2)'));
    await tester.pumpAndSettle();

    // Read-back (rule 5): what goes and what the balance becomes; nothing sent yet.
    expect(find.text('Yeh 2 entries hatayein?'), findsOneWidget);
    expect(find.textContaining('Udhaar  +₹500.00'), findsOneWidget);
    expect(find.textContaining('Payment  -₹200.00'), findsOneWidget);
    expect(find.text('Ramesh: Baaki ₹1400.00 → Baaki ₹1100.00'), findsOneWidget);
    expect(shop.reversalBodies, isEmpty);
    await tester.enterText(find.widgetWithText(TextField, 'Kaaran (zaroori nahi)'), 'galat rakam');
    await tester.tap(find.text('Haan, hatayein'));
    await tester.pumpAndSettle();

    // The server wants a fresh PIN: asked, checked, then exactly one retry.
    expect(find.text('PIN daalein'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
    await tester.tap(find.text('Aage badhein'));
    await tester.pumpAndSettle();

    expect(shop.reversalBodies.length, 2, reason: 'refused once for the PIN, retried once');
    expect(shop.authorizations, ['Bearer plain-token', 'Bearer pin-token']);
    expect(shop.signed, everyElement(isTrue), reason: 'device-signed (F7.6)');
    final first = shop.reversalBodies.first;
    final second = shop.reversalBodies.last;
    expect(first['txn_ids'], ['u1', 'p1']);
    expect(first['reason'], 'galat rakam');
    expect(second['idempotency_key'], first['idempotency_key'],
        reason: 'the retry is the same attempt: it can never take back twice');
    expect(second['occurred_at'], first['occurred_at']);
    expect(second['business_date'], first['business_date']);
    expect(find.textContaining('2 entries hata di gayi. Baaki ₹1100.00'), findsOneWidget);
    // Home, Bills and the lists are told, once (they kept old totals before).
    expect(changed, 1);

    // Reloaded: the taken-back pair is hidden until the owner asks to see it.
    expect(shop.ledgerReads, 2);
    expect(find.text('chawal udhaar'), findsNothing);
    expect(find.text('Hatane ki entry'), findsNothing);
    await tester.tap(find.text('Hatayi gayi entries dikhayein (4)'));
    await tester.pumpAndSettle();
    expect(find.text('Udhaar (hatayi gayi)'), findsOneWidget);
    expect(find.text('Payment (hatayi gayi)'), findsOneWidget);
    expect(find.textContaining('Hatayi gayi: Shourya'), findsNWidgets(2));
    expect(find.text('Hatane ki entry'), findsNWidgets(2));
  });

  testWidgets('each entry shows the shop date and time (IST), never the raw timestamp', (tester) async {
    // Found on the emulator, 19 Dec 2026: a form entry read
    // "2026-12-18T22:33:54.646448+00:00" -- UTC, and the wrong day in India.
    final shop = _Shop();
    await _open(tester, shop);
    // occurred_at 2026-12-18T10:00:00+05:30 is 18/12 10:00 at the shop.
    expect(find.text('18/12 10:00'), findsNWidgets(4), reason: 'all four entries');
    expect(find.textContaining('2026-12-18T'), findsNothing);
    expect(find.text('chawal udhaar'), findsOneWidget, reason: 'the note keeps its own line');
  });

  testWidgets('"Nahi" on the read-back sends nothing', (tester) async {
    final shop = _Shop();
    var changed = 0;
    await _open(tester, shop, onChanged: () => changed++);
    await _chooseWrongEntries(tester);
    await tester.tap(_checkboxIn('chawal udhaar'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hatayein (1)'));
    await tester.pumpAndSettle();
    expect(find.text('Yeh entry hatayein?'), findsOneWidget);
    await tester.tap(find.text('Nahi'));
    await tester.pumpAndSettle();
    expect(shop.reversalBodies, isEmpty);
    expect(changed, 0, reason: 'nothing changed, nothing to refresh');
  });

  testWidgets('a cancelled PIN takes nothing back and is not retried', (tester) async {
    final shop = _Shop();
    await _open(tester, shop);
    await _chooseWrongEntries(tester);
    await tester.tap(_checkboxIn('chawal udhaar'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hatayein (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Haan, hatayein'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rehne dein'));
    await tester.pumpAndSettle();
    expect(shop.reversalBodies.length, 1, reason: 'only the first, refused, attempt');
    expect(shop.reversed, isFalse);
  });

  testWidgets('a helper has no way to take entries back', (tester) async {
    final shop = _Shop();
    await _open(tester, shop, isOwner: false);
    expect(find.byTooltip('Aur'), findsNothing);
    expect(shop.ledgerReads, 0, reason: 'the history is not even requested');
  });

  testWidgets('a new PIN must be exactly 4 digits', (tester) async {
    final shop = _Shop();
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showPinCheck(context,
              ledgerRepository: shop.repo(), accessToken: 't', startWithSetup: true),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('4 ankon ka PIN chunein'), findsOneWidget);
    // The field itself stops at 4 digits.
    await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '123456');
    expect(tester.widget<TextField>(find.widgetWithText(TextField, 'Naya PIN')).controller!.text,
        '1234');
    await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '123');
    await tester.enterText(find.widgetWithText(TextField, 'PIN dobara'), '123');
    await tester.tap(find.text('PIN banayein'));
    await tester.pumpAndSettle();
    expect(find.text('Naya PIN 4 ankon ka hona chahiye.'), findsOneWidget);
  });
}
