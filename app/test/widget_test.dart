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
    // createCustomer/recordUdhaar/recordPayment sign with the device key,
    // which needs somewhere to persist to under `flutter test`.
    secureStorage: SecureStorage(store: FakeKeyValueStore()),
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
          // A bare array: routes_ledger.py declares response_model=list[...].
          // (The `customers` key in /v1/bootstrap above is a different thing —
          // that endpoint really does return a dict containing one.)
          return _json(<Map<String, Object?>>[], 200);
        }
        return http.Response('not found', 404);
      });

      await tester.pumpWidget(BahiSaathiApp(
        authRepository: _authRepoWith(mock),
        ledgerRepository: _ledgerRepoWith(mock),
      ));
      // The app checks for a saved session before showing anything -- with
      // none saved here, that settles straight to Welcome.
      await tester.pumpAndSettle();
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
      // An owner with no PIN is offered one at once (F7.4); it can be skipped.
      expect(find.text('Naya PIN banayein'), findsOneWidget);
      await tester.tap(find.text('Rehne dein'));
      await tester.pumpAndSettle();
      expect(find.text('Naya PIN banayein'), findsNothing);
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
      await tester.pumpAndSettle();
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
      await tester.pumpAndSettle();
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

  group('BahiSaathiApp: resuming a session on relaunch', () {
    /// Writes a session directly into `store`, the way a previous app run
    /// would have left it -- without going through a real sign-in, since
    /// these tests are about what happens on the *next* cold start, not
    /// about sign-in itself.
    Future<void> seedSession(FakeKeyValueStore store) async {
      // As sign-in leaves it: the device key exists before the session does.
      await SecureStorage(store: store).loadOrCreateDeviceKeyPair();
      return SecureStorage(store: store).saveSession(const StoredSession(
        accessToken: 'stale-access-token',
        refreshToken: 'old-refresh-token',
        tenantId: '22222222-2222-2222-2222-222222222222',
        userId: '33333333-3333-3333-3333-333333333333',
        deviceId: '44444444-4444-4444-4444-444444444444',
        role: 'OWNER',
        seqPrefix: 'A',
      ));
    }

    testWidgets(
        'a saved session that refreshes successfully resumes straight to '
        'Dashboard, never showing Welcome or Login', (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);

      var refreshCalled = false;
      var bootstrapCalled = false;
      final mock = MockClient((request) async {
        if (request.url.path == '/v1/auth/refresh') {
          refreshCalled = true;
          // No access token exists to authenticate with at this point, so
          // the device and tenant are named by their own headers instead.
          expect(request.headers['X-Device-Id'], '44444444-4444-4444-4444-444444444444');
          expect(request.headers['X-Tenant-Id'], '22222222-2222-2222-2222-222222222222');
          expect(request.headers['X-Device-Assertion'], isNotEmpty);
          expect(request.headers['X-Device-Timestamp'], isNotEmpty);
          expect(request.headers['X-Device-Nonce'], isNotEmpty);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['refresh_token'], 'old-refresh-token');
          return _json({
            'access_token': 'fresh-access-token',
            'refresh_token': 'fresh-refresh-token',
            'expires_in_s': 900,
          }, 200);
        }
        if (request.url.path == '/v1/bootstrap') {
          bootstrapCalled = true;
          // Proof the *refreshed* token is what's actually used, not the
          // stale one that was saved from the previous run.
          expect(request.headers['Authorization'], 'Bearer fresh-access-token');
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
          return _json(<Map<String, Object?>>[], 200);
        }
        return http.Response('not found', 404);
      });

      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );

      await tester.pumpWidget(BahiSaathiApp(
        authRepository: authRepository,
        ledgerRepository: _ledgerRepoWith(mock),
      ));

      // Before the refresh resolves, the loading state is shown -- not
      // Welcome, even for a split second, and not Login either.
      expect(find.byType(WelcomeScreen), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);

      await tester.pumpAndSettle();

      expect(refreshCalled, isTrue);
      expect(find.byType(WelcomeScreen), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(DashboardScreen), findsOneWidget);
      expect(bootstrapCalled, isTrue);
      expect(find.text('Sharma Kirana'), findsOneWidget);
    });

    testWidgets(
        'a saved session whose refresh is rejected falls back to Welcome, '
        'exactly like a fresh install, with the stale session cleared',
        (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);

      final mock = MockClient((request) async {
        if (request.url.path == '/v1/auth/refresh') {
          return _json({
            'error': {
              'code': 'AUTH_INVALID',
              'message_en': 'Session expired.',
              'message_hi': 'Session khatam ho gaya.',
              'details': {},
            },
          }, 401);
        }
        return http.Response('not found', 404);
      });

      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );

      await tester.pumpWidget(BahiSaathiApp(authRepository: authRepository));
      await tester.pumpAndSettle();

      // Indistinguishable from a fresh install -- no error banner, no stuck
      // spinner, just Welcome.
      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(find.byType(DashboardScreen), findsNothing);
      expect(find.text('BahiSaathi'), findsOneWidget);

      // The rejected session must actually be gone, not just bypassed —
      // otherwise the *next* relaunch would try (and fail) to resume again.
      expect(await authRepository.currentSession(), isNull);
    });

    testWidgets(
        'opening the app without internet keeps the session and the device key, '
        'and offers a retry that resumes (F7.2)', (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);
      final key = await SecureStorage(store: store).loadOrCreateDeviceKeyPair();

      var online = false;
      final mock = MockClient((request) async {
        if (!online) throw http.ClientException('no network');
        if (request.url.path == '/v1/auth/refresh') {
          return _json({
            'access_token': 'fresh-access-token',
            'refresh_token': 'fresh-refresh-token',
            'expires_in_s': 900,
          }, 200);
        }
        if (request.url.path == '/v1/bootstrap') {
          return _json({
            'shop': {'id': '2', 'name': 'Sharma Kirana'},
            'users': [
              {'id': '3', 'role': 'OWNER', 'display_name': 'Owner', 'has_pin': false}
            ],
            'devices': [],
            'policy_version': 0,
            'schema_version': '0011_least_privilege',
            'server_seq': 0,
            'customers': [],
            'products': [],
            'suppliers': [],
          }, 200);
        }
        if (request.url.path == '/v1/dashboard/summary') {
          return _json({'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0}, 200);
        }
        if (request.url.path == '/v1/customers') return _json(<Map<String, Object?>>[], 200);
        return http.Response('not found', 404);
      });
      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );

      await tester.pumpWidget(BahiSaathiApp(
        authRepository: authRepository,
        ledgerRepository: _ledgerRepoWith(mock),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Server se jud nahi paaye'), findsOneWidget);
      expect(find.byType(WelcomeScreen), findsNothing, reason: 'offline is not signed out');
      expect((await authRepository.currentSession())?.refreshToken, 'old-refresh-token');
      final sameKey = await SecureStorage(store: store).loadOrCreateDeviceKeyPair();
      expect(sameKey.publicKeyDerBase64(), key.publicKeyDerBase64(),
          reason: 'the device identity survives being offline');

      online = true;
      await tester.tap(find.text('Dobara koshish karein'));
      await tester.pumpAndSettle();
      expect(find.byType(DashboardScreen), findsOneWidget);
      expect((await authRepository.currentSession())?.refreshToken, 'fresh-refresh-token');
    });

    testWidgets(
        'a wrong phone clock says so, and the offline screen always offers a way out (F7.2 review)',
        (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);
      final mock = MockClient((request) async => _json({
            'error': {
              'code': 'DEVICE_ASSERTION_INVALID',
              'message_en': 'This device could not be verified.',
              'message_hi': 'Yeh device verify nahi hua.',
              'details': {'reason': 'assertion timestamp outside +/-120s window'},
            },
          }, 401));
      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );
      await tester.pumpWidget(BahiSaathiApp(authRepository: authRepository, ledgerRepository: _ledgerRepoWith(mock)));
      await tester.pumpAndSettle();

      expect(find.text('Phone ka samay galat lag raha hai'), findsOneWidget);
      expect(await authRepository.currentSession(), isNotNull, reason: 'a clock problem is not a sign-out');

      await tester.tap(find.text('Sign out karke dobara sign in karein'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign out'));
      await tester.pumpAndSettle();
      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(await authRepository.currentSession(), isNull);
    });

    testWidgets(
        'a device offline past the limit opens at Login with an explanation, keeping its device key (F7.3)',
        (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);
      final key = await SecureStorage(store: store).loadDeviceKeyPair();
      final mock = MockClient((request) async => _json({
            'error': {
              'code': 'AUTH_INVALID',
              'message_en': 'Your session has ended.',
              'message_hi': 'Session khatam.',
              'details': {'reason': 'offline_limit_exceeded', 'days': 14},
            },
          }, 401));
      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );
      await tester.pumpWidget(BahiSaathiApp(authRepository: authRepository, ledgerRepository: _ledgerRepoWith(mock)));
      await tester.pumpAndSettle();

      expect(find.byType(LoginScreen), findsOneWidget, reason: 'straight to OTP sign-in');
      expect(find.textContaining('OTP se dobara sign in'), findsOneWidget);
      expect(await authRepository.currentSession(), isNull);
      final kept = await SecureStorage(store: store).loadDeviceKeyPair();
      expect(kept?.publicKeyDerBase64(), key!.publicKeyDerBase64());
    });

    testWidgets('with no saved session at all, startup is unchanged: '
        'straight to Welcome, and refresh is never attempted', (tester) async {
      var anyRequestSent = false;
      final mock = MockClient((request) async {
        anyRequestSent = true;
        return http.Response('not found', 404);
      });

      await tester.pumpWidget(BahiSaathiApp(authRepository: _authRepoWith(mock)));
      await tester.pumpAndSettle();

      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(anyRequestSent, isFalse);
    });

    testWidgets(
        'signing out and relaunching does not resume -- Welcome is shown, '
        'not Dashboard', (tester) async {
      final store = FakeKeyValueStore();
      await seedSession(store);

      // Confirm the premise: this is a session that *would* resume if it
      // were still there.
      final authRepository = AuthRepository(
        apiClient: BahiApiClient(client: MockClient((_) async => http.Response('', 404))),
        secureStorage: SecureStorage(store: store),
      );
      expect(await authRepository.currentSession(), isNotNull);

      // The same sign-out the Dashboard's logout button calls.
      await authRepository.signOut();
      expect(await authRepository.currentSession(), isNull);

      // A fresh app instance, as a relaunch would be, reusing the same
      // (now-cleared) storage.
      var anyRequestSent = false;
      final mock = MockClient((request) async {
        anyRequestSent = true;
        return http.Response('not found', 404);
      });
      final relaunchedAuth = AuthRepository(
        apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: store),
      );

      await tester.pumpWidget(BahiSaathiApp(authRepository: relaunchedAuth));
      await tester.pumpAndSettle();

      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(find.byType(DashboardScreen), findsNothing);
      // No refresh attempt either -- there was no session to resume.
      expect(anyRequestSent, isFalse);
    });
  });
}
