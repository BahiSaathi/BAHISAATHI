// Widget tests for NewSaleScreen's money path: one bill is ONE
// `POST /v1/sales` (D-043) — lines as decimal-string quantities and integer
// paise prices, the received part as cash or digital, the rest left as
// udhaar — with one idempotency key frozen at the read-back, resent with a
// byte-identical body on retry. What the screen reports as saved is the
// server's response, never its own arithmetic. Same MockClient +
// real-repository pattern as the other screen tests (CLAUDE.md rule 10: no
// test double in `lib/`).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/new_sale_screen.dart';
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

final _customers = [
  {'id': 'c1', 'name': 'Rajesh', 'phone': null, 'balance_paise': 0},
];

/// What the server answers for a stored sale. Amounts and the bill number
/// are deliberately the server's own, so a test can tell them apart from
/// anything the screen might have computed itself.
Map<String, dynamic> _saleOut({
  required String billNumber,
  required int totalPaise,
  int cashPaise = 0,
  int digitalPaise = 0,
  int discountPaise = 0,
  String settlement = 'CASH',
  List<Map<String, dynamic>> lines = const [],
}) => {
  'txn_id': '0190aaaa-0000-7000-8000-000000000001',
  'bill_number': billNumber,
  'customer_id': 'c1',
  'customer_name': 'Rajesh',
  'total_paise': totalPaise,
  'discount_paise': discountPaise,
  'cash_paise': cashPaise,
  'digital_paise': digitalPaise,
  'credit_paise': totalPaise - cashPaise - digitalPaise,
  'settlement': settlement,
  'has_lines': true,
  'note': null,
  'occurred_at': '2026-11-28T10:00:00+00:00',
  'business_date': '2026-11-28',
  'recorded_at': '2026-11-28T10:00:01+00:00',
  'lines': lines,
  'customer_balance_paise': totalPaise - cashPaise - digitalPaise,
};

/// One item as `GET /v1/products` returns it (ProductOut).
Map<String, Object?> _product(
  String id,
  String name, {
  String unit = 'kg',
  int price = 11000,
  String stock = '10.000',
}) => {
  'id': id,
  'name': name,
  'unit': unit,
  'sale_price_paise': price,
  'purchase_price_paise': null,
  'low_stock_qty': null,
  'stock_qty': stock,
  'is_negative': false,
  'is_low': false,
  'archived': false,
  'created_at': '2026-11-28T09:00:00+00:00',
  'updated_at': '2026-11-28T09:00:00+00:00',
};

/// Serves `GET /v1/products` from [products]; everything else goes to [inner].
class _WithProducts extends http.BaseClient {
  _WithProducts(this.inner, this.products);
  final http.Client inner;
  final List<Map<String, Object?>> products;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' && request.url.path == '/v1/products') {
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(products))),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    return inner.send(request);
  }
}

Widget _screen({
  required http.Client client,
  List<Map<String, Object?>> products = const [],
  required void Function(ActivityEntry entry) onSaved,
}) {
  return MaterialApp(
    home: NewSaleScreen(
      ledgerRepository: LedgerRepository(
        apiClient: BahiApiClient(client: _WithProducts(client, products)),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      ),
      accessToken: 'token-123',
      onSaved: onSaved,
      onBack: () {},
    ),
  );
}

Future<void> _pickRajesh(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.enterText(find.widgetWithText(TextField, 'Party name *'), 'Raj');
  await tester.pumpAndSettle();
  await tester.tap(find.text('Rajesh'));
  await tester.pumpAndSettle();
}

Future<void> _addLine(
  WidgetTester tester, {
  required String name,
  required String qty,
  required String rate,
}) async {
  await tester.ensureVisible(find.text('+ Add item'));
  await tester.tap(find.text('+ Add item'));
  await tester.pumpAndSettle();
  await tester.enterText(find.widgetWithText(TextField, 'Item ka naam'), name);
  await tester.enterText(find.widgetWithText(TextField, 'Quantity'), qty);
  await tester.enterText(find.widgetWithText(TextField, 'Rate (₹)'), rate);
  await tester.pump();
  await tester.tap(find.widgetWithText(ElevatedButton, 'Item jodein'));
  await tester.pumpAndSettle();
}

