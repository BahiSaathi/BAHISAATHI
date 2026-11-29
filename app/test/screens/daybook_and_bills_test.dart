// F2: the Daybook and Bills read every real entry from the server
// (`GET /v1/transactions`), so they show the same thing after an app restart.
// The only device-side entries are bill types with no backend (LOCAL chip).
// MockClient + in-memory storage only (CLAUDE.md rule 10); every mocked body
// matches `TransactionOut` in backend/src/bahisaathi/api/schemas.py.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/business_date.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/core/supplier_store.dart';
import 'package:bahisaathi/screens/bills_tab.dart';
import 'package:bahisaathi/screens/daybook_screen.dart';
import 'package:bahisaathi/screens/parties_tab.dart';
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

Map<String, Object?> _txn({
  required String id,
  required String kind,
  required String day,
  required String at,
  String? party,
  String? bill,
  bool hasLines = false,
  String? settlement,
  String? method,
  required int total,
  int moneyIn = 0,
  int udhaar = 0,
}) =>
    {
      'txn_id': id,
      'kind': kind,
      'business_date': day,
      'occurred_at': at,
      'recorded_at': at,
      'party_id': party == null ? null : 'p-$party',
      'party_name': party,
      'bill_number': bill,
      'has_lines': hasLines,
      'settlement': settlement,
      'method': method,
      'total_paise': total,
      'money_in_paise': moneyIn,
      'money_out_paise': 0,
      'udhaar_change_paise': udhaar,
      'note': null,
    };

/// One day's book as the server would return it: an opening balance, an
/// itemised split sale, a payment.
List<Map<String, Object?>> _day(String day) => [
      _txn(id: 't3', kind: 'PAYMENT_IN', day: day, at: '${day}T12:00:00+00:00', party: 'Ramesh',
          method: 'DIGITAL', total: 3000, moneyIn: 3000, udhaar: -3000),
      _txn(id: 't2', kind: 'SALE', day: day, at: '${day}T10:00:00+00:00', party: 'Ramesh', bill: 'A-1',
          hasLines: true, settlement: 'SPLIT', total: 15000, moneyIn: 9000, udhaar: 6000),
      _txn(id: 't1', kind: 'OPENING', day: day, at: '${day}T09:00:00+00:00', party: 'Ramesh',
          total: 7000, udhaar: 7000),
    ];

