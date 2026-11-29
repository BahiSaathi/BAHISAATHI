// F4: suppliers, purchases and Payment Out are server-backed. Purchases are
// items only; Payment Out is owner only (D-050); every write is read back
// first and keeps its idempotency key across a retry. MockClient + in-memory
// storage only (CLAUDE.md rule 10); bodies match backend schemas.py.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/add_customer_screen.dart';
import 'package:bahisaathi/screens/daybook_screen.dart';
import 'package:bahisaathi/screens/parties_tab.dart';
import 'package:bahisaathi/screens/payment_out_screen.dart';
import 'package:bahisaathi/screens/purchase_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

const _supplier = {'id': 's1', 'name': 'Gupta Traders', 'balance_paise': 20000, 'created_at': '2026-11-28T09:00:00+00:00'};

const _atta = {
  'id': 'p1',
  'name': 'Atta',
  'unit': 'kg',
  'sale_price_paise': 5000,
  'purchase_price_paise': 4000,
  'low_stock_qty': null,
  'stock_qty': '3.000',
  'is_negative': false,
  'is_low': false,
  'archived': false,
  'created_at': '2026-11-28T09:00:00+00:00',
  'updated_at': '2026-11-28T09:00:00+00:00',
};

Map<String, Object?> _purchaseOut({int total = 80000, int cash = 30000, int credit = 50000}) => {
      'txn_id': 't1',
      'supplier_id': 's1',
      'supplier_name': 'Gupta Traders',
      'supplier_bill_no': null,
      'total_paise': total,
      'cash_paise': cash,
      'digital_paise': 0,
      'credit_paise': credit,
      'note': null,
      'occurred_at': '2026-11-28T10:00:00+00:00',
      'business_date': '2026-11-28',
      'recorded_at': '2026-11-28T10:00:00+00:00',
      'lines': [
        {
          'seq': 1,
          'product_id': 'p1',
          'product_name': 'Atta',
          'unit': 'kg',
          'qty_base': '20.000',
          'unit_cost_paise': 4000,
          'line_total_paise': 80000,
        },
      ],
      'supplier_balance_paise': 70000,
    };

LedgerRepository _repo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pickFromDropdown(WidgetTester tester, String label, String option) async {
  await tester.tap(find.widgetWithText(InputDecorator, label));
  await tester.pumpAndSettle();
  await tester.tap(find.text(option).last);
  await tester.pumpAndSettle();
}

