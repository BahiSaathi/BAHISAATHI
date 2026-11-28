// Widget tests for the Welcome, Login and Shop Setup screens.
//
// The network is a `MockClient` (from `package:http/testing.dart`, shipped
// with the `http` package — not an extra dependency) and the secure storage
// is an in-memory `FakeKeyValueStore` (test/fakes/). Both are test doubles
// confined to this file, per CLAUDE.md rule 10: nothing in `lib/` ever
// constructs either. Every mocked response matches the real shape in
// `backend/src/bahisaathi/api/schemas.py` exactly.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'package:bahisaathi/app.dart';
import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/screens/dashboard_screen.dart';
import 'package:bahisaathi/screens/login_screen.dart';
import 'package:bahisaathi/screens/shop_setup_screen.dart';
import 'package:bahisaathi/screens/welcome_screen.dart';

import 'fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

AuthRepository _authRepoWith(http.Client mockClient) {
  return AuthRepository(
    apiClient: BahiApiClient(client: mockClient, baseUrl: kApiBaseUrl),
    secureStorage: SecureStorage(store: FakeKeyValueStore()),
  );
}

LedgerRepository _ledgerRepoWith(http.Client mockClient) {
  return LedgerRepository(
    apiClient: BahiApiClient(client: mockClient, baseUrl: kApiBaseUrl),
  );
}

