// F3: the Items tab and item form are server-backed (`/v1/products`).
// Owner-only actions are offered to the owner only (the server enforces the
// same rule, D-049); stock changes are always read back before saving.
// MockClient + in-memory storage only (CLAUDE.md rule 10); every mocked body
// matches `ProductOut` / `StockAdjustmentOut` in backend schemas.py.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/item_form_screen.dart';
import 'package:bahisaathi/screens/items_screen.dart';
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

Map<String, Object?> _product({
  String id = 'p1',
  String name = 'Basmati Rice',
  String unit = 'kg',
  int price = 11000,
  int? cost = 9000,
  String? low,
  String stock = '10.000',
  bool negative = false,
  bool isLow = false,
}) =>
    {
      'id': id,
      'name': name,
      'unit': unit,
      'sale_price_paise': price,
      'purchase_price_paise': cost,
      'low_stock_qty': low,
      'stock_qty': stock,
      'is_negative': negative,
      'is_low': isLow,
      'archived': false,
      'created_at': '2026-11-28T09:00:00+00:00',
      'updated_at': '2026-11-28T09:00:00+00:00',
    };

LedgerRepository _repo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

/// The text field under a labelled form card (labels render upper-case).
Finder _field(String label) =>
    find.descendant(of: find.widgetWithText(Card, label.toUpperCase()), matching: find.byType(TextField));

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('the Items tab shows server items, flags stock, and refreshes after a sale', (tester) async {
    _tallSurface(tester);
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      return _json([
        _product(stock: calls == 1 ? '10.000' : '7.500'),
        _product(id: 'p2', name: 'Chini', stock: '-2.000', negative: true, isLow: true, low: '5.000'),
        _product(id: 'p3', name: 'Pen', unit: '', price: 1000, cost: null, stock: '3.000', isLow: true, low: '5.000'),
      ], 200);
    });
    final dataVersion = ValueNotifier(0);
    addTearDown(dataVersion.dispose);

    await tester.pumpWidget(MaterialApp(
      home: ItemsScreen(
        ledgerRepository: _repo(client),
        accessToken: 'token-123',
        dataVersion: dataVersion,
        isOwner: true,
        onDataChanged: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('10 kg'), findsOneWidget);
    expect(find.text('-2 kg'), findsOneWidget);
    expect(find.text('STOCK MINUS MEIN'), findsOneWidget);
    expect(find.text('KAM STOCK'), findsOneWidget, reason: 'Pen is low; Chini shows as negative instead');
    expect(find.text('—'), findsOneWidget, reason: 'an unknown purchase price is shown as unknown, not ₹0');

    dataVersion.value++; // e.g. a sale was saved
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('7.5 kg'), findsOneWidget);
  });

  group('item form', () {
    Future<void> pumpForm(
      WidgetTester tester,
      http.Client client, {
      Map<String, Object?>? existing,
      bool isOwner = true,
      VoidCallback? onSaved,
    }) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ItemFormScreen(
          ledgerRepository: _repo(client),
          accessToken: 'token-123',
          existing: existing == null ? null : ProductRecord.fromJson(existing),
          isOwner: isOwner,
          onSaved: onSaved ?? () {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('adding an item with opening stock is read back first, and a retry reuses its key',
        (tester) async {
      final bodies = <Map<String, dynamic>>[];
      final client = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        if (bodies.length == 1) throw http.ClientException('connection reset');
        return _json(_product(), 201);
      });
      var saved = false;
      await pumpForm(tester, client, onSaved: () => saved = true);

      await tester.enterText(_field('Item name'), 'Basmati Rice');
      await tester.enterText(_field('Opening stock — optional'), '10.5');
      await tester.enterText(_field('Sale price (₹)'), '110');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Yeh save hoga'), findsOneWidget);
      expect(bodies, isEmpty, reason: 'nothing is sent before the read-back is confirmed');
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Network se baat nahi ho payi'), findsOneWidget);
      expect(saved, isFalse);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(saved, isTrue);
      expect(bodies, hasLength(2));
      expect(bodies[1]['idempotency_key'], bodies[0]['idempotency_key']);
      expect(bodies[1]['occurred_at'], bodies[0]['occurred_at']);
      expect(bodies[0]['opening_stock_qty'], '10.500', reason: 'a decimal string, never a JSON number');
      expect(bodies[0]['sale_price_paise'], 11000);
      expect(bodies[0]['purchase_price_paise'], isNull, reason: 'blank cost stays unknown, never 0');
    });

    testWidgets('a helper sees an item read-only, with the reason, and no stock actions', (tester) async {
      var writes = 0;
      final client = MockClient((request) async {
        if (request.method != 'GET') writes++;
        return _json(<Object>[], 200);
      });
      await pumpForm(tester, client, existing: _product(), isOwner: false);

      expect(find.textContaining('sirf owner kar sakte hain'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(find.text('Ginti karein'), findsNothing);
      expect(find.text('Kharab / nuksaan'), findsNothing);
      expect(find.byTooltip('Hatayein'), findsNothing);
      expect(find.text('10 kg'), findsOneWidget);
      expect(writes, 0);
    });

    testWidgets('an owner edit sends only what changed', (tester) async {
      Map<String, dynamic>? patch;
      final client = MockClient((request) async {
        if (request.method == 'PATCH') {
          patch = jsonDecode(request.body) as Map<String, dynamic>;
          return _json(_product(price: 11500), 200);
        }
        return _json(<Object>[], 200);
      });
      var saved = false;
      await pumpForm(tester, client, existing: _product(), onSaved: () => saved = true);

      await tester.enterText(_field('Sale price (₹) per kg'), '115');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(patch, {'sale_price_paise': 11500});
      expect(saved, isTrue);
    });

    testWidgets('a stock count is read back, then sent as what was counted', (tester) async {
      Map<String, dynamic>? adjustment;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/stock-adjustments')) {
          adjustment = jsonDecode(request.body) as Map<String, dynamic>;
          return _json({
            'movement': {
              'id': 'm1',
              'txn_id': 't1',
              'reason': 'CORRECTION',
              'qty_base': '-3.000',
              'unit_cost_paise': null,
              'note': null,
              'business_date': '2026-11-28',
              'occurred_at': '2026-11-28T10:00:00+00:00',
              'recorded_at': '2026-11-28T10:00:00+00:00',
            },
            'product': _product(stock: '7.000'),
          }, 201);
        }
        return _json(<Object>[], 200); // movements history
      });
      await pumpForm(tester, client, existing: _product());

      await tester.tap(find.text('Ginti karein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Ginti mein kitna mila'), '7');
      await tester.pump();
      await tester.tap(find.text('Aage Dekhein'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Stock 10 kg se 7 kg ho jayega'), findsOneWidget);
      expect(adjustment, isNull, reason: 'nothing is sent before the read-back is confirmed');
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(adjustment!['reason'], 'CORRECTION');
      expect(adjustment!['counted_qty'], '7.000');
      expect(adjustment!['qty'], isNull, reason: 'the server computes the difference under a lock');
      expect(find.text('7 kg'), findsOneWidget);
    });

    testWidgets('a count equal to the stock is refused on the device before anything is sent', (tester) async {
      var writes = 0;
      final client = MockClient((request) async {
        if (request.method != 'GET') writes++;
        return _json(<Object>[], 200);
      });
      await pumpForm(tester, client, existing: _product());

      await tester.tap(find.text('Ginti karein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Ginti mein kitna mila'), '10');
      await tester.pump();
      await tester.tap(find.text('Aage Dekhein'));
      await tester.pumpAndSettle();

      expect(find.textContaining('kuch badalna nahi hai'), findsOneWidget);
      expect(writes, 0);
    });

    testWidgets('archiving asks first and sends only archived: true', (tester) async {
      Map<String, dynamic>? patch;
      final client = MockClient((request) async {
        if (request.method == 'PATCH') {
          patch = jsonDecode(request.body) as Map<String, dynamic>;
          return _json(_product(), 200);
        }
        return _json(<Object>[], 200);
      });
      var saved = false;
      await pumpForm(tester, client, existing: _product(), onSaved: () => saved = true);

      await tester.tap(find.byTooltip('Hatayein'));
      await tester.pumpAndSettle();
      expect(find.textContaining('record mein rahega'), findsOneWidget);
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(patch, {'archived': true});
      expect(saved, isTrue);
    });
  });
}
