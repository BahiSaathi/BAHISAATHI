// D-074 / D-075 on screen: the export sheet, what it says, and the PDF item import
// with its check, read-back and retry. Android is stood in for by its channel only.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/daybook_screen.dart';
import 'package:bahisaathi/screens/items_import_screen.dart';
import 'package:bahisaathi/screens/items_screen.dart';
import 'package:bahisaathi/screens/sale_report_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(int status, Map<String, Object?> details) => _json({
      'error': {'code': 'VALIDATION_FAILED', 'message_en': 'x', 'message_hi': 'Galat', 'details': details},
    }, status);

LedgerRepository _repo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

const _channel = MethodChannel('bahisaathi/files');

Map<String, Object?> _row(String name, {int? price, String? stock, bool exists = false}) => {
      'name': name, 'unit': 'kg', 'sale_price_paise': price, 'purchase_price_paise': null,
      'opening_stock_qty': stock, 'exists': exists,
    };

Map<String, Object?> _product(String name) => {
      'id': name, 'name': name, 'unit': 'kg', 'sale_price_paise': 11000, 'purchase_price_paise': 9000,
      'low_stock_qty': null, 'stock_qty': '10.000', 'is_negative': false, 'is_low': false, 'archived': false,
    };

Map<String, Object?> _sale(String id, String customer, int total) => {
      'txn_id': id, 'bill_number': 'A-$id', 'business_date': '2026-12-20', 'occurred_at': '2026-12-20T10:00:00+05:30',
      'customer_id': 'c', 'customer_name': customer, 'settlement': 'CASH', 'subtotal_paise': total,
      'discount_paise': 0, 'total_paise': total, 
      'credit_paise': 0, 'cash_paise': total, 'digital_paise': 0, 'recorded_at': '2026-12-20T10:00:00+05:30', 'note': null,
      'has_lines': true, 'lines': <Object>[],
    };