void main() {
  group('Purchase', () {
    late List<Map<String, dynamic>> posts;

    MockClient server({bool loseFirst = false}) => MockClient((request) async {
          if (request.method == 'GET' && request.url.path == '/v1/suppliers') return _json([_supplier], 200);
          if (request.method == 'GET' && request.url.path == '/v1/products') return _json([_atta], 200);
          if (request.method == 'POST' && request.url.path == '/v1/purchases') {
            posts.add(jsonDecode(request.body) as Map<String, dynamic>);
            if (loseFirst && posts.length == 1) throw http.ClientException('connection reset');
            return _json(_purchaseOut(), 201);
          }
          return _json({}, 404);
        });

    setUp(() => posts = []);

    Future<void> fillPurchase(WidgetTester tester, {bool pickSupplier = true}) async {
      if (pickSupplier) await _pickFromDropdown(tester, 'Supplier', 'Gupta Traders · dena ₹200.00');
      await tester.tap(find.text('+ Item jodein'));
      await tester.pumpAndSettle();
      await _pickFromDropdown(tester, 'Item', 'Atta');
      // The item's recorded purchase price is offered as the unit cost.
      expect(find.widgetWithText(TextField, '40.00'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Matra (kg)'), '20');
      await tester.tap(find.text('Jodein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Abhi diya (₹)'), '300');
      await tester.pumpAndSettle();
    }

    testWidgets('is one POST of items, read back first, with no client total; a retry reuses its key',
        (tester) async {
      _tallSurface(tester);
      PurchaseRecord? saved;
      await tester.pumpWidget(MaterialApp(
        home: PurchaseScreen(
          ledgerRepository: _repo(server(loseFirst: true)),
          accessToken: 't',
          onSaved: (p) => saved = p,
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await fillPurchase(tester);

      expect(find.text('₹800.00'), findsWidgets);
      expect(find.textContaining('Supplier ko dena baaki: ₹500.00'), findsOneWidget);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Yeh save hoga'), findsOneWidget);
      expect(posts, isEmpty, reason: 'nothing is sent before the read-back is confirmed');
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Network se baat nahi ho payi'), findsOneWidget);
      expect(saved, isNull);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(posts, hasLength(2));
      expect(posts[1]['idempotency_key'], posts[0]['idempotency_key']);
      expect(posts[1]['occurred_at'], posts[0]['occurred_at']);
      final body = posts[0];
      expect(body['supplier_id'], 's1');
      expect(body['lines'], [
        {'product_id': 'p1', 'qty_base': '20.000', 'unit_cost_paise': 4000},
      ]);
      expect((body['cash_paise'], body['digital_paise']), (30000, 0));
      expect(body.containsKey('total_paise'), isFalse);
      expect(saved!.creditPaise, 50000);
    });

    testWidgets('owing money needs a supplier, and nothing is sent without one', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: PurchaseScreen(ledgerRepository: _repo(server()), accessToken: 't', onSaved: (_) {}, onBack: () {}),
      ));
      await tester.pumpAndSettle();
      await fillPurchase(tester, pickSupplier: false);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Udhaar (baaki) ke liye supplier chunein'), findsOneWidget);
      expect(find.text('Yeh save hoga'), findsNothing);
      expect(posts, isEmpty);
    });
  });

  group('Payment Out', () {
    testWidgets('a helper is told it is owner-only and nothing can be sent', (tester) async {
      _tallSurface(tester);
      var writes = 0;
      final client = MockClient((request) async {
        if (request.method != 'GET') writes++;
        return _json([_supplier], 200);
      });
      await tester.pumpWidget(MaterialApp(
        home: PaymentOutScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          isOwner: false,
          supplier: SupplierRecord.fromJson(_supplier),
          onSaved: () {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.textContaining('sirf owner kar sakte hain'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(writes, 0);
    });

    testWidgets('the owner pays: read back with the dues left, then one POST', (tester) async {
      _tallSurface(tester);
      Map<String, dynamic>? body;
      String? path;
      final client = MockClient((request) async {
        if (request.method == 'POST') {
          body = jsonDecode(request.body) as Map<String, dynamic>;
          path = request.url.path;
          return _json({'txn_id': 't9', 'new_balance_paise': 5000}, 201);
        }
        return _json([_supplier], 200);
      });
      var saved = false;
      await tester.pumpWidget(MaterialApp(
        home: PaymentOutScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          isOwner: true,
          supplier: SupplierRecord.fromJson(_supplier),
          onSaved: () => saved = true,
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Dena baaki: ₹200.00'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), '150');
      await tester.tap(find.text('Digital / UPI'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Dena baaki: ₹50.00'), findsOneWidget, reason: 'the read-back');
      expect(body, isNull);
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(path, '/v1/suppliers/s1/payments');
      expect((body!['amount_paise'], body!['method']), (15000, 'DIGITAL'));
      expect(saved, isTrue);
    });
  });

  testWidgets('a supplier is added on the server, its opening dues read back with the right sign',
      (tester) async {
    _tallSurface(tester);
    Map<String, dynamic>? body;
    String? path;
    final client = MockClient((request) async {
      body = jsonDecode(request.body) as Map<String, dynamic>;
      path = request.url.path;
      return _json({..._supplier, 'balance_paise': 50000}, 201);
    });
    var saved = false;
    await tester.pumpWidget(MaterialApp(
      home: AddCustomerScreen(
        ledgerRepository: _repo(client),
        accessToken: 't',
        allowSupplier: true,
        startAsSupplier: true,
        onSaved: () => saved = true,
        onBack: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('sirf is device par'), findsNothing, reason: 'no longer device-only');
    await tester.enterText(find.widgetWithText(TextFormField, 'Naam'), 'Gupta Traders');
    await tester.enterText(find.widgetWithText(TextFormField, 'Rashi (₹)'), '500');
    await tester.tap(find.text('You will give'));
    await tester.pump();
    await tester.tap(find.text('Aage Dekhein'));
    await tester.pumpAndSettle();
    expect(find.textContaining('naye supplier'), findsOneWidget);
    expect(body, isNull);
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    expect(path, '/v1/suppliers');
    expect(body!['name'], 'Gupta Traders');
    expect(body!['opening_balance_paise'], 50000, reason: '"You will give" = the shop owes them = positive dues');
    expect(saved, isTrue);
  });

  testWidgets('Parties lists suppliers from the server, and a tap opens Payment Out', (tester) async {
    _tallSurface(tester);
    final client = MockClient((request) async {
      if (request.url.path == '/v1/suppliers') return _json([_supplier], 200);
      return _json(<Object>[], 200);
    });
    SupplierRecord? opened;
    await tester.pumpWidget(MaterialApp(
      home: PartiesTab(
        ledgerRepository: _repo(client),
        accessToken: 't',
        dataVersion: ValueNotifier(0),
        onSelectCustomer: (_) {},
        onSelectSupplier: (s) => opened = s,
        onAddParty: (_) {},
        onAddNewSale: () {},
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    expect(find.text('Gupta Traders'), findsOneWidget);
    expect(find.text('YOU WILL GIVE'), findsOneWidget);
    await tester.tap(find.text('Gupta Traders'));
    expect(opened?.id, 's1');
  });

  testWidgets('the Daybook shows a purchase as the money actually paid out, not its total', (tester) async {
    _tallSurface(tester);
    final client = MockClient((request) async {
      if (request.url.path == '/v1/dashboard/summary') {
        return _json({'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 30000}, 200);
      }
      final day = request.url.queryParameters['from']!;
      return _json([
        {
          'txn_id': 't1', 'kind': 'PURCHASE', 'business_date': day,
          'occurred_at': '${day}T10:00:00+00:00', 'recorded_at': '${day}T10:00:00+00:00',
          'party_id': 's1', 'party_name': 'Gupta Traders', 'party_kind': 'SUPPLIER',
          'bill_number': null, 'has_lines': false, 'settlement': null, 'method': null,
          'total_paise': 80000, 'money_in_paise': 0, 'money_out_paise': 30000,
          'udhaar_change_paise': 0, 'supplier_due_change_paise': 50000, 'supplier_bill_no': null,
          'note': null,
        },
      ], 200);
    });
    await tester.pumpWidget(MaterialApp(
      home: DaybookScreen(
        ledgerRepository: _repo(client),
        accessToken: 't',
        activityStore: RecentActivityStore(),
        onBack: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('PURCHASE'), findsOneWidget);
    expect(find.text('Gupta Traders'), findsOneWidget);
    expect(find.text('₹800.00'), findsOneWidget, reason: 'the total');
    expect(find.text('₹300.00'), findsWidgets, reason: 'money out = what was paid now');
  });
}
