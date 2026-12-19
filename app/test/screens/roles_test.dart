// F7.4: owner and helper (decisions D-053, D-058). A helper's screens show
// the counter view and never ask for what the server refuses them; owner-only
// actions that need a fresh PIN ask for it once and retry once.
// MockClient + in-memory storage only (CLAUDE.md rule 10); every mocked body
// matches the server's schemas (backend/src/bahisaathi/api/schemas.py).

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/money.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/bills_tab.dart';
import 'package:bahisaathi/screens/customer_ledger_screen.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
import 'package:bahisaathi/screens/daybook_screen.dart';
import 'package:bahisaathi/screens/more_tab.dart';
import 'package:bahisaathi/screens/team_screen.dart';
import 'package:bahisaathi/widgets/pin_check.dart';
import 'package:bahisaathi/core/business_profile_store.dart';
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

/// Every request the screens made, as "METHOD path".
class _Server {
  final requests = <String>[];
  final authorizations = <String>[];
  late final MockClient client;

  _Server(Future<http.Response> Function(http.Request) answer) {
    client = MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      authorizations.add(request.headers['Authorization'] ?? '');
      return answer(request);
    });
  }

  bool asked(String path) => requests.any((r) => r.endsWith(' $path'));
}

/// The session's token, as the app's SessionManager holds it.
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

LedgerRepository _repo(http.Client client, {AccessTokenSource? tokens}) => LedgerRepository(
      apiClient: BahiApiClient(client: client),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    )..tokenSource = tokens;

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Map<String, Object?> _customer({int? balance}) =>
    {'id': 'c1', 'name': 'Ramesh', 'phone': null, 'credit_limit_paise': 0, 'balance_paise': balance, 'created_at': 'x'};

