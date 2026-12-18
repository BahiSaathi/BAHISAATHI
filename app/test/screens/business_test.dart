// F6: business details live on the server, versioned (D-052). The owner
// edits, a helper reads; an invoice prints the details its bill was issued
// with, never today's. MockClient + in-memory storage only (CLAUDE.md rule
// 10); bodies match backend schemas.py.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/business_profile_store.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/business_details_screen.dart';
import 'package:bahisaathi/screens/invoice_preview_screen.dart';
import 'package:bahisaathi/screens/more_tab.dart';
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

Map<String, Object?> _profile({
  int version = 2,
  String address = 'Shop 4, Station Road',
  String city = 'Pune',
  String state = 'Maharashtra',
  String? gstin = '27AAPFU0939F1ZV',
}) =>
    {
      'version': version,
      'business_name': 'Gupta Kirana Store',
      'owner_name': 'Ramesh Gupta',
      'business_type': 'Kirana / General store',
      'phone1': '+919876543210',
      'phone2': null,
      'email': null,
      'address_line': address,
      'city': city,
      'state': state,
      'pin_code': '411001',
      'licence_no': null,
      'gstin': gstin,
      'updated_at': '2026-11-29T10:00:00+00:00',
    };

LedgerRepository _repo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pumpForm(WidgetTester tester, http.Client client, {required bool isOwner}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: BusinessDetailsForm(
        profile: BusinessProfileStore(),
        ledgerRepository: _repo(client),
        accessToken: 't',
        isOwner: isOwner,
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the owner edits the server copy: one signed POST of the cleaned details', (tester) async {
    _tallSurface(tester);
    Map<String, dynamic>? body;
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(request.headers.keys.any((h) => h.toLowerCase() == 'x-device-assertion'), isTrue,
            reason: 'device-signed');
        return _json(_profile(version: 3, city: 'Mumbai'), 201);
      }
      return _json(_profile(), 200);
    });
    await _pumpForm(tester, client, isOwner: true);

    expect(find.widgetWithText(TextField, 'Gupta Kirana Store'), findsOneWidget);
    expect(find.widgetWithText(TextField, '9876543210'), findsOneWidget, reason: 'shown without +91');
    await tester.enterText(find.widgetWithText(TextField, 'Pune'), 'Mumbai');
    await tester.enterText(find.widgetWithText(TextField, '27AAPFU0939F1ZV'), '27aapfu0939f1zv');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(body!['base_version'], 2, reason: 'the version the form was filled from');
    expect(body!['city'], 'Mumbai');
    expect(body!['gstin'], '27AAPFU0939F1ZV');
    expect(body!['phone1'], '9876543210');
    expect(body!['state'], 'Maharashtra');
    expect(body!['email'], isNull, reason: 'empty means not set');
    expect(body!.containsKey('tenant_id'), isFalse, reason: 'the shop comes from the session');
  });

  testWidgets('a helper sees the details read-only and nothing can be sent', (tester) async {
    _tallSurface(tester);
    var posts = 0;
    final client = MockClient((request) async {
      if (request.method == 'POST') posts++;
      return _json(_profile(), 200);
    });
    await _pumpForm(tester, client, isOwner: false);

    expect(find.text('Sirf owner yeh details badal sakte hain.'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(find.text('Choose'), findsNothing);
    expect(posts, 0);
  });

  testWidgets('a field the server refuses is named in plain words; a bad PIN never leaves the phone',
      (tester) async {
    _tallSurface(tester);
    var posts = 0;
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        posts++;
        return _json({
          'error': {
            'code': 'VALIDATION_FAILED',
            'message_en': 'Some details are not valid.',
            'message_hi': 'कुछ जानकारी सही नहीं है।',
            'details': {'field': 'gstin'},
          },
        }, 422);
      }
      return _json(_profile(), 200);
    });
    await _pumpForm(tester, client, isOwner: true);

    await tester.enterText(find.widgetWithText(TextField, '411001'), '011001');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('PIN code 6 digit ka hota hai, 0 se shuru nahi'), findsOneWidget);
    expect(posts, 0);

    await tester.enterText(find.widgetWithText(TextField, '011001'), '411001');
    await tester.enterText(find.widgetWithText(TextField, '27AAPFU0939F1ZV'), '27AAPFU0939F1ZW');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(posts, 1);
    expect(find.textContaining('GSTIN sahi nahi hai'), findsOneWidget);
  });

  testWidgets('a save from stale details is refused: the newer details load and nothing is overwritten',
      (tester) async {
    _tallSurface(tester);
    var posts = 0;
    var saved = false;
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        posts++;
        return _json({
          'error': {
            'code': 'STALE_VERSION',
            'message_en': 'These details were changed from another phone.',
            'message_hi': 'यह जानकारी दूसरे फ़ोन से बदली गई है।',
            'details': {'field': 'base_version', 'current_version': 3},
          },
        }, 409);
      }
      // Another phone saved version 3 (Nashik) after this form first loaded.
      return _json(posts == 0 && !saved ? _profile() : _profile(version: 3, city: 'Nashik'), 200);
    });
    await _pumpForm(tester, client, isOwner: true);
    saved = true; // every later GET sees version 3
    await tester.enterText(find.widgetWithText(TextField, 'Pune'), 'Mumbai');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(posts, 1);
    expect(find.textContaining('doosre phone se badli gayi'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Nashik'), findsOneWidget, reason: 'refilled from version 3');
  });

  testWidgets('a schema-level refusal still names the field', (tester) async {
    _tallSurface(tester);
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        return _json({
          'error': {
            'code': 'VALIDATION_FAILED',
            'message_en': 'Some details are not valid.',
            'message_hi': 'कुछ जानकारी सही नहीं है।',
            'details': {
              'fields': [
                {'field': 'address_line', 'type': 'string_too_long'},
              ],
            },
          },
        }, 422);
      }
      return _json(_profile(), 200);
    });
    await _pumpForm(tester, client, isOwner: true);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Address bahut lamba hai'), findsOneWidget);
  });

  testWidgets('More says plainly when the details could not be loaded', (tester) async {
    _tallSurface(tester);
    final store = BusinessProfileStore();
    await store.load(_repo(MockClient((_) async => throw http.ClientException('offline'))), 't');
    await tester.pumpWidget(MaterialApp(
      home: MoreTab(
        profile: store,
        onBusinessDetails: () {},
        onDaybook: () {},
        onSaleReport: () {},
        onHelp: () {},
        onSignOut: () async {},
      ),
    ));
    expect(find.textContaining('Details load nahi hui'), findsOneWidget);
    expect(find.text('Business details bharein'), findsNothing, reason: 'they may well exist');
  });

  testWidgets('an entry with no details of its own prints the current ones', (tester) async {
    _tallSurface(tester);
    final store = BusinessProfileStore()..apply(BusinessProfileRecord.fromJson(_profile(version: 5)));
    await tester.pumpWidget(MaterialApp(
      home: InvoicePreviewScreen(
        entry: ActivityEntry(
          id: 'x',
          kind: 'SALE',
          partyName: 'Walk-in',
          amountPaise: 100,
          businessDate: '2026-11-28',
          createdAt: DateTime(2026, 11, 28),
          postedToLedger: true,
        ),
        profile: store,
        onDone: () {},
        onNewSale: () {},
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('GSTIN: 27AAPFU0939F1ZV'), findsWidgets);
  });

  testWidgets('a failed load is shown with a retry, never as blank details', (tester) async {
    _tallSurface(tester);
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      // Offline: the request and the one automatic resend of a dropped GET
      // (stale-connection fix, 19 Dec 2026) both fail; the tap then succeeds.
      if (calls <= 2) throw http.ClientException('offline');
      return _json(_profile(), 200);
    });
    await _pumpForm(tester, client, isOwner: true);
    expect(find.text('Business details load nahi hui.'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    await tester.tap(find.text('Dobara koshish karein'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Gupta Kirana Store'), findsOneWidget);
    expect(calls, 3, reason: 'two failed attempts, then the tapped retry');
  });

  testWidgets("an invoice prints the details its bill was issued with, not today's", (tester) async {
    _tallSurface(tester);
    final store = BusinessProfileStore()
      ..apply(BusinessProfileRecord.fromJson(
          _profile(version: 5, address: 'New shop, MG Road', city: 'Delhi', state: 'Delhi', gstin: null)));
    final billed = BusinessProfileRecord.fromJson(_profile(version: 2));
    await tester.pumpWidget(MaterialApp(
      home: InvoicePreviewScreen(
        entry: ActivityEntry(
          id: 's1',
          kind: 'SALE',
          partyName: 'Sunita',
          amountPaise: 99000,
          receivedPaise: 99000,
          invoiceNo: 'A-3',
          businessDate: '2026-11-28',
          createdAt: DateTime(2026, 11, 28, 17, 52),
          postedToLedger: true,
          business: billed,
        ),
        profile: store,
        onDone: () {},
        onNewSale: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('Shop 4, Station Road, Pune, Maharashtra 411001'), findsWidgets);
    expect(find.textContaining('GSTIN: 27AAPFU0939F1ZV'), findsWidgets);
    expect(find.textContaining('MG Road'), findsNothing, reason: "today's address is not on an old bill");
    expect(find.textContaining('Phone no.: 9876543210'), findsWidgets);
  });

  test('a sale from the server carries its business details', () {
    final sale = SaleRecord.fromJson({
      'txn_id': 't', 'bill_number': 'A-1', 'customer_id': null, 'customer_name': null,
      'total_paise': 100, 'discount_paise': 0, 'cash_paise': 100, 'digital_paise': 0,
      'credit_paise': 0, 'settlement': 'CASH', 'has_lines': true, 'note': null,
      'occurred_at': '2026-11-28T10:00:00+00:00', 'business_date': '2026-11-28',
      'recorded_at': '2026-11-28T10:00:00+00:00', 'lines': <Object>[],
      'customer_balance_paise': null, 'business': _profile(version: 4),
    });
    expect(ActivityEntry.fromSale(sale).business?.version, 4);
  });
}