void main() {
  late List<MethodCall> calls;
  Object? Function(MethodCall call) android = (_) => true;

  setUp(() {
    calls = [];
    android = (call) => call.method == 'pdf' ? Uint8List.fromList([1, 2]) : true;
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return android(call);
    });
  });
  tearDown(() => TestWidgetsFlutterBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null));

  Future<void> show(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(412, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: screen));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.tap(what);
    await tester.pumpAndSettle();
  }

  Widget items(http.Client client, {bool isOwner = true, VoidCallback? onChanged}) {
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    return ItemsScreen(
      ledgerRepository: _repo(client), accessToken: 't', dataVersion: version, isOwner: isOwner,
      onDataChanged: onChanged ?? () {},
    );
  }

  testWidgets('Sale Report PDF holds what is searched for; shared, with no claim it was sent', (tester) async {
    final client = MockClient((_) async => _json([_sale('1', 'Asha', 5000), _sale('2', 'Ravi', 7000)]));
    ActivityEntry? shared;
    await show(tester, SaleReportScreen(
      ledgerRepository: _repo(client), accessToken: 't', onOpenSale: (_) {}, onBack: () {}, onShare: (e) => shared = e,
    ));
    await tester.enterText(find.byType(TextField), 'asha');
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('PDF'));
    await tap(tester, find.text('PDF share karein'));
    expect(calls.map((c) => c.method), ['pdf', 'share']);
    final report = calls.first.arguments as Map;
    expect(report['rows'], hasLength(1));
    expect((report['totals'] as List).first, ['Total sale', '₹50.00', 'strong']);
    expect(report['info'], contains('Party: "asha"'));
    expect((calls.last.arguments as Map)['mime'], 'application/pdf');
    expect(find.byType(SnackBar), findsNothing);

    await tap(tester, find.byTooltip('Share'));
    expect(shared?.id, '1');
  });

  testWidgets('saving an Excel file: said only when written; a closed dialog says nothing; a failure is told',
      (tester) async {
    await show(tester, items(MockClient((_) async => _json([_product('Aata')]))));
    Future<void> save() async {
      await tap(tester, find.byTooltip('Excel'));
      await tap(tester, find.text('Phone mein save karein'));
    }

    android = (_) => null;
    await save();
    expect(calls.single.method, 'save');
    expect((calls.single.arguments as Map)['name'], endsWith('.xlsx'));
    expect(find.byType(SnackBar), findsNothing);

    android = (_) => throw PlatformException(code: 'FAILED');
    await save();
    expect(find.textContaining('File nahi ban payi'), findsOneWidget);

    android = (_) => true;
    await save();
    expect(find.textContaining('Save ho gaya: Items-'), findsOneWidget);
  });

  testWidgets('a Daybook whose entries did not load is not exported', (tester) async {
    final client = MockClient((r) async => r.url.path == '/v1/dashboard/summary'
        ? _json({'total_paise': 1, 'money_in_paise': 1, 'money_out_paise': 0})
        : _error(500, {}));
    await show(tester, DaybookScreen(
      ledgerRepository: _repo(client), accessToken: 't', activityStore: RecentActivityStore(), onBack: () {},
    ));
    await tap(tester, find.byTooltip('PDF'));
    expect(find.textContaining('hisaab load nahi hua'), findsOneWidget);
    expect(calls, isEmpty);
  });

  testWidgets('a helper can export items but is not offered the import', (tester) async {
    await show(tester, items(MockClient((_) async => _json([_product('Aata')])), isOwner: false));
    expect(find.text('Import'), findsNothing);
    await tap(tester, find.byTooltip('PDF'));
    await tap(tester, find.text('Print karein'));
    expect(calls.map((c) => c.method), ['pdf', 'print']);
    expect(jsonEncode((calls.first.arguments as Map)['rows']), isNot(contains('90.00')));
  });

  group('import', () {
    late List<Map<String, dynamic>> sent;
    late List<Object> rows;
    late int added;
    http.Response Function()? refuse;

    setUp(() {
      sent = [];
      added = -1;
      refuse = null;
      rows = [_row('Chini', price: 4500, stock: '25.000'), _row('Namak'), _row('Aata', price: 1, exists: true)];
      android = (_) => Uint8List.fromList(utf8.encode('%PDF-1.4'));
    });

    Future<void> open(WidgetTester tester) async {
      final client = MockClient((r) async {
        final body = jsonDecode(r.body) as Map<String, dynamic>;
        if (r.url.path.endsWith('/read')) {
          expect(utf8.decode(base64Decode(body['pdf_b64'] as String)), '%PDF-1.4');
          return refuse?.call() ?? _json({'items': rows, 'more': 0});
        }
        sent.add(body);
        return refuse?.call() ?? _json({'count': (body['items'] as List).length, 'product_ids': <String>[]}, 201);
      });
      await show(tester, ItemsImportScreen(
        ledgerRepository: _repo(client), accessToken: 't', onSaved: (n) => added = n, onBack: () {},
      ));
      await tap(tester, find.text('PDF chunein'));
    }

    testWidgets('a row with no price blocks it; then read-back, "Haan", and only the new ones are sent', (tester) async {
      await open(tester);
      expect(find.text('PEHLE SE HAI'), findsOneWidget);
      await tap(tester, find.text('2 items jodein'));
      expect(find.text('Sale price likhein'), findsOneWidget);
      expect(sent, isEmpty);

      await tester.enterText(find.widgetWithText(TextField, 'Sale price ₹').last, '20.50');
      await tap(tester, find.text('2 items jodein'));
      expect(find.text('Chini — ₹45.00/kg, stock 25'), findsOneWidget);
      expect(sent, isEmpty, reason: 'nothing before "Haan"');
      await tap(tester, find.text('Nahi'));
      expect(sent, isEmpty);
      await tap(tester, find.text('2 items jodein').last);
      await tap(tester, find.text('Haan, 2 items jodein'));
      expect(added, 2);
      expect(sent.single['items'], [
        {'name': 'Chini', 'unit': 'kg', 'sale_price_paise': 4500, 'purchase_price_paise': null, 'opening_stock_qty': '25.000'},
        {'name': 'Namak', 'unit': 'kg', 'sale_price_paise': 2050, 'purchase_price_paise': null, 'opening_stock_qty': null},
      ]);
    });

    testWidgets('a lost answer is retried with the same key; a changed row gets a new one', (tester) async {
      rows = [_row('Chini', price: 4500)];
      await open(tester);
      Future<void> save() async {
        await tap(tester, find.text('1 items jodein').last);
        await tap(tester, find.text('Haan, 1 items jodein'));
      }

      refuse = () => throw http.ClientException('gone');
      await save();
      expect(find.textContaining('dobara nahi judega'), findsOneWidget);
      await save();
      expect(sent[0], sent[1], reason: 'same key, same times, same rows');

      refuse = () => _error(409, {'reason': 'duplicate', 'field': 'name', 'row': 0});
      await tester.enterText(find.widgetWithText(TextField, 'Item ka naam'), 'Cheeni');
      await save();
      expect(sent[2]['idempotency_key'], isNot(sent[0]['idempotency_key']));
      expect(find.text('Is naam ka item pehle se hai'), findsOneWidget, reason: 'on the row the server named');
      expect(find.textContaining('Koi item nahi juda'), findsOneWidget);
      expect(added, -1);
    });

    testWidgets('the same name twice, and a row taken out with ✕', (tester) async {
      rows = [_row('Chini', price: 4500), _row('chini', price: 4600)];
      await open(tester);
      await tap(tester, find.text('2 items jodein'));
      expect(find.text('Yeh naam is list mein do baar hai'), findsOneWidget);
      await tap(tester, find.byTooltip('Yeh item mat jodein').last);
      await tap(tester, find.text('1 items jodein'));
      await tap(tester, find.text('Haan, 1 items jodein'));
      expect(added, 1);
    });

    testWidgets('what went wrong is said plainly, and a too-big PDF is never uploaded', (tester) async {
      refuse = () => _error(422, {'reason': 'not_pdf'});
      await open(tester);
      expect(find.textContaining('Yeh PDF file nahi hai'), findsOneWidget);
      refuse = () => _error(422, {'reason': 'llm_not_configured'});
      await tap(tester, find.text('PDF chunein'));
      expect(find.textContaining('chalu nahi hai'), findsOneWidget);
      android = (_) => Uint8List(5 * 1024 * 1024 + 1);
      await tap(tester, find.text('PDF chunein'));
      expect(find.textContaining('5 MB se badi'), findsOneWidget);
    });
  });
}
