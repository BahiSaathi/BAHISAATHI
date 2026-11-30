// Android system back. The bug these pin: every inner screen lives on
// AppShell's nested Navigator, but the OS back event reaches the app's ROOT
// navigator, which held a single route — so back closed the app from any
// screen. The rule now: system back does exactly what the screen's own back
// arrow does, and only Home (with nothing pushed) or Welcome leaves the app.
//
// Back is injected as the real `popRoute` message on the `flutter/navigation`
// channel — the path the Android engine uses — and an app exit is detected
// by intercepting `SystemNavigator.pop`. On Android 13+ the OS may close the
// app without sending `popRoute` at all if the framework last reported it
// cannot handle back, so `SystemNavigator.setFrameworkHandlesBack` is
// captured and asserted too. MockClient + in-memory storage only (rule 10).

import 'dart:async';
import 'dart:convert';

import 'package:bahisaathi/app.dart';
import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/widgets/app_shell.dart';
import 'package:flutter/services.dart';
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

/// The read endpoints the shell's tabs call on open, with real shapes.
/// [onSale] lets a test hold a POST /v1/sales open.
MockClient _server({Future<http.Response> Function()? onSale}) =>
    MockClient((request) async {
      final path = request.url.path;
      if (path == '/v1/bootstrap') {
        return _json({
          'shop': {'id': '2', 'name': 'Sharma Kirana'},
          'users': [],
          'devices': [],
          'policy_version': 0,
          'schema_version': '0006_sales',
          'server_seq': 0,
          'customers': [],
          'products': [],
          'suppliers': [],
        }, 200);
      }
      if (path == '/v1/dashboard/summary') {
        return _json({
          'total_paise': 0,
          'money_in_paise': 0,
          'money_out_paise': 0,
        }, 200);
      }
      if (path == '/v1/customers' && request.method == 'GET') {
        return _json([
          {'id': 'c1', 'name': 'Rajesh', 'phone': null, 'balance_paise': 0},
        ], 200);
      }
      if (path == '/v1/sales' && request.method == 'GET')
        return _json(<Object>[], 200);
      if (path == '/v1/sales' && request.method == 'POST' && onSale != null)
        return onSale();
      return http.Response('not found', 404);
    });

class _SystemBack {
  bool exited = false;
  bool? frameworkHandlesBack;
}

