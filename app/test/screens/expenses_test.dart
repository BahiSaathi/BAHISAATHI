// F5: expenses are server-backed and owner only (D-051). Every write is read
// back first and keeps its idempotency key across a retry; the list's total is
// the server's summary of the whole filter, never a sum of the loaded rows.
// MockClient + in-memory storage only (CLAUDE.md rule 10); bodies match
// backend schemas.py.

import 'dart:async';
import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/business_date.dart';
import 'package:bahisaathi/core/business_profile_store.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/daybook_screen.dart';
import 'package:bahisaathi/screens/expense_screen.dart';
import 'package:bahisaathi/screens/expenses_screen.dart';
import 'package:bahisaathi/screens/more_tab.dart';
import 'package:bahisaathi/widgets/create_bill_sheet.dart';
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

const _categories = [
  {'id': 'c-rent', 'name': 'Rent', 'builtin_code': 'RENT'},
  {'id': 'c-light', 'name': 'Electricity', 'builtin_code': 'ELECTRICITY'},
  {'id': 'c-misc', 'name': 'Miscellaneous', 'builtin_code': 'MISC'},
];

Map<String, Object?> _expenseOut({String id = 'e1', int amount = 123450, String method = 'DIGITAL'}) => {
      'txn_id': id,
      'category_id': 'c-light',
      'category_name': 'Electricity',
      'amount_paise': amount,
      'method': method,
      'reference': 'BSES-11',
      'note': 'November bill',
      'occurred_at': '2026-11-28T10:00:00+00:00',
      'business_date': '2026-11-28',
      'recorded_at': '2026-11-28T10:00:00+00:00',
    };

