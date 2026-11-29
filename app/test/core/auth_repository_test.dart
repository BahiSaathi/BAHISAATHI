// Unit tests for `AuthRepository`'s session persistence, refresh and
// sign-out -- using a `MockClient` (`package:http/testing.dart`, shipped
// with `http`) and the in-memory `FakeKeyValueStore` test double
// (`test/fakes/`), the same pattern the rest of this suite uses. No widget
// pump here: these exercise `AuthRepository`'s own methods directly. The
// *navigation* behaviour built on top of them (resuming straight to
// Dashboard, falling back to Welcome) is covered separately in
// `widget_test.dart`'s "resuming a session on relaunch" group, because that
// is `app.dart`'s behaviour, not `AuthRepository`'s.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

/// A session as a previous app run would have left it. Written directly via
/// `SecureStorage.saveSession` rather than through a real sign-in, because
/// these tests are about what happens to an *already-saved* session, not
/// about sign-in itself.
const _seedSession = StoredSession(
  accessToken: 'stale-access-token',
  refreshToken: 'old-refresh-token',
  tenantId: '22222222-2222-2222-2222-222222222222',
  userId: '33333333-3333-3333-3333-333333333333',
  deviceId: '44444444-4444-4444-4444-444444444444',
  role: 'OWNER',
  seqPrefix: 'A',
);

/// A saved session as sign-in leaves it: the device key is created at sign-in,
/// before the session is saved, so a real saved session always has one.
Future<void> _seed(FakeKeyValueStore store) async {
  final storage = SecureStorage(store: store);
  await storage.loadOrCreateDeviceKeyPair();
  await storage.saveSession(_seedSession);
}

AuthRepository _authRepository(http.Client client, FakeKeyValueStore store) {
  return AuthRepository(
    apiClient: BahiApiClient(client: client, baseUrl: kApiBaseUrl),
    secureStorage: SecureStorage(store: store),
  );
}