void main() {
  group('a helper sees the counter view', () {
    testWidgets('Home: no shop totals, no dues list, no Sale Report — and they are not even asked for',
        (tester) async {
      _tall(tester);
      final server = _Server((r) async => switch (r.url.path) {
            '/v1/bootstrap' => _json({'shop': {'name': 'Gupta Kirana'}, 'users': [], 'devices': []}, 200),
            '/v1/customers' => _json([_customer()], 200),
            _ => _error('FORBIDDEN', 403, {'required_role': 'OWNER'}),
          });
      await tester.pumpWidget(MaterialApp(
        home: DashboardScreen(
          isOwner: false,
          authRepository: AuthRepository(
            apiClient: BahiApiClient(client: server.client),
            secureStorage: SecureStorage(store: FakeKeyValueStore()),
          ),
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          dataVersion: ValueNotifier(0),
          onShopLoaded: (_) {},
          onAddCustomer: () {},
          onRecordUdhaarNoCustomerSelected: () {},
          onViewAllCustomers: () {},
          onSelectCustomer: (_) {},
          onAddNewSale: () {},
          onDaybook: () {},
          onSaleReport: () {},
          onPaymentIn: () {},
          onItems: () {},
          onHelp: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Counter'), findsOneWidget);
      expect(find.text('Sales'), findsNothing);
      expect(find.text('Sale Report'), findsNothing);
      expect(find.text('Udhaar wale customers'), findsNothing);
      expect(find.text('Daybook'), findsOneWidget, reason: 'their own entries of today');
      expect(server.asked('/v1/dashboard/summary'), isFalse);
    });

    testWidgets('a customer: the balance only; the history is not requested', (tester) async {
      final server = _Server((r) async => switch (r.url.path) {
            '/v1/customers/c1' => _json(_customer(balance: 250000), 200),
            _ => _error('FORBIDDEN', 403, {'required_role': 'OWNER'}),
          });
      int? paymentWith;
      await tester.pumpWidget(MaterialApp(
        home: CustomerLedgerScreen(
          isOwner: false,
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          customerId: 'c1',
          customerName: 'Ramesh',
          onBack: () {},
          onRecordUdhaar: (_) {},
          onRecordPayment: (b) => paymentWith = b,
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('₹${formatPaiseAsRupees(250000)}'), findsOneWidget);
      expect(find.textContaining('maalik dekhte hain'), findsOneWidget);
      expect(server.asked('/v1/customers/c1/ledger'), isFalse);
      await tester.tap(find.text('Record Payment'));
      expect(paymentWith, 250000, reason: 'the payment screen still gets the fresh balance');
    });

    testWidgets('Daybook: today, own entries, no day totals', (tester) async {
      final server = _Server((r) async => r.url.path == '/v1/transactions'
          ? _json([], 200)
          : _error('FORBIDDEN', 403, {'required_role': 'OWNER'}));
      await tester.pumpWidget(MaterialApp(
        home: DaybookScreen(
          isOwner: false,
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          activityStore: RecentActivityStore(),
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Aaj ki meri entries'), findsOneWidget);
      expect(find.text('Money In'), findsNothing);
      expect(server.asked('/v1/dashboard/summary'), isFalse);
    });

    testWidgets('Bills: no shop sales total and no Sale Report', (tester) async {
      final server = _Server((r) async => r.url.path == '/v1/transactions'
          ? _json([], 200)
          : _error('FORBIDDEN', 403, {'required_role': 'OWNER'}));
      final version = ValueNotifier(0);
      await tester.pumpWidget(MaterialApp(
        home: BillsTab(
          isOwner: false,
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          dataVersion: version,
          activityStore: RecentActivityStore(),
          onCreateBill: () {},
          onOpenSale: (_) {},
          onShare: (_) {},
          onSaleReport: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text("TODAY'S SALES"), findsNothing);
      expect(find.text('Sale Report'), findsNothing);
      version.value++; // a save elsewhere refreshes the tab
      await tester.pumpAndSettle();
      expect(server.requests.where((r) => r.endsWith('/v1/transactions')).length, 2);
      expect(server.asked('/v1/dashboard/summary'), isFalse);
    });

    testWidgets('More: no Sale Report, expenses or helpers for a helper; all three for the owner',
        (tester) async {
      Future<void> pump({required bool owner}) => tester.pumpWidget(MaterialApp(
            home: MoreTab(
              profile: BusinessProfileStore(),
              onBusinessDetails: () {},
              onDaybook: () {},
              onSaleReport: owner ? () {} : null,
              onExpenses: owner ? () {} : null,
              onTeam: owner ? () {} : null,
              onHelp: () {},
              onSignOut: () async {},
            ),
          ));
      await pump(owner: false);
      for (final label in ['Sale Report', 'Kharche (Expenses)', 'Helpers aur phones']) {
        expect(find.text(label), findsNothing, reason: label);
      }
      await pump(owner: true);
      for (final label in ['Sale Report', 'Kharche (Expenses)', 'Helpers aur phones']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });
  });

  group('helpers and phones (owner)', () {
    Map<String, Object?> device(String id, String prefix, {String? revoked}) => {
          'id': id, 'kind': 'ANDROID', 'seq_prefix': prefix, 'model': 'Phone $prefix',
          'last_sync_at': null, 'revoked_at': revoked,
        };
    final users = [
      {'id': 'u1', 'role': 'OWNER', 'display_name': 'Ramesh', 'has_pin': true},
    ];

    testWidgets('adding a helper: read-back, then the PIN when the server asks, then exactly one retry',
        (tester) async {
      var addCalls = 0;
      final signedUsers = <bool>[];
      final tokens = _Tokens();
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A'), device('d2', 'B')], 200);
          case '/v1/auth/pin/verify':
            final pin = (jsonDecode(r.body) as Map)['pin'];
            return pin == '4321'
                ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
                : _error('PIN_INVALID', 401);
          case '/v1/users/google-invite':
            addCalls++;
            signedUsers.add(r.headers.containsKey('X-Device-Assertion'));
            return r.headers['Authorization'] == 'Bearer pin-token'
                ? _json({'user_id': 'u2'}, 201)
                : _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: tokens),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Phone A (yeh phone)'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Hatayein'), findsOneWidget,
          reason: 'only the other phone can be removed, never this one');

      await tester.tap(find.text('Helper jodein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Naam'), 'Suresh');
      await tester.enterText(find.widgetWithText(TextField, 'Google email'), 'suresh@example.com');
      await tester.tap(find.text('Aage'));
      await tester.pumpAndSettle();
      expect(find.text('Yeh helper judega'), findsOneWidget, reason: 'read-back before saving');
      expect(addCalls, 0);
      await tester.tap(find.text('Jodein'));
      await tester.pumpAndSettle();

      expect(find.text('PIN daalein'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '1111');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();
      expect(find.text('PIN galat hai.'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();

      expect(addCalls, 2, reason: 'refused once for the PIN, then retried exactly once');
      expect(signedUsers, everyElement(isTrue), reason: 'adding a helper is device-signed (F7.4)');
      expect(tokens.current, 'pin-token');
      expect(find.textContaining('Suresh ko Google account invite mil gaya'), findsOneWidget);
    });

    testWidgets('no PIN yet: the dialog creates one, then checks it', (tester) async {
      var pinSet = false;
      final tokens = _Tokens();
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A'), device('d2', 'B')], 200);
          case '/v1/auth/pin/set':
            pinSet = true;
            return http.Response('', 204);
          case '/v1/auth/pin/verify':
            return pinSet
                ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
                : _error('NOT_FOUND', 404);
          case '/v1/auth/devices/d2/revoke':
            return r.headers['Authorization'] == 'Bearer pin-token'
                ? http.Response('', 204)
                : _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: tokens),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hatayein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Haan, hatayein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();

      expect(find.text('Naya PIN banayein'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '2468');
      await tester.enterText(find.widgetWithText(TextField, 'PIN dobara'), '2468');
      await tester.tap(find.text('PIN banayein'));
      await tester.pumpAndSettle();

      expect(pinSet, isTrue);
      expect(server.requests.where((r) => r == 'POST /v1/auth/devices/d2/revoke').length, 2);
      expect(find.text('Phone hata diya gaya.'), findsOneWidget);
    });

    testWidgets('a locked PIN says how long to wait and does not retry the action', (tester) async {
      var revokes = 0;
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A'), device('d2', 'B')], 200);
          case '/v1/auth/pin/verify':
            return _error('PIN_LOCKED', 403, {'retry_after_s': 290});
          case '/v1/auth/devices/d2/revoke':
            revokes++;
            return _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: _Tokens()),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hatayein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Haan, hatayein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();

      expect(find.textContaining('5 minute baad'), findsOneWidget);
      await tester.tap(find.text('Rehne dein'));
      await tester.pumpAndSettle();
      expect(revokes, 1, reason: 'cancelled: never retried');
    });

    testWidgets('with two helpers the add button is gone', (tester) async {
      final server = _Server((r) async => switch (r.url.path) {
            '/v1/bootstrap' => _json({
                'shop': {},
                'users': [
                  ...users,
                  {'id': 'h1', 'role': 'HELPER', 'display_name': 'A', 'has_pin': false},
                  {'id': 'h2', 'role': 'HELPER', 'display_name': 'B', 'has_pin': false},
                ],
                'devices': [],
              }, 200),
            '/v1/auth/devices' => _json([device('d1', 'A')], 200),
            _ => _error('NOT_FOUND', 404),
          });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Helper jodein'), findsNothing);
      expect(find.textContaining('Do helper jude hain'), findsOneWidget);
    });

    testWidgets('forgot the PIN: the recovery code sets a new one, which is then checked', (tester) async {
      String? resetWith;
      String? newPin;
      final tokens = _Tokens();
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A'), device('d2', 'B')], 200);
          case '/v1/auth/pin/reset':
            final body = jsonDecode(r.body) as Map;
            if (body['recovery_code'] != 'ABCDE-FGHJK-LMNPQ-RSTUV') {
              return _error('PIN_INVALID', 401, {'reason': 'recovery_code_invalid'});
            }
            resetWith = body['recovery_code'] as String;
            newPin = body['new_pin'] as String;
            return http.Response('', 204);
          case '/v1/auth/pin/verify':
            final pin = (jsonDecode(r.body) as Map)['pin'];
            return newPin != null && pin == newPin
                ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
                : _error('PIN_INVALID', 401);
          case '/v1/auth/devices/d2/revoke':
            return r.headers['Authorization'] == 'Bearer pin-token'
                ? http.Response('', 204)
                : _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: tokens),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hatayein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Haan, hatayein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('PIN bhool gaye?'));
      await tester.pumpAndSettle();
      expect(find.text('PIN reset karein'), findsWidgets);

      Future<void> attempt(String code) async {
        await tester.enterText(find.widgetWithText(TextField, 'Recovery code'), code);
        await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '1357');
        await tester.enterText(find.widgetWithText(TextField, 'PIN dobara'), '1357');
        await tester.tap(find.widgetWithText(FilledButton, 'PIN reset karein'));
        await tester.pumpAndSettle();
      }

      await attempt('ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ');
      expect(find.text('Recovery code galat hai.'), findsOneWidget);
      expect(server.requests.where((r) => r.endsWith('/revoke')).length, 1, reason: 'no retry yet');

      await attempt('ABCDE-FGHJK-LMNPQ-RSTUV');
      expect(resetWith, 'ABCDE-FGHJK-LMNPQ-RSTUV');
      expect(tokens.current, 'pin-token', reason: 'the new PIN was checked, opening the window');
      expect(server.requests.where((r) => r.endsWith('/revoke')).length, 2);
      expect(find.text('Phone hata diya gaya.'), findsOneWidget);
    });

    testWidgets('a new recovery code asks for the PIN and is shown once', (tester) async {
      final tokens = _Tokens();
      var made = 0;
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A')], 200);
          case '/v1/auth/pin/verify':
            return _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200);
          case '/v1/auth/recovery-code':
            if (r.headers['Authorization'] != 'Bearer pin-token') {
              return _error('REAUTH_REQUIRED', 403, {'window_s': 300});
            }
            made++;
            return _json({'recovery_code': 'WXYZ2-34567-89ABC-DEFGH'}, 201);
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: tokens),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Naya recovery code banayein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Banayein'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();

      expect(made, 1);
      expect(find.text('WXYZ2-34567-89ABC-DEFGH'), findsOneWidget);
      await tester.tap(find.text('Likh liya'));
      await tester.pumpAndSettle();
      expect(find.text('WXYZ2-34567-89ABC-DEFGH'), findsNothing, reason: 'shown once, then gone');
    });

    testWidgets('no code: the 24-hour reset is asked for, and once ready the new PIN is set here',
        (tester) async {
      var ready = false;
      var pinSetBody = <String, dynamic>{};
      final tokens = _Tokens();
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({'shop': {}, 'users': users, 'devices': []}, 200);
          case '/v1/auth/devices':
            return _json([device('d1', 'A'), device('d2', 'B')], 200);
          case '/v1/auth/pin/reset-request':
            return _json({
              'user_id': 'u1',
              'requested_at': '2026-11-30T06:00:00+00:00',
              'effective_at': '2026-12-01T06:00:00+00:00',
              'ready': ready,
            }, 201);
          case '/v1/auth/pin/set':
            pinSetBody = jsonDecode(r.body) as Map<String, dynamic>;
            return http.Response('', 204);
          case '/v1/auth/pin/verify':
            final pin = (jsonDecode(r.body) as Map)['pin'];
            return pin == '1357'
                ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
                : _error('PIN_INVALID', 400);
          case '/v1/auth/devices/d2/revoke':
            return r.headers['Authorization'] == 'Bearer pin-token'
                ? http.Response('', 204)
                : _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client, tokens: tokens),
          accessToken: 'plain-token',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      Future<void> openReset() async {
        await tester.tap(find.text('Hatayein'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Haan, hatayein'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('PIN bhool gaye?'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Code nahi hai? 24 ghante wala reset'));
        await tester.pumpAndSettle();
      }

      await openReset();
      expect(find.textContaining('01/12 11:30 ke baad'), findsOneWidget, reason: 'IST time shown');
      await tester.tap(find.text('Rehne dein'));
      await tester.pumpAndSettle();

      ready = true; // a day later
      await openReset();
      expect(find.text('Naya PIN banayein'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '1357');
      await tester.enterText(find.widgetWithText(TextField, 'PIN dobara'), '1357');
      await tester.tap(find.text('PIN banayein'));
      await tester.pumpAndSettle();
      expect(pinSetBody, {'pin': '1357'}, reason: 'no old PIN once the wait is over');
      expect(find.text('Phone hata diya gaya.'), findsOneWidget);
    });

    testWidgets('a PIN that already exists is asked for, not reported as wrong', (tester) async {
      final server = _Server((r) async {
        if (r.url.path == '/v1/auth/pin/set') {
          return _error('PIN_INVALID', 400, {'reason': 'current_pin_required'});
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showPinCheck(
              context,
              ledgerRepository: _repo(server.client, tokens: _Tokens()),
              accessToken: 't',
              startWithSetup: true,
            ),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Naya PIN'), '2468');
      await tester.enterText(find.widgetWithText(TextField, 'PIN dobara'), '2468');
      await tester.tap(find.text('PIN banayein'));
      await tester.pumpAndSettle();
      expect(find.text('PIN daalein'), findsOneWidget);
      expect(find.text('Aapka PIN pehle se bana hai. Wahi PIN daalein.'), findsOneWidget);
      expect(find.text('PIN galat hai.'), findsNothing);
    });

    testWidgets('wrong switch PINs on a counter phone are shown to the owner', (tester) async {
      final server = _Server((r) async => switch (r.url.path) {
            '/v1/bootstrap' => _json({'shop': {}, 'users': users, 'devices': []}, 200),
            '/v1/auth/devices' => _json([
                device('d1', 'A'),
                {
                  ...device('d2', 'B'),
                  'switch_fail_count': 5,
                  'switch_locked_until': '2026-11-30T10:00:00+00:00',
                },
              ], 200),
            _ => _error('NOT_FOUND', 404),
          });
      await tester.pumpWidget(MaterialApp(
        home: TeamScreen(
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          thisDeviceId: 'd1',
          onBack: () {},
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('Galat PIN se profile badalne ki koshish: 5'), findsOneWidget);
      expect(find.textContaining('Profile badalna abhi band hai'), findsOneWidget);
    });
  });

  group('a pending PIN reset on Home (every phone sees it)', () {
    Future<void> pumpHome(WidgetTester tester, {required bool owner, required List<String> cancels}) async {
      _tall(tester);
      var pending = true;
      final server = _Server((r) async {
        switch (r.url.path) {
          case '/v1/bootstrap':
            return _json({
              'shop': {'name': 'Gupta Kirana'},
              'users': [],
              'devices': [],
              'pin_reset': pending
                  ? {
                      'user_id': 'u1',
                      'requested_at': '2026-11-30T06:00:00+00:00',
                      'effective_at': '2026-12-01T06:00:00+00:00',
                      'ready': false,
                    }
                  : null,
            }, 200);
          case '/v1/customers':
            return _json([], 200);
          case '/v1/dashboard/summary':
            return _json({'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0}, 200);
          case '/v1/auth/pin/reset-cancel':
            cancels.add(r.headers['X-Device-Assertion'] ?? '');
            pending = false;
            return http.Response('', 204);
        }
        return _error('NOT_FOUND', 404);
      });
      await tester.pumpWidget(MaterialApp(
        home: DashboardScreen(
          isOwner: owner,
          authRepository: AuthRepository(
            apiClient: BahiApiClient(client: server.client),
            secureStorage: SecureStorage(store: FakeKeyValueStore()),
          ),
          ledgerRepository: _repo(server.client),
          accessToken: 't',
          dataVersion: ValueNotifier(0),
          onShopLoaded: (_) {},
          onAddCustomer: () {},
          onRecordUdhaarNoCustomerSelected: () {},
          onViewAllCustomers: () {},
          onSelectCustomer: (_) {},
          onAddNewSale: () {},
          onDaybook: () {},
          onSaleReport: () {},
          onPaymentIn: () {},
          onItems: () {},
          onHelp: () {},
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('the owner sees it and can stop it', (tester) async {
      final cancels = <String>[];
      await pumpHome(tester, owner: true, cancels: cancels);
      expect(find.text('Maalik ka PIN reset hone wala hai'), findsOneWidget);
      await tester.tap(find.text('Reset rokein'));
      await tester.pumpAndSettle();
      expect(cancels, hasLength(1));
      expect(cancels.single, isNotEmpty, reason: 'device-signed');
      expect(find.text('Maalik ka PIN reset hone wala hai'), findsNothing);
    });

    testWidgets('a helper sees it, is told to warn the owner, and cannot stop it', (tester) async {
      await pumpHome(tester, owner: false, cancels: []);
      expect(find.text('Maalik ka PIN reset hone wala hai'), findsOneWidget);
      expect(find.textContaining('unhe turant batayein'), findsOneWidget);
      expect(find.text('Reset rokein'), findsNothing);
    });
  });
}