/// Records app exits and the framework's back-handling reports, and puts the
/// app in the resumed state (the reports are only sent while resumed).
_SystemBack _watchSystem(WidgetTester tester) {
  // The default 800-wide test surface, made tall enough that Home's quick
  // links are on screen. (Not phone width: flutter_test draws every glyph as
  // a full-em square, far wider than any real font, so phone-width layouts
  // report overflows here that do not exist on a device.)
  tester.view.physicalSize = const Size(800, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final watch = _SystemBack();
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'SystemNavigator.pop') watch.exited = true;
      if (call.method == 'SystemNavigator.setFrameworkHandlesBack') {
        watch.frameworkHandlesBack = call.arguments as bool;
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  return watch;
}

/// Exactly what the Android engine sends when the user presses back.
Future<void> _systemBack(WidgetTester tester) async {
  final message = const JSONMethodCodec().encodeMethodCall(
    const MethodCall('popRoute'),
  );
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/navigation',
    message,
    (_) {},
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpShell(WidgetTester tester, {MockClient? server}) async {
  final client = server ?? _server();
  // Signed in as the owner: the shell shows a helper less (counter view, F7.4).
  final authStore = FakeKeyValueStore();
  await SecureStorage(store: authStore).saveSession(
    const StoredSession(
      accessToken: 'token-123',
      refreshToken: 'refresh-123',
      tenantId: 't',
      userId: 'u',
      deviceId: 'd',
      role: 'OWNER',
      seqPrefix: 'A',
    ),
  );
  await tester.pumpWidget(
    MaterialApp(
      home: AppShell(
        authRepository: AuthRepository(
          apiClient: BahiApiClient(client: client),
          secureStorage: SecureStorage(store: authStore),
        ),
        ledgerRepository: LedgerRepository(
          apiClient: BahiApiClient(client: client),
          secureStorage: SecureStorage(store: FakeKeyValueStore()),
        ),
        accessToken: 'token-123',
        onSignOut: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

int _selectedTab(WidgetTester tester) =>
    tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;

void main() {
  group('inside the signed-in shell', () {
    testWidgets(
      'back from an inner screen returns to Home instead of closing the app',
      (tester) async {
        final system = _watchSystem(tester);
        await _pumpShell(tester);

        await tester.tap(find.text('Daybook'));
        await tester.pumpAndSettle();
        expect(find.text("Today"), findsOneWidget, reason: 'Daybook is open');
        expect(find.byType(NavigationBar), findsNothing);
        expect(
          system.frameworkHandlesBack,
          isTrue,
          reason: 'the OS must be told the app handles back here, or Android 13+ closes it directly',
        );

        await _systemBack(tester);

        expect(system.exited, isFalse);
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(_selectedTab(tester), 0);
      },
    );

    testWidgets(
      'back on a screen with a read-back step goes to the entry step first, then out',
      (tester) async {
        final system = _watchSystem(tester);
        await _pumpShell(tester);

        await tester.tap(find.text('Add Customer'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Naam'),
          'Sunita',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Rashi (₹)'),
          '250',
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(ElevatedButton, 'Aage Dekhein'));
        await tester.pumpAndSettle();
        expect(find.text('Yeh save hoga'), findsOneWidget);

        await _systemBack(tester);
        expect(
          find.text('Yeh save hoga'),
          findsNothing,
          reason: 'back leaves the read-back, as the arrow does',
        );
        expect(
          find.widgetWithText(ElevatedButton, 'Aage Dekhein'),
          findsOneWidget,
          reason: 'still on Add Customer, at the entry step, with the typed values kept',
        );
        expect(find.text('Sunita'), findsOneWidget);

        await _systemBack(tester);
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(system.exited, isFalse);
      },
    );

    testWidgets(
      'back on another tab goes to Home; back on Home leaves the app',
      (tester) async {
        final system = _watchSystem(tester);
        await _pumpShell(tester);

        await tester.tap(find.text('Bills'));
        await tester.pumpAndSettle();
        expect(_selectedTab(tester), 2);
        expect(system.frameworkHandlesBack, isTrue);

        await _systemBack(tester);
        expect(_selectedTab(tester), 0, reason: 'first back returns to Home');
        expect(system.exited, isFalse);
        expect(
          system.frameworkHandlesBack,
          isFalse,
          reason: 'on Home with nothing pushed, back is the OS\'s to handle',
        );

        await _systemBack(tester);
        expect(
          system.exited,
          isTrue,
          reason: 'Home is the one intentional exit',
        );
      },
    );

    testWidgets('the in-app back arrow still pops exactly as before', (
      tester,
    ) async {
      _watchSystem(tester);
      await _pumpShell(tester);

      await tester.tap(find.text('Daybook'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      expect(find.byType(NavigationBar), findsOneWidget);
    });

    testWidgets(
      'back cannot close the New Sale read-back while the sale is being saved',
      (tester) async {
        final system = _watchSystem(tester);
        final response = Completer<http.Response>();
        await _pumpShell(
          tester,
          server: _server(onSale: () => response.future),
        );

        // Bills -> Create New Bill -> Sale.
        await tester.tap(find.text('Bills'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Create New Bill'));
        await tester.pumpAndSettle();
        // The Sale tile, by its icon: the plain text 'Sale' also matches a chip
        // on the Scan & Record card above it.
        await tester.tap(find.byIcon(Icons.receipt_long_rounded));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextField, 'Party name *'),
          'Raj',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Rajesh'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('+ Add item'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, 'Item ka naam'),
          'Chawal',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'Rate (₹)'),
          '40',
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(ElevatedButton, 'Item jodein'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Confirm & Save'));
        await tester.pump();
        await _systemBackWhileBusy(tester);
        expect(
          find.text('Yeh save hoga'),
          findsOneWidget,
          reason: 'the sheet stays while the save is in flight',
        );
        expect(system.exited, isFalse);

        // Let the request fail so the test ends with nothing pending; once it is
        // no longer in flight, back closes the sheet as usual.
        response.complete(http.Response('not found', 404));
        await tester.pumpAndSettle();
        await _systemBack(tester);
        expect(find.text('Yeh save hoga'), findsNothing);
        expect(find.text('New Sale'), findsOneWidget);
      },
    );
  });

  group(
    'before sign-in (Login and Shop Setup are not routes of their own)',
    () {
      Future<void> pumpApp(WidgetTester tester) async {
        final client = MockClient((_) async => http.Response('not found', 404));
        await tester.pumpWidget(
          BahiSaathiApp(
            authRepository: AuthRepository(
              apiClient: BahiApiClient(client: client),
              secureStorage: SecureStorage(store: FakeKeyValueStore()),
            ),
            ledgerRepository: LedgerRepository(
              apiClient: BahiApiClient(client: client),
              secureStorage: SecureStorage(store: FakeKeyValueStore()),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      testWidgets(
        'back on Login returns to Welcome; back on Welcome leaves the app',
        (tester) async {
          final system = _watchSystem(tester);
          await pumpApp(tester);

          await tester.tap(find.text('शुरू करें'));
          await tester.pumpAndSettle();
          expect(find.text('Google account se sign in karein'), findsOneWidget);

          await _systemBack(tester);
          expect(system.exited, isFalse);
          expect(
            find.text('शुरू करें'),
            findsOneWidget,
            reason: 'back on Welcome',
          );

          await _systemBack(tester);
          expect(system.exited, isTrue);
        },
      );
    },
  );
}

/// [_systemBack] without settling: a save in flight keeps a spinner running,
/// so `pumpAndSettle` would never return.
Future<void> _systemBackWhileBusy(WidgetTester tester) async {
  final message = const JSONMethodCodec().encodeMethodCall(
    const MethodCall('popRoute'),
  );
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/navigation',
    message,
    (_) {},
  );
  await tester.pump(const Duration(milliseconds: 300));
}