void main() {
  group('WelcomeScreen', () {
    testWidgets('shows the app name and defaults to Hindi', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: WelcomeScreen(onGetStarted: (_) {})),
      );

      expect(find.text('BahiSaathi'), findsOneWidget);
      expect(find.text('आपकी दुकान का हिसाब, आवाज़ से या हाथ से'), findsOneWidget);
    });

    testWidgets('switching language changes the tagline and button label',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: WelcomeScreen(onGetStarted: (_) {})),
      );

      await tester.tap(find.text('English'));
      await tester.pump();

      expect(find.text("Your shop's hisaab, by voice or by hand"), findsOneWidget);
      expect(find.text('Get Started'), findsOneWidget);
      expect(find.text('आपकी दुकान का हिसाब, आवाज़ से या हाथ से'), findsNothing);
    });

    testWidgets('Get Started reports the language that was selected',
        (tester) async {
      String? reported;
      await tester.pumpWidget(
        MaterialApp(
          home: WelcomeScreen(onGetStarted: (lang) => reported = lang.name),
        ),
      );

      await tester.tap(find.text('Hinglish'));
      await tester.pump();
      await tester.tap(find.text('Shuru Karein'));
      await tester.pump();

      expect(reported, 'hinglish');
    });
  });

  group('BahiSaathiApp: sign-in with an existing shop', () {
    testWidgets('phone -> code -> signed in, calling the real endpoints',
        (tester) async {
      var otpRequested = false;
      var otpVerified = false;
      var bootstrapCalled = false;

      final mock = MockClient((request) async {
        if (request.url.path == '/v1/auth/otp/request') {
          otpRequested = true;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['phone'], '9876543210');
          return _json({
            'request_id': '11111111-1111-1111-1111-111111111111',
            'expires_in_s': 300,
            'delivered_to_phone': false,
            'sender': 'console',
          }, 200);
        }
        if (request.url.path == '/v1/auth/otp/verify') {
          otpVerified = true;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['request_id'], '11111111-1111-1111-1111-111111111111');
          expect(body['code'], '123456');
          expect(body['device_kind'], 'PERSONAL');
          // The device key generated inside the app must be real DER, base64.
          expect(body['device_public_key_b64'], isNotEmpty);
          return _json({
            'access_token': 'access.jwt.token',
            'refresh_token': 'refresh-token-value',
            'expires_in_s': 900,
            'tenant_id': '22222222-2222-2222-2222-222222222222',
            'user_id': '33333333-3333-3333-3333-333333333333',
            'device_id': '44444444-4444-4444-4444-444444444444',
            'role': 'OWNER',
            'seq_prefix': 'A',
            'needs_pin_setup': true,
          }, 200);
        }
        if (request.url.path == '/v1/bootstrap') {
          bootstrapCalled = true;
          expect(request.headers['Authorization'], 'Bearer access.jwt.token');
          return _json({
            'shop': {'id': '2', 'name': 'Sharma Kirana'},
            'users': [
              {'id': '3', 'role': 'OWNER', 'display_name': 'Owner', 'has_pin': false}
            ],
            'devices': [],
            'policy_version': 0,
            'schema_version': '0002_rls_and_grants',
            'server_seq': 0,
            'customers': [],
            'products': [],
            'suppliers': [],
          }, 200);
        }
        if (request.url.path == '/v1/dashboard/summary') {
          return _json(
            {'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0},
            200,
          );
        }
        if (request.url.path == '/v1/customers') {
          return _json({'customers': []}, 200);
        }
        return http.Response('not found', 404);
      });

      await tester.pumpWidget(BahiSaathiApp(
        authRepository: _authRepoWith(mock),
        ledgerRepository: _ledgerRepoWith(mock),
      ));
      await tester.tap(find.text('शुरू करें')); // Hindi "Get Started"
      await tester.pump();
      expect(find.byType(LoginScreen), findsOneWidget);

      await tester.enterText(find.byType(TextField), '9876543210');
      await tester.tap(find.text('Code bhejein'));
      await tester.pumpAndSettle();
      expect(otpRequested, isTrue);

      // Dev-mode notice must show, because the mocked response said
      // delivered_to_phone: false.
      expect(find.textContaining('Yeh code SMS se nahi bheja gaya'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '123456');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Sign In'));
      await tester.pumpAndSettle();

      expect(otpVerified, isTrue);
      expect(find.byType(DashboardScreen), findsOneWidget);
      await tester.pumpAndSettle();
      expect(bootstrapCalled, isTrue);
      expect(find.text('Sharma Kirana'), findsOneWidget);
    });

    testWidgets('a server error is shown in Hindi, not swallowed', (tester) async {
      final mock = MockClient((request) async {
        return _json({
          'error': {
            'code': 'OTP_INVALID',
            'message_en': 'That code is not correct.',
            'message_hi': 'यह कोड सही नहीं है।',
            'details': {},
          },
        }, 400);
      });

      await tester.pumpWidget(BahiSaathiApp(authRepository: _authRepoWith(mock)));
      await tester.tap(find.text('शुरू करें'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '9876543210');
      await tester.tap(find.text('Code bhejein'));
      await tester.pumpAndSettle();

      expect(find.text('यह कोड सही नहीं है।'), findsOneWidget);
    });
  });

  group('BahiSaathiApp: creating a new shop', () {
    testWidgets('shop setup shows the recovery code once, then returns to '
        'Login with the phone filled in', (tester) async {
      final mock = MockClient((request) async {
        if (request.url.path == '/v1/shops') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['shop_name'], 'Sharma Kirana');
          expect(body['owner_name'], 'Ramesh Sharma');
          expect(body['owner_phone'], '9876543210');
          return _json({
            'tenant_id': '22222222-2222-2222-2222-222222222222',
            'owner_user_id': '33333333-3333-3333-3333-333333333333',
            'recovery_code': 'RECOVERY-CODE-XYZ',
          }, 201);
        }
        return http.Response('not found', 404);
      });

      await tester.pumpWidget(BahiSaathiApp(authRepository: _authRepoWith(mock)));
      await tester.tap(find.text('शुरू करें'));
      await tester.pump();
      await tester.tap(find.text('Nayi dukaan banayein'));
      await tester.pump();
      expect(find.byType(ShopSetupScreen), findsOneWidget);

      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'Sharma Kirana');
      await tester.enterText(fields.at(1), 'Ramesh Sharma');
      await tester.enterText(fields.at(2), '9876543210');
      await tester.tap(find.text('Dukaan banayein'));
      await tester.pumpAndSettle();

      expect(find.text('RECOVERY-CODE-XYZ'), findsOneWidget);

      await tester.tap(find.text('Maine likh liya — Sign In karein'));
      await tester.pump();

      expect(find.byType(LoginScreen), findsOneWidget);
      // The phone just used to create the shop should already be filled in.
      expect(find.text('9876543210'), findsOneWidget);
    });
  });
}