Map<String, Object?> _page({required List<Map<String, Object?>> items, String? next, int total = 0, int count = 0}) => {
      'items': items,
      'next_cursor': next,
      'summary': {
        'total_paise': total,
        'count': count,
        'cash_paise': 0,
        'digital_paise': total,
        'by_category': [
          {'category_id': 'c-light', 'name': 'Electricity', 'total_paise': total, 'count': count},
        ],
      },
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

void main() {
  group('Expense form', () {
    late List<Map<String, dynamic>> posts;
    late List<String> paths;

    MockClient server({bool loseFirst = false, bool refuseFirst = false}) => MockClient((request) async {
          paths.add('${request.method} ${request.url.path}');
          if (request.method == 'GET' && request.url.path == '/v1/expense-categories') {
            return _json(_categories, 200);
          }
          if (request.method == 'POST' && request.url.path == '/v1/expenses') {
            posts.add(jsonDecode(request.body) as Map<String, dynamic>);
            if (loseFirst && posts.length == 1) throw http.ClientException('connection reset');
            if (refuseFirst && posts.length == 1) {
              // The server answered: nothing was recorded.
              return _json({
                'error': {
                  'code': 'IDEMPOTENCY_CONFLICT',
                  'message_en': 'Conflict.',
                  'message_hi': 'Yeh entry pehle alag rashi se bheji gayi thi.',
                  'details': <String, Object?>{},
                },
              }, 409);
            }
            return _json(_expenseOut(), 201);
          }
          if (request.method == 'POST' && request.url.path == '/v1/expense-categories') {
            posts.add(jsonDecode(request.body) as Map<String, dynamic>);
            // 200: a category with that name already existed and is returned.
            return _json({'id': 'c-chai', 'name': 'Chai', 'builtin_code': null}, 200);
          }
          return _json({}, 404);
        });

    setUp(() {
      posts = [];
      paths = [];
    });

    testWidgets('a helper is told it is owner-only, and nothing is even fetched', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server()),
          accessToken: 't',
          isOwner: false,
          onSaved: (_) {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Kharcha sirf owner likh sakte hain.'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(paths, isEmpty);
    });

    testWidgets('is one POST, read back first, with the key kept across a lost response', (tester) async {
      _tallSurface(tester);
      ExpenseRecord? saved;
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server(loseFirst: true)),
          accessToken: 't',
          isOwner: true,
          onSaved: (e) => saved = e,
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Electricity'));
      await tester.pump();
      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), '1234.50');
      await tester.tap(find.text('Digital / UPI'));
      await tester.pump();
      await tester.enterText(find.widgetWithText(TextField, 'Description — optional'), 'November bill');
      await tester.enterText(find.widgetWithText(TextField, 'Reference / bill no. — optional'), 'BSES-11');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Yeh kharcha save hoga'), findsOneWidget);
      expect(find.textContaining('Electricity: ₹1234.50'), findsOneWidget);
      expect(find.textContaining('Digital / UPI se diya'), findsOneWidget);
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
      expect(posts[1]['idempotency_key'], posts[0]['idempotency_key'], reason: 'a retry is a replay');
      expect(posts[1]['occurred_at'], posts[0]['occurred_at']);
      final body = posts[0];
      expect(body['category_id'], 'c-light');
      expect(body['amount_paise'], 123450);
      expect(body['amount_paise'], isA<int>(), reason: 'integer paise, never a float');
      expect(body['method'], 'DIGITAL');
      expect((body['note'], body['reference']), ('November bill', 'BSES-11'));
      expect(body['business_date'], businessDateNowIst());
      expect(saved!.txnId, 'e1');
    });

    Future<void> saveRent(WidgetTester tester, String amount) async {
      await tester.tap(find.text('Rent'));
      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), amount);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('after a refusal the server answered, an edit is a new attempt with a new key',
        (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server(refuseFirst: true)),
          accessToken: 't',
          isOwner: true,
          onSaved: (_) {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await saveRent(tester, '5000');
      expect(find.text('Yeh entry pehle alag rashi se bheji gayi thi.'), findsOneWidget);

      // A note-only change is a different expense too: it must get its own key.
      await tester.enterText(find.widgetWithText(TextField, 'Description — optional'), 'December');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(posts, hasLength(2));
      expect(posts[1]['idempotency_key'], isNot(posts[0]['idempotency_key']));
      expect((posts[1]['amount_paise'], posts[1]['note']), (500000, 'December'));
    });

    testWidgets('after a lost response the form is locked, so the retry is the same attempt',
        (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server(loseFirst: true)),
          accessToken: 't',
          isOwner: true,
          onSaved: (_) {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await saveRent(tester, '5000');
      expect(find.textContaining('pata nahi kharcha save hua ya nahi'), findsOneWidget);

      // Trying to edit changes nothing: the fields and chips are locked.
      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), '6000');
      await tester.tap(find.text('Electricity'));
      await tester.tap(find.text('Digital / UPI'));
      await tester.pump();
      expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Rent')).selected, isTrue);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pumpAndSettle();

      expect(posts, hasLength(2));
      expect(posts[1]['idempotency_key'], posts[0]['idempotency_key']);
      expect((posts[1]['amount_paise'], posts[1]['category_id'], posts[1]['method']),
          (500000, 'c-rent', 'CASH'));
    });

    testWidgets('back is held while a save is in flight', (tester) async {
      _tallSurface(tester);
      final reply = Completer<http.Response>();
      var backs = 0;
      final client = MockClient((request) async {
        if (request.method == 'GET') return _json(_categories, 200);
        return reply.future;
      });
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          isOwner: true,
          onSaved: (_) {},
          onBack: () => backs++,
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rent'));
      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), '100');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm & Save'));
      await tester.pump();
      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      expect(backs, 0, reason: 'leaving mid-save would drop the result');
      reply.complete(_json(_expenseOut(), 201));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Back'));
      expect(backs, 1);
    });

    testWidgets('no category or a bad amount is refused on screen and nothing is sent', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server()),
          accessToken: 't',
          isOwner: true,
          onSaved: (_) {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), '500');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Kis cheez ka kharcha — category chunein'), findsOneWidget);

      await tester.tap(find.text('Rent'));
      for (final bad in ['0', '-5', '12.345', 'abc']) {
        await tester.enterText(find.widgetWithText(TextField, 'Rashi (₹)'), bad);
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(find.text('Sahi rashi likhein, jaise 500 ya 500.50'), findsOneWidget, reason: bad);
      }
      expect(find.text('Yeh kharcha save hoga'), findsNothing);
      expect(posts, isEmpty);
    });

    testWidgets('the owner adds a category on the server and it is selected', (tester) async {
      _tallSurface(tester);
      await tester.pumpWidget(MaterialApp(
        home: ExpenseScreen(
          ledgerRepository: _repo(server()),
          accessToken: 't',
          isOwner: true,
          onSaved: (_) {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Naya'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Chai');
      await tester.tap(find.text('Jodein'));
      await tester.pumpAndSettle();

      expect(posts, [
        {'name': 'Chai'},
      ]);
      final chip = tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Chai'));
      expect(chip.selected, isTrue);
    });
  });

  group('Expense list', () {
    testWidgets('shows the server total, pages with the cursor, and refetches on a filter', (tester) async {
      _tallSurface(tester);
      final queries = <Map<String, String>>[];
      final client = MockClient((request) async {
        if (request.url.path == '/v1/expense-categories') return _json(_categories, 200);
        queries.add(request.url.queryParameters);
        if (request.url.queryParameters['cursor'] == 'CUR1') {
          return _json(_page(items: [_expenseOut(id: 'e2', amount: 50)], total: 999999, count: 2), 200);
        }
        return _json(_page(items: [_expenseOut()], next: 'CUR1', total: 999999, count: 2), 200);
      });
      await tester.pumpWidget(MaterialApp(
        home: ExpensesScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          dataVersion: ValueNotifier(0),
          onAddExpense: () {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('expense-total'))).data,
        '₹9999.99',
        reason: 'the summary of the whole filter, not the one row loaded',
      );
      final today = istCalendarToday();
      expect(queries.first['from'], formatBusinessDate(DateTime.utc(today.year, today.month, 1)));
      expect(queries.first['to'], formatBusinessDate(today));
      expect(find.text('Aur dikhayein (1 / 2)'), findsOneWidget);

      await tester.tap(find.text('Aur dikhayein (1 / 2)'));
      await tester.pumpAndSettle();
      expect(queries.last['cursor'], 'CUR1');
      expect(find.text('₹0.50'), findsOneWidget);
      expect(find.textContaining('Aur dikhayein'), findsNothing);

      await tester.tap(find.widgetWithText(ChoiceChip, 'Sab'));
      await tester.pumpAndSettle();
      expect(queries.last.containsKey('from'), isFalse);
      expect(queries.last.containsKey('cursor'), isFalse, reason: 'a new filter starts again');
    });

    testWidgets('the list reloads when data changes elsewhere', (tester) async {
      _tallSurface(tester);
      var loads = 0;
      final version = ValueNotifier(0);
      final client = MockClient((request) async {
        if (request.url.path == '/v1/expense-categories') return _json(_categories, 200);
        loads++;
        return _json(_page(items: [_expenseOut()], total: 123450 * loads, count: loads), 200);
      });
      await tester.pumpWidget(MaterialApp(
        home: ExpensesScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          dataVersion: version,
          onAddExpense: () {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      version.value++;
      await tester.pumpAndSettle();
      expect(loads, 2);
      expect(tester.widget<Text>(find.byKey(const Key('expense-total'))).data, '₹2469.00');
    });

    testWidgets('a refused or failed load is shown, with a retry', (tester) async {
      _tallSurface(tester);
      var calls = 0;
      final client = MockClient((request) async {
        if (request.url.path == '/v1/expense-categories') return _json(_categories, 200);
        calls++;
        if (calls == 1) {
          return _json({
            'error': {
              'code': 'FORBIDDEN',
              'message_en': 'Not allowed.',
              'message_hi': 'Iski anumati nahi hai.',
              'details': {'required_role': 'OWNER'},
            },
          }, 403);
        }
        return _json(_page(items: const [], total: 0, count: 0), 200);
      });
      await tester.pumpWidget(MaterialApp(
        home: ExpensesScreen(
          ledgerRepository: _repo(client),
          accessToken: 't',
          dataVersion: ValueNotifier(0),
          onAddExpense: () {},
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Iski anumati nahi hai.'), findsOneWidget);
      await tester.tap(find.text('Dobara koshish karein'));
      await tester.pumpAndSettle();
      expect(find.text('Is filter mein koi kharcha nahi.'), findsOneWidget);
    });
  });

  Future<void> openBillSheet(WidgetTester tester, {required bool isOwner}) async {
    _tallSurface(tester);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showCreateBillSheet(context, isOwner: isOwner),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('Create New Bill hides Expense from a helper', (tester) async {
    await openBillSheet(tester, isOwner: false);
    expect(find.text('Expense'), findsNothing);
    expect(find.text('Purchase Invoice'), findsOneWidget);
  });

  testWidgets('Create New Bill shows Expense to the owner', (tester) async {
    await openBillSheet(tester, isOwner: true);
    expect(find.text('Expense'), findsOneWidget);
  });

  testWidgets('More shows Kharche only when an expense list is offered (owner)', (tester) async {
    _tallSurface(tester);
    Future<void> pump({VoidCallback? onExpenses}) => tester.pumpWidget(MaterialApp(
          home: MoreTab(
            profile: BusinessProfileStore(),
            onBusinessDetails: () {},
            onDaybook: () {},
            onSaleReport: () {},
            onExpenses: onExpenses,
            onHelp: () {},
            onSignOut: () async {},
          ),
        ));
    await pump();
    expect(find.text('Kharche (Expenses)'), findsNothing);
    var opened = false;
    await pump(onExpenses: () => opened = true);
    await tester.tap(find.text('Kharche (Expenses)'));
    expect(opened, isTrue);
  });

  testWidgets('the Daybook shows an expense under its category, as money out', (tester) async {
    _tallSurface(tester);
    final client = MockClient((request) async {
      if (request.url.path == '/v1/dashboard/summary') {
        return _json({'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 123450}, 200);
      }
      final day = request.url.queryParameters['from']!;
      return _json([
        {
          'txn_id': 'e1', 'kind': 'EXPENSE', 'business_date': day,
          'occurred_at': '${day}T10:00:00+00:00', 'recorded_at': '${day}T10:00:00+00:00',
          'party_id': null, 'party_name': null, 'party_kind': null,
          'bill_number': null, 'has_lines': false, 'settlement': null, 'method': 'DIGITAL',
          'total_paise': 123450, 'money_in_paise': 0, 'money_out_paise': 123450,
          'udhaar_change_paise': 0, 'supplier_due_change_paise': 0, 'supplier_bill_no': null,
          'expense_category': 'Electricity', 'note': 'November bill',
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

    expect(find.text('EXPENSE'), findsOneWidget);
    expect(find.text('Electricity'), findsOneWidget);
    // The entry's own money-out column, not just the day's header total.
    expect(find.text('₹1234.50'), findsNWidgets(3), reason: 'header money out, entry total, entry money out');
  });
}