Future<void> _tickReceivedAll(WidgetTester tester) async {
  await tester.ensureVisible(find.byType(Checkbox));
  await tester.tap(find.byType(Checkbox));
  await tester.pumpAndSettle();
}

Future<void> _save(WidgetTester tester) async {
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

/// The amount field in the Discount / Additional charge row labelled [label].
Finder _amountField(String label) => find.descendant(
  of: find.widgetWithText(Row, label),
  matching: find.byType(TextField),
);

/// Picks Rajesh, adds "2 x Basmati Rice @ 110", ticks Received (full), and
/// opens the read-back sheet.
Future<void> _fillSaleAndOpenReadBack(WidgetTester tester) async {
  await _pickRajesh(tester);
  await _addLine(tester, name: 'Basmati Rice', qty: '2', rate: '110');
  await _tickReceivedAll(tester);
  await _save(tester);
}

void main() {
  testWidgets(
    'a fully received sale is ONE POST /v1/sales, only after confirm, '
    'and what is reported saved is the server\'s response',
    (tester) async {
      final saleBodies = <Map<String, dynamic>>[];
      final otherWrites = <String>[];
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/v1/customers') {
          return _json(_customers, 200);
        }
        if (request.method == 'POST' && request.url.path == '/v1/sales') {
          // Money writes are device-signed.
          expect(
            request.headers.keys.any(
              (h) => h.toLowerCase().startsWith('x-device'),
            ),
            isTrue,
          );
          saleBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return _json(
            _saleOut(
              billNumber: 'A-7',
              totalPaise: 22000,
              cashPaise: 22000,
              lines: [
                {
                  'seq': 1,
                  'description': 'Basmati Rice',
                  'qty_base': '2.000',
                  'unit': null,
                  'unit_price_paise': 11000,
                  'line_total_paise': 22000,
                },
              ],
            ),
            201,
          );
        }
        otherWrites.add('${request.method} ${request.url.path}');
        return _json({}, 404);
      });

      ActivityEntry? saved;
      await tester.pumpWidget(_screen(client: mock, onSaved: (e) => saved = e));
      await _fillSaleAndOpenReadBack(tester);

      // The read-back is showing and nothing has been written yet.
      expect(find.text('Yeh save hoga'), findsOneWidget);
      expect(saleBodies, isEmpty);

      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(
        otherWrites,
        isEmpty,
        reason: 'no udhaar/payment composition any more',
      );
      expect(saleBodies, hasLength(1));
      final body = saleBodies.single;
      expect(body['customer_id'], 'c1');
      expect(body['lines'], [
        {
          'description': 'Basmati Rice',
          'qty_base': '2.000',
          'unit': null,
          'unit_price_paise': 11000,
        },
      ]);
      // Integer paise, not floats, and no client-computed total at all.
      expect(body['cash_paise'], 22000);
      expect(body['cash_paise'], isA<int>());
      expect(body['digital_paise'], 0);
      expect(body['discount_paise'], 0);
      expect(body.containsKey('total_paise'), isFalse);
      expect(body['idempotency_key'], isA<String>());

      expect(saved, isNotNull);
      expect(
        saved!.invoiceNo,
        'A-7',
        reason: 'the bill number is the server\'s',
      );
      expect(saved!.amountPaise, 22000);
      expect(saved!.receivedPaise, 22000);
      expect(saved!.isCashSale, isTrue);
      expect(saved!.lines.single.amountPaise, 22000);
      // A typed line is amount-only: no item was created behind the
      // shopkeeper's back (D-049) — `otherWrites` above would have caught a
      // POST /v1/products — and the line carries no product_id.
      expect((body['lines'] as List).single.containsKey('product_id'), isFalse);
    },
  );

  testWidgets(
    'a lost response is retried with the SAME key and a byte-identical body, '
    'so the server replays instead of billing twice',
    (tester) async {
      final rawBodies = <String>[];
      final mock = MockClient((request) async {
        if (request.method == 'GET' && request.url.path == '/v1/customers') {
          return _json(_customers, 200);
        }
        if (request.url.path == '/v1/sales') {
          rawBodies.add(request.body);
          if (rawBodies.length == 1) {
            // The sale reached the server but its response was lost.
            throw http.ClientException('connection reset');
          }
          return _json(
            _saleOut(billNumber: 'A-1', totalPaise: 22000, cashPaise: 22000),
            201,
          );
        }
        return _json({}, 404);
      });

      ActivityEntry? saved;
      await tester.pumpWidget(_screen(client: mock, onSaved: (e) => saved = e));
      await _fillSaleAndOpenReadBack(tester);

      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      // The failure is shown, retry is offered, nothing reported as saved.
      expect(
        find.textContaining('Network se baat nahi ho payi'),
        findsOneWidget,
      );
      expect(saved, isNull);
      expect(rawBodies, hasLength(1));

      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(rawBodies, hasLength(2));
      expect(
        rawBodies[1],
        rawBodies[0],
        reason: 'same key, same occurred_at, same everything',
      );
      expect(saved, isNotNull);
    },
  );

  testWidgets('changed sale cannot replace an unresolved write', (
    tester,
  ) async {
    final keys = <String>[];
    final mock = MockClient((request) async {
      if (request.method == 'GET') return _json(_customers, 200);
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      keys.add(body['idempotency_key'] as String);
      throw http.ClientException('connection reset');
    });

    await tester.pumpWidget(_screen(client: mock, onSaved: (_) {}));
    await _fillSaleAndOpenReadBack(tester);
    await tester.tap(find.text('Confirm & Save'));
    await tester.pumpAndSettle();

    // Back out unchanged and save again: same attempt, same key.
    await tester.tap(find.text('Badlein'));
    await tester.pumpAndSettle();
    await _save(tester);
    await tester.tap(find.text('Confirm & Save'));
    await tester.pumpAndSettle();
    expect(keys, hasLength(2));
    expect(keys[1], keys[0]);

    // Now a ₹10 discount and a ₹10 charge: the total is unchanged, but the
    // body is not. The unresolved sale is replayed; changed details are not sent.
    await tester.tap(find.text('Badlein'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('+ Discount'));
    await tester.tap(find.text('+ Discount'));
    await tester.pumpAndSettle();
    await tester.enterText(_amountField('Discount'), '10');
    await tester.ensureVisible(find.text('+ Additional charge'));
    await tester.tap(find.text('+ Additional charge'));
    await tester.pumpAndSettle();
    await tester.enterText(_amountField('Additional charge'), '10');
    await tester.pumpAndSettle();
    await _save(tester);
    await tester.tap(find.text('Confirm & Save'));
    await tester.pumpAndSettle();

    expect(keys, hasLength(3));
    expect(keys[2], keys[0]);
  });

  testWidgets(
    'fractional quantities go as decimal strings, a charge goes as a line, '
    'and a partly received digital sale leaves the rest as udhaar',
    (tester) async {
      Map<String, dynamic>? body;
      final mock = MockClient((request) async {
        if (request.method == 'GET') return _json(_customers, 200);
        body = jsonDecode(request.body) as Map<String, dynamic>;
        return _json(
          _saleOut(
            billNumber: 'A-2',
            totalPaise: 7000,
            digitalPaise: 2000,
            settlement: 'SPLIT',
          ),
          201,
        );
      });

      ActivityEntry? saved;
      await tester.pumpWidget(_screen(client: mock, onSaved: (e) => saved = e));
      await _pickRajesh(tester);
      // 1.5 kg x ₹40 = ₹60.00, plus a ₹10 charge = ₹70.
      await _addLine(tester, name: 'Chawal', qty: '1.5', rate: '40');
      expect(find.text('₹60.00'), findsOneWidget);
      await tester.ensureVisible(find.text('+ Additional charge'));
      await tester.tap(find.text('+ Additional charge'));
      await tester.pumpAndSettle();
      await tester.enterText(_amountField('Additional charge'), '10');
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byType(Checkbox));
      final receivedField = find.descendant(
        of: find.widgetWithText(Row, 'Received'),
        matching: find.byType(TextField),
      );
      await tester.enterText(receivedField, '20');
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Cash'));
      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Digital / UPI').last);
      await tester.pumpAndSettle();

      await _save(tester);
      expect(find.text('Udhaar (khate mein jayega)'), findsOneWidget);
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(body, isNotNull);
      expect(body!['lines'], [
        {
          'description': 'Chawal',
          'qty_base': '1.500',
          'unit': null,
          'unit_price_paise': 4000,
        },
        {
          'description': kAdditionalChargeLine,
          'qty_base': '1.000',
          'unit': null,
          'unit_price_paise': 1000,
        },
      ]);
      expect(body!['cash_paise'], 0);
      expect(body!['digital_paise'], 2000);
      expect(saved!.balancePaise, 5000);
    },
  );

  testWidgets(
    'a server refusal is shown in Hindi and nothing is reported saved',
    (tester) async {
      final mock = MockClient((request) async {
        if (request.method == 'GET') return _json(_customers, 200);
        return _json({
          'error': {
            'code': 'VALIDATION_FAILED',
            'message_en': 'Some details are not valid.',
            'message_hi': 'कुछ जानकारी सही नहीं है।',
            'details': {'field': 'cash_paise'},
          },
        }, 422);
      });

      ActivityEntry? saved;
      await tester.pumpWidget(_screen(client: mock, onSaved: (e) => saved = e));
      await _fillSaleAndOpenReadBack(tester);
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(find.text('कुछ जानकारी सही नहीं है।'), findsOneWidget);
      expect(saved, isNull);
    },
  );

  testWidgets(
    'Save with no party picked writes nothing and says what is missing',
    (tester) async {
      var writes = 0;
      final mock = MockClient((request) async {
        if (request.method == 'GET') return _json(_customers, 200);
        writes++;
        return _json({}, 500);
      });
      await tester.pumpWidget(_screen(client: mock, onSaved: (_) {}));
      await tester.pumpAndSettle();

      await _save(tester);

      expect(find.textContaining('Party chunein'), findsOneWidget);
      expect(find.text('Yeh save hoga'), findsNothing);
      expect(writes, 0);
    },
  );

  testWidgets(
    'a quantity with more than 3 decimals is refused in the line editor',
    (tester) async {
      final mock = MockClient((request) async => _json(_customers, 200));
      await tester.pumpWidget(_screen(client: mock, onSaved: (_) {}));
      await _pickRajesh(tester);

      await tester.ensureVisible(find.text('+ Add item'));
      await tester.tap(find.text('+ Add item'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Item ka naam'),
        'Cheeni',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Quantity'),
        '1.2345',
      );
      await tester.enterText(find.widgetWithText(TextField, 'Rate (₹)'), '45');
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Item jodein'));
      await tester.pumpAndSettle();

      expect(find.textContaining('3 decimal tak'), findsOneWidget);
    },
  );

  group('items from the server (F3)', () {
    Map<String, dynamic>? saleBody;
    final productPosts = <Map<String, dynamic>>[];

    MockClient server() => MockClient((request) async {
      if (request.method == 'GET' && request.url.path == '/v1/customers') {
        return _json(_customers, 200);
      }
      if (request.method == 'POST' && request.url.path == '/v1/products') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        productPosts.add(body);
        return _json(
          _product(
            'p9',
            body['name'] as String,
            unit: body['unit'] as String,
            price: body['sale_price_paise'] as int,
            stock: '0.000',
          ),
          201,
        );
      }
      if (request.method == 'POST' && request.url.path == '/v1/sales') {
        saleBody = jsonDecode(request.body) as Map<String, dynamic>;
        return _json(
          _saleOut(billNumber: 'A-3', totalPaise: 22000, cashPaise: 22000),
          201,
        );
      }
      return _json({}, 404);
    });

    setUp(() {
      saleBody = null;
      productPosts.clear();
    });

    Future<void> finishAndSave(WidgetTester tester) async {
      await _tickReceivedAll(tester);
      await _save(tester);
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();
    }

    testWidgets(
      'picking an item links the line: its unit, its price, and product_id is sent',
      (tester) async {
        await tester.pumpWidget(
          _screen(
            client: server(),
            products: [
              _product('p1', 'Basmati Rice'),
              _product('p2', 'Chini', price: 4500),
            ],
            onSaved: (_) {},
          ),
        );
        await _pickRajesh(tester);
        await tester.ensureVisible(find.text('+ Add item'));
        await tester.tap(find.text('+ Add item'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, 'Item ka naam'),
          'Bas',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ActionChip, 'Basmati Rice'));
        await tester.pumpAndSettle();

        // The item's price is filled in and its unit is fixed.
        expect(find.widgetWithText(TextField, '110.00'), findsOneWidget);
        expect(
          find.textContaining('bechne par stock kam hoga'),
          findsOneWidget,
        );
        await tester.enterText(find.widgetWithText(TextField, 'Quantity'), '2');
        await tester.pump();
        await tester.tap(find.widgetWithText(ElevatedButton, 'Item jodein'));
        await tester.pumpAndSettle();
        expect(find.text('Items mein nahi'), findsNothing);

        await finishAndSave(tester);
        expect(saleBody!['lines'], [
          {
            'description': 'Basmati Rice',
            'qty_base': '2.000',
            'unit': 'kg',
            'unit_price_paise': 11000,
            'product_id': 'p1',
          },
        ]);
        expect(productPosts, isEmpty);
      },
    );

    testWidgets('typing an item\'s exact name links it too', (tester) async {
      await tester.pumpWidget(
        _screen(
          client: server(),
          products: [_product('p1', 'Basmati Rice')],
          onSaved: (_) {},
        ),
      );
      await _pickRajesh(tester);
      await _addLine(tester, name: '  basmati   rice ', qty: '2', rate: '110');
      await finishAndSave(tester);

      final line = (saleBody!['lines'] as List).single as Map<String, dynamic>;
      expect(line['product_id'], 'p1');
      expect(line['unit'], 'kg', reason: "a linked line is in its item's unit");
    });

    testWidgets('a new name is added to Items only when the box is ticked', (
      tester,
    ) async {
      await tester.pumpWidget(
        _screen(
          client: server(),
          products: [_product('p1', 'Basmati Rice')],
          onSaved: (_) {},
        ),
      );
      await _pickRajesh(tester);
      await tester.ensureVisible(find.text('+ Add item'));
      await tester.tap(find.text('+ Add item'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Item ka naam'),
        'Kesar',
      );
      await tester.enterText(find.widgetWithText(TextField, 'Quantity'), '2');
      await tester.enterText(find.widgetWithText(TextField, 'Rate (₹)'), '110');
      await tester.pump();
      await tester.tap(find.text('Items list mein bhi jodein'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Item jodein'));
      await tester.pumpAndSettle();

      expect(productPosts, hasLength(1));
      expect(productPosts.single['name'], 'Kesar');
      expect(productPosts.single['sale_price_paise'], 11000);
      expect(
        productPosts.single['opening_stock_qty'],
        isNull,
        reason: 'no stock invented',
      );

      await finishAndSave(tester);
      expect(((saleBody!['lines'] as List).single as Map)['product_id'], 'p9');
    });
  });
}