LedgerRepository _repo(http.Client client) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  final today = businessDateNowIst();

  group('Daybook', () {
    late List<Uri> requested;

    MockClient server({bool failEntries = false}) => MockClient((request) async {
          requested.add(request.url);
          if (request.url.path == '/v1/dashboard/summary') {
            return _json({'total_paise': 15000, 'money_in_paise': 12000, 'money_out_paise': 0}, 200);
          }
          if (request.url.path == '/v1/transactions') {
            if (failEntries) return _json({'error': {'code': 'INTERNAL'}}, 500);
            return _json(_day(request.url.queryParameters['from']!), 200);
          }
          return http.Response('not found', 404);
        });

    Future<void> pumpDaybook(WidgetTester tester, http.Client client, RecentActivityStore store) async {
      await tester.pumpWidget(MaterialApp(
        home: DaybookScreen(
          ledgerRepository: _repo(client),
          accessToken: 'token-123',
          activityStore: store,
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
    }

    setUp(() => requested = []);

    testWidgets('shows every server entry for the day, the opening balance labelled', (tester) async {
      _tallSurface(tester);
      await pumpDaybook(tester, server(), RecentActivityStore());

      final call = requested.singleWhere((u) => u.path == '/v1/transactions');
      expect(call.queryParameters['from'], today);
      expect(call.queryParameters['to'], today);

      expect(find.text('PAYMENT IN'), findsOneWidget);
      expect(find.text('SALE'), findsOneWidget);
      expect(find.text('OPENING BALANCE'), findsOneWidget);
      // Server paise shown as rupees: the payment (3000 paise) as money in, and
      // the sale's money in (9000) — what was received — beside its 15000 total.
      expect(find.text('₹30.00'), findsWidgets);
      expect(find.text('₹90.00'), findsOneWidget);
      expect(find.text('₹70.00'), findsOneWidget, reason: 'the opening balance amount');
      expect(find.text('Sales'), findsOneWidget);
      expect(find.text('LOCAL'), findsNothing);
      expect(find.textContaining('Totals aur entries server se hain.'), findsOneWidget);
    });

    testWidgets('after an app restart (fresh screen, empty local store) the book is identical',
        (tester) async {
      _tallSurface(tester);
      await pumpDaybook(tester, server(), RecentActivityStore());
      final before = tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList();

      // A restart: everything device-side is gone.
      await tester.pumpWidget(const SizedBox());
      await pumpDaybook(tester, server(), RecentActivityStore());
      final after = tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList();

      expect(after, before);
      expect(find.text('PAYMENT IN'), findsOneWidget, reason: 'the payment is no longer session-only');
    });

    testWidgets('a backend-less bill from this session shows alongside, marked LOCAL', (tester) async {
      _tallSurface(tester);
      final store = RecentActivityStore()
        ..add(ActivityEntry(
          id: 'local-1',
          kind: 'EXPENSE',
          partyName: 'Bijli bill',
          amountPaise: 50000,
          businessDate: today,
          createdAt: DateTime.now(),
          postedToLedger: false,
        ));
      await pumpDaybook(tester, server(), store);

      expect(find.text('EXPENSE'), findsOneWidget);
      expect(find.text('LOCAL'), findsOneWidget);
      expect(find.text('PAYMENT IN'), findsOneWidget);
      expect(find.textContaining('LOCAL wale bill'), findsOneWidget);
    });

    testWidgets('a day longer than the list cap says the list is cut short', (tester) async {
      _tallSurface(tester);
      final client = MockClient((request) async {
        if (request.url.path == '/v1/dashboard/summary') {
          return _json({'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0}, 200);
        }
        final day = request.url.queryParameters['from']!;
        return _json([
          for (var i = 0; i < 500; i++)
            _txn(id: 'p$i', kind: 'PAYMENT_IN', day: day, at: '${day}T10:00:00+00:00', party: 'P$i',
                method: 'CASH', total: 100, moneyIn: 100, udhaar: -100),
        ], 200);
      });
      await pumpDaybook(tester, client, RecentActivityStore());

      expect(find.textContaining('sabse naye 500 entries dikh rahi hain'), findsOneWidget);
      expect(find.textContaining('totals poore din ke hain'), findsOneWidget);
    });

    testWidgets('if the entries cannot load, it says so instead of showing an empty day', (tester) async {
      _tallSurface(tester);
      await pumpDaybook(tester, server(failEntries: true), RecentActivityStore());

      expect(find.text('Is din ki entries load nahi hui.'), findsOneWidget);
      expect(find.text('Is din ki koi entry nahi mili.'), findsOneWidget);
    });
  });

  group('Parties', () {
    // Regression: the refresh after a write used an arrow `setState(() => _f = future)`,
    // which returns the Future from setState's callback — Flutter rejects that.
    testWidgets('re-fetches customers after a write without an error', (tester) async {
      _tallSurface(tester);
      var calls = 0;
      final client = MockClient((request) async {
        if (request.url.path == '/v1/customers') {
          calls++;
          return _json([
            {'id': 'c1', 'name': 'Ramesh', 'phone': null, 'balance_paise': calls == 1 ? 7000 : 4000},
          ], 200);
        }
        return http.Response('not found', 404);
      });
      final dataVersion = ValueNotifier(0);
      addTearDown(dataVersion.dispose);

      await tester.pumpWidget(MaterialApp(
        home: PartiesTab(
          ledgerRepository: _repo(client),
          accessToken: 'token-123',
          supplierStore: SupplierStore(),
          dataVersion: dataVersion,
          onSelectCustomer: (_) {},
          onAddParty: (_) {},
          onAddNewSale: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('70.00'), findsWidgets);

      dataVersion.value++;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(calls, 2);
      expect(find.textContaining('40.00'), findsWidgets, reason: 'the balance after a payment');
      expect(find.textContaining('70.00'), findsNothing, reason: 'no stale balance left');
    });
  });

  group('Bills', () {
    testWidgets("today's sales is the server's full-day figure even when the list is cut short",
        (tester) async {
      _tallSurface(tester);
      final client = MockClient((request) async {
        if (request.url.path == '/v1/dashboard/summary') {
          // The whole day: far more than the 100 entries the list shows.
          return _json({'total_paise': 999900, 'money_in_paise': 0, 'money_out_paise': 0}, 200);
        }
        return _json([
          for (var i = 0; i < 100; i++)
            _txn(id: 's$i', kind: 'SALE', day: today, at: '${today}T10:00:00+00:00', settlement: 'CASH',
                total: 100, moneyIn: 100),
        ], 200);
      });
      await tester.pumpWidget(MaterialApp(
        home: BillsTab(
          ledgerRepository: _repo(client),
          accessToken: 'token-123',
          dataVersion: ValueNotifier(0),
          activityStore: RecentActivityStore(),
          onCreateBill: () {},
          onOpenSale: (_) {},
          onSaleReport: () {},
        ),
      ));
      await tester.pumpAndSettle();

      // Summing the 100 listed sales would say ₹100.00 — a silent understatement.
      expect(
        find.descendant(of: find.widgetWithText(Row, "TODAY'S SALES"), matching: find.text('₹9999.00')),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.textContaining('sabse naye 100 entries'),
        600,
        scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first,
      );
      expect(find.textContaining('sabse naye 100 entries'), findsOneWidget);
    });


    testWidgets('lists server payments and sales, today\'s sales only from SALE entries, '
        'and re-fetches after a write', (tester) async {
      _tallSurface(tester);
      var calls = 0;
      final limits = <String?>[];
      final summaryDates = <String?>[];
      final client = MockClient((request) async {
        if (request.url.path == '/v1/dashboard/summary') {
          summaryDates.add(request.url.queryParameters['business_date']);
          return _json({'total_paise': 15000, 'money_in_paise': 12000, 'money_out_paise': 0}, 200);
        }
        if (request.url.path == '/v1/transactions') {
          calls++;
          limits.add(request.url.queryParameters['limit']);
          final book = _day(today);
          if (calls > 1) {
            book.insert(
              0,
              _txn(id: 't4', kind: 'PAYMENT_IN', day: today, at: '${today}T13:00:00+00:00',
                  party: 'Sunita', method: 'CASH', total: 2000, moneyIn: 2000, udhaar: -2000),
            );
          }
          return _json(book, 200);
        }
        return http.Response('not found', 404);
      });
      final dataVersion = ValueNotifier(0);
      addTearDown(dataVersion.dispose);
      String? opened;

      await tester.pumpWidget(MaterialApp(
        home: BillsTab(
          ledgerRepository: _repo(client),
          accessToken: 'token-123',
          dataVersion: dataVersion,
          activityStore: RecentActivityStore(),
          onCreateBill: () {},
          onOpenSale: (id) => opened = id,
          onSaleReport: () {},
        ),
      ));
      await tester.pumpAndSettle();

      // Today's sales: the SALE (15000) only, not the payment (3000) or the opening.
      expect(
        find.descendant(of: find.widgetWithText(Row, "TODAY'S SALES"), matching: find.text('₹150.00')),
        findsOneWidget,
      );
      expect(find.text('PAYMENT IN'), findsOneWidget);
      expect(find.text('#A-1'), findsOneWidget);
      expect(find.text('Sunita'), findsNothing);

      await tester.tap(find.text('Pdf'));
      expect(opened, 't2', reason: 'an itemised sale opens its invoice by txn id');

      dataVersion.value++;
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(limits, ['100', '100']);
      expect(summaryDates, [today, today], reason: "the header re-reads today's server total too");
      expect(find.text('Sunita'), findsOneWidget, reason: 'a payment recorded elsewhere appears after refetch');
    });
  });
}