void main() {
  group('currentSession', () {
    test('is null when nothing has ever been saved', () async {
      final auth = _authRepository(
        MockClient((_) async => http.Response('not found', 404)),
        FakeKeyValueStore(),
      );
      expect(await auth.currentSession(), isNull);
    });

    test('returns a previously saved session unchanged', () async {
      final store = FakeKeyValueStore();
      await _seed(store);
      final auth = _authRepository(
        MockClient((_) async => http.Response('not found', 404)),
        store,
      );

      final session = await auth.currentSession();

      expect(session, isNotNull);
      expect(session!.accessToken, 'stale-access-token');
      expect(session.refreshToken, 'old-refresh-token');
      expect(session.deviceId, '44444444-4444-4444-4444-444444444444');
      expect(session.tenantId, '22222222-2222-2222-2222-222222222222');
    });
  });

  group('refreshSession', () {
    test('throws when there is no saved session to refresh', () async {
      final auth = _authRepository(
        MockClient((_) async => http.Response('not found', 404)),
        FakeKeyValueStore(),
      );
      expect(() => auth.refreshSession(), throwsStateError);
    });

    test(
        'on success, rotates the token pair, signs the request with the '
        'device key, and persists the new pair over the old one', () async {
      final store = FakeKeyValueStore();
      await _seed(store);

      Map<String, String>? sentHeaders;
      Map<String, dynamic>? sentBody;
      final mock = MockClient((request) async {
        expect(request.url.path, '/v1/auth/refresh');
        sentHeaders = request.headers;
        sentBody = jsonDecode(request.body) as Map<String, dynamic>;
        return _json({
          'access_token': 'fresh-access-token',
          'refresh_token': 'fresh-refresh-token',
          'expires_in_s': 900,
        }, 200);
      });
      final auth = _authRepository(mock, store);

      final updated = await auth.refreshSession();

      expect(updated.accessToken, 'fresh-access-token');
      expect(updated.refreshToken, 'fresh-refresh-token');
      // Identity fields carry over unchanged -- refresh rotates tokens only.
      expect(updated.tenantId, _seedSession.tenantId);
      expect(updated.userId, _seedSession.userId);
      expect(updated.deviceId, _seedSession.deviceId);
      expect(updated.role, _seedSession.role);
      expect(updated.seqPrefix, _seedSession.seqPrefix);

      // The refresh token actually sent is the one that was saved, and the
      // request carries a signed device assertion -- this endpoint has no
      // access token to authenticate with, so the device/tenant are named
      // by their own headers and the assertion is checked directly against
      // that device (`routes_auth.py`'s `refresh` handler).
      expect(sentBody!['refresh_token'], 'old-refresh-token');
      expect(sentHeaders!['X-Device-Id'], _seedSession.deviceId);
      expect(sentHeaders!['X-Tenant-Id'], _seedSession.tenantId);
      expect(sentHeaders!['X-Device-Assertion'], isNotEmpty);
      expect(sentHeaders!['X-Device-Timestamp'], isNotEmpty);
      expect(sentHeaders!['X-Device-Nonce'], isNotEmpty);
      // No Authorization header -- the access token is expired by
      // definition at this point, so there is nothing valid to send.
      expect(sentHeaders!.containsKey('Authorization'), isFalse);

      // Persisted, not just returned.
      final persisted = await auth.currentSession();
      expect(persisted!.accessToken, 'fresh-access-token');
      expect(persisted.refreshToken, 'fresh-refresh-token');
    });

    test(
        'on failure, throws and leaves the stale session untouched -- '
        'clearing it is the caller\'s job, not this method\'s', () async {
      final store = FakeKeyValueStore();
      await _seed(store);

      final mock = MockClient((request) async => _json({
            'error': {
              'code': 'AUTH_INVALID',
              'message_en': 'Session expired.',
              'message_hi': 'Session khatam ho gaya.',
              'details': {},
            },
          }, 401));
      final auth = _authRepository(mock, store);

      await expectLater(auth.refreshSession(), throwsA(isA<ApiException>()));

      final stillThere = await auth.currentSession();
      expect(stillThere, isNotNull);
      expect(stillThere!.accessToken, 'stale-access-token');
      expect(stillThere.refreshToken, 'old-refresh-token');
    });

    test('a session whose device key is gone is over: nothing is sent, no key is created (F7.2)',
        () async {
      final store = FakeKeyValueStore();
      await SecureStorage(store: store).saveSession(_seedSession); // no key
      var sent = false;
      final auth = _authRepository(MockClient((_) async {
        sent = true;
        return http.Response('{}', 200);
      }), store);
      await expectLater(auth.refreshSession(), throwsA(isA<SessionEndedException>()));
      expect(sent, isFalse);
      expect(await SecureStorage(store: store).loadDeviceKeyPair(), isNull,
          reason: 'a new key could only make signatures the server rejects forever');
    });

    test('a renewal that completes after sign-out does not resurrect the session (F7.2)', () async {
      final store = FakeKeyValueStore();
      await _seed(store);
      late final AuthRepository auth;
      auth = _authRepository(MockClient((request) async {
        await auth.signOut(); // the user signs out while the renewal is on the wire
        return _json({'access_token': 'late', 'refresh_token': 'late-refresh', 'expires_in_s': 900}, 200);
      }), store);
      await expectLater(auth.refreshSession(), throwsA(isA<SessionEndedException>()));
      expect(await auth.currentSession(), isNull);
    });

    test('a renewal that completes after a NEW sign-in does not overwrite it (F7.2)', () async {
      final store = FakeKeyValueStore();
      await _seed(store);
      late final AuthRepository auth;
      auth = _authRepository(MockClient((request) async {
        await SecureStorage(store: store).saveSession(const StoredSession(
          accessToken: 'new-sign-in', refreshToken: 'new-refresh', tenantId: 't2',
          userId: 'u2', deviceId: 'd2', role: 'OWNER', seqPrefix: 'B'));
        return _json({'access_token': 'late', 'refresh_token': 'late-refresh', 'expires_in_s': 900}, 200);
      }), store);
      await expectLater(auth.refreshSession(), throwsA(isA<SessionEndedException>()));
      expect((await auth.currentSession())!.refreshToken, 'new-refresh');
    });
  });

  group('signOut', () {
    test('clears the saved session and the device key', () async {
      final store = FakeKeyValueStore();
      final storage = SecureStorage(store: store);
      await storage.saveSession(_seedSession);
      await storage.saveDevicePrivateScalar('deadbeef');

      final auth = _authRepository(
        MockClient((_) async => http.Response('not found', 404)),
        store,
      );

      await auth.signOut();

      expect(await auth.currentSession(), isNull);
      // Signing out clears the device key too, not only the session -- the
      // next sign-in on this install registers as a new device.
      expect(await storage.readDevicePrivateScalar(), isNull);
    });
  });
}
