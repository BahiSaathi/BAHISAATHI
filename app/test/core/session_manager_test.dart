// F7.2: the session lifecycle (D-055). One shared renewal for every caller;
// the only automatic resend is after a 401 AUTH_INVALID (the request did not
// happen); network failures are never resent; only a server refusal ends the
// session, and ending it clears storage. MockClient + in-memory storage only
// (CLAUDE.md rule 10).

import 'dart:async';
import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/core/session_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(String code, int status, [Map<String, Object?> details = const {}]) => _json({
      'error': {'code': code, 'message_en': code, 'message_hi': code, 'details': details},
    }, status);

/// A token with a readable `exp`, as the server issues (the app never
/// verifies it; it only reads `exp` to renew early).
String _jwt(DateTime expiry, [String tag = 'x']) {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256'})}.${part({'exp': expiry.millisecondsSinceEpoch ~/ 1000, 'tag': tag})}.sig';
}

final _later = DateTime.now().add(const Duration(minutes: 14));
final _staleToken = _jwt(_later, 'stale');
final _freshToken = _jwt(_later, 'fresh');

const _customer = {'id': 'c1', 'name': 'Anita', 'balance_paise': 0, 'created_at': '2026-11-30T10:00:00+00:00'};

class _Harness {
  _Harness(this.handler);

  final Future<http.Response> Function(http.Request request) handler;
  final store = FakeKeyValueStore();
  final ended = <String>[];
  var refreshCalls = 0;

  late final MockClient client = MockClient((request) async {
    if (request.url.path == '/v1/auth/refresh') refreshCalls++;
    return handler(request);
  });
  late final auth = AuthRepository(
    apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
    secureStorage: SecureStorage(store: store),
  );
  late final ledger = LedgerRepository(
    apiClient: BahiApiClient(client: client, baseUrl: 'http://test'),
    secureStorage: SecureStorage(store: store),
  );
  late final session = SessionManager(authRepository: auth, onSessionEnded: ended.add);

  Future<void> start([String? token]) async {
    await SecureStorage(store: store).loadOrCreateDeviceKeyPair();
    await SecureStorage(store: store).saveSession(StoredSession(
      accessToken: token ?? _staleToken,
      refreshToken: 'refresh-1',
      tenantId: 't',
      userId: 'u',
      deviceId: 'd',
      role: 'OWNER',
      seqPrefix: 'A',
    ));
    session.adopt(token ?? _staleToken);
    ledger.tokenSource = session;
    auth.tokenSource = session;
  }

  Future<StoredSession?> saved() => SecureStorage(store: store).readSession();
}

http.Response _renewed([String access = '']) =>
    _json({'access_token': access.isEmpty ? _freshToken : access, 'refresh_token': 'refresh-2', 'expires_in_s': 900}, 200);

void main() {
  test('an expired token is renewed ONCE for concurrent requests, and each is resent with the new token', () async {
    final renewal = Completer<void>();
    late final _Harness h;
    h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        await renewal.future; // hold the renewal open while both requests wait on it
        return _renewed();
      }
      final bearer = request.headers['Authorization'];
      if (bearer == 'Bearer $_staleToken') return _error('AUTH_INVALID', 401);
      expect(bearer, 'Bearer $_freshToken');
      return _json([_customer], 200);
    });
    await h.start();

    final both = Future.wait([h.ledger.listCustomers('ignored'), h.ledger.listCustomers('ignored')]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    renewal.complete();
    final results = await both;

    expect(results.map((r) => r.single.name), ['Anita', 'Anita']);
    expect(h.refreshCalls, 1, reason: 'two renewals with one token would look like theft');
    expect((await h.saved())!.refreshToken, 'refresh-2');
  });

  test('a refusal that arrives AFTER another request already renewed uses that token, not a second renewal',
      () async {
    final slowReply = Completer<void>();
    var staleSeen = 0;
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') return _renewed();
      if (request.headers['Authorization'] == 'Bearer $_staleToken') {
        staleSeen++;
        // The FIRST stale request is answered only after the second one has
        // been refused, renewed and resent.
        if (staleSeen == 1) await slowReply.future;
        return _error('AUTH_INVALID', 401);
      }
      return _json([_customer], 200);
    });
    await h.start();

    final slow = h.ledger.listCustomers('ignored');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await h.ledger.listCustomers('ignored'); // 401, renews, resends -- done
    slowReply.complete();
    await slow;

    expect(staleSeen, 2);
    expect(h.refreshCalls, 1, reason: 'the late refusal reuses the token already renewed');
  });

  test('a signed write refused as expired is resent once: same body, fresh signature and nonce', () async {
    final attempts = <http.Request>[];
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') return _renewed();
      attempts.add(request);
      if (attempts.length == 1) return _error('AUTH_INVALID', 401);
      return _json({'txn_id': 'x', 'new_balance_paise': 0}, 201);
    });
    await h.start();

    await h.ledger.payOut(
      accessToken: 'ignored',
      supplierId: 's1',
      amountPaise: 500,
      method: 'CASH',
      occurredAt: DateTime.utc(2026, 11, 30),
      businessDate: '2026-11-30',
      idempotencyKey: 'key-1',
    );

    expect(attempts, hasLength(2));
    expect(attempts[1].body, attempts[0].body, reason: 'same bytes, so the same idempotency key');
    expect(jsonDecode(attempts[1].body)['idempotency_key'], 'key-1');
    expect(attempts[1].headers['X-Device-Nonce'], isNot(attempts[0].headers['X-Device-Nonce']));
    expect(attempts[1].headers['Authorization'], 'Bearer $_freshToken');
  });

  test('a lost connection is NEVER resent automatically, and nothing is renewed or signed out', () async {
    var sends = 0;
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') return _renewed();
      sends++;
      throw http.ClientException('connection reset');
    });
    await h.start();

    await expectLater(
      h.ledger.payOut(
        accessToken: 'ignored',
        supplierId: 's1',
        amountPaise: 500,
        method: 'CASH',
        occurredAt: DateTime.utc(2026, 11, 30),
        businessDate: '2026-11-30',
        idempotencyKey: 'key-1',
      ),
      throwsA(isA<http.ClientException>()),
    );
    expect(sends, 1, reason: 'it may have reached the server: only the screen may resend, with the same key');
    expect(h.refreshCalls, 0);
    expect(h.ended, isEmpty);
    expect(await h.saved(), isNotNull);
  });

  test('other refusals are not resent (a server error, a bad signature)', () async {
    for (final (code, status) in [('INTERNAL', 500), ('DEVICE_ASSERTION_INVALID', 401)]) {
      var sends = 0;
      final h = _Harness((request) async {
        if (request.url.path == '/v1/auth/refresh') return _renewed();
        sends++;
        return _error(code, status);
      });
      await h.start();
      await expectLater(h.ledger.listCustomers('ignored'), throwsA(anything));
      expect(sends, 1, reason: code);
      expect(h.refreshCalls, 0, reason: code);
    }
  });

  test('a still-refused request after renewal is not resent again (no loop)', () async {
    var sends = 0;
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') return _renewed();
      sends++;
      return _error('AUTH_INVALID', 401);
    });
    await h.start();
    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<ApiException>()));
    expect(sends, 2);
    expect(h.refreshCalls, 1);
  });

  test('a token about to expire is renewed BEFORE it is used', () async {
    final soon = _jwt(DateTime.now().add(const Duration(seconds: 30)), 'soon');
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') return _renewed();
      expect(request.headers['Authorization'], 'Bearer $_freshToken');
      return _json([_customer], 200);
    });
    await h.start(soon);
    await h.ledger.listCustomers('ignored');
    expect(h.refreshCalls, 1);
  });

  test('a refused renewal ends the session: storage cleared, told once, callers get SessionEndedException', () async {
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        return _error('AUTH_INVALID', 401, {'reason': 'token_reuse_detected'});
      }
      return _error('AUTH_INVALID', 401);
    });
    await h.start();

    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
    expect(h.ended, ['token_reuse_detected'], reason: 'told once');
    expect(await h.saved(), isNull);
    expect(h.refreshCalls, 1, reason: 'an ended session is not renewed again');
  });

  test('a renewal that fails for lack of network keeps the session and the device key', () async {
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') throw http.ClientException('offline');
      return _error('AUTH_INVALID', 401);
    });
    await h.start();
    final key = await SecureStorage(store: h.store).loadOrCreateDeviceKeyPair();

    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<http.ClientException>()));
    expect(h.ended, isEmpty);
    expect(await h.saved(), isNotNull);
    final sameKey = await SecureStorage(store: h.store).loadOrCreateDeviceKeyPair();
    expect(sameKey.publicKeyDerBase64(), key.publicKeyDerBase64());
  });

  test('a renewal refused for a bad device signature (e.g. a wrong phone clock) does not sign out', () async {
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        return _error('DEVICE_ASSERTION_INVALID', 401, {'reason': 'stale_timestamp'});
      }
      return _error('AUTH_INVALID', 401);
    });
    await h.start();
    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<ApiException>()));
    expect(h.ended, isEmpty);
    expect(await h.saved(), isNotNull);
  });

  test('a lost renewal response is retried ONCE, promptly, and the retry succeeds', () async {
    var renewals = 0;
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        if (++renewals == 1) throw http.ClientException('response lost');
        return _renewed();
      }
      if (request.headers['Authorization'] == 'Bearer $_staleToken') return _error('AUTH_INVALID', 401);
      return _json([_customer], 200);
    });
    await h.start();
    final result = await h.ledger.listCustomers('ignored');
    expect(result.single.name, 'Anita');
    expect(h.refreshCalls, 2, reason: 'one prompt retry, inside the server 60 s grace');
    expect(h.ended, isEmpty);
  });

  test('a sign-out during a renewal: the late result is dropped and nobody is told the session ended',
      () async {
    final gate = Completer<void>();
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        await gate.future;
        return _renewed();
      }
      return _error('AUTH_INVALID', 401);
    });
    await h.start();
    final pending = h.ledger.listCustomers('ignored');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    h.session.reset(); // the user signs out
    await h.auth.signOut();
    gate.complete();
    await expectLater(pending, throwsA(isA<SessionEndedException>()));
    expect(await h.saved(), isNull, reason: 'storage stays cleared');
    expect(h.ended, isEmpty, reason: 'the user chose this; it is not a server-side end');
  });

  test('a renewal that started before a reset is dropped even if storage still holds that session',
      () async {
    final gate = Completer<void>();
    final h = _Harness((request) async {
      if (request.url.path == '/v1/auth/refresh') {
        await gate.future;
        return _renewed();
      }
      if (request.headers['Authorization'] == 'Bearer $_staleToken') return _error('AUTH_INVALID', 401);
      return _json([_customer], 200);
    });
    await h.start();
    final pending = h.ledger.listCustomers('ignored');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    h.session.reset(); // e.g. a sign-out whose storage clear failed
    gate.complete();
    await expectLater(pending, throwsA(isA<SessionEndedException>()),
        reason: 'the late token belongs to the session that was reset');
  });

  group('offline limit (F7.3)', () {
    http.Response offlineRefusal() => _error('AUTH_INVALID', 401, {'reason': 'offline_limit_exceeded', 'days': 14});

    test('ends only the session: device key and other local data survive, and nothing loops', () async {
      final h = _Harness((request) async {
        if (request.url.path == '/v1/auth/refresh') return offlineRefusal();
        return offlineRefusal(); // the access-token check says the same
      });
      await h.start();
      // The app keeps no local records in secure storage today; this stands for any
      // non-session key (e.g. future pending entries) -- only session keys may go.
      await h.store.write('bahi.other_local_record', 'x');
      final key = await SecureStorage(store: h.store).loadDeviceKeyPair();

      await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
      await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));

      expect(h.ended, ['offline_limit_exceeded']);
      expect(await h.saved(), isNull, reason: 'the session is over');
      final kept = await SecureStorage(store: h.store).loadDeviceKeyPair();
      expect(kept?.publicKeyDerBase64(), key!.publicKeyDerBase64(), reason: 'same phone, same device');
      expect(h.store.keys, contains('bahi.other_local_record'), reason: 'only session keys are cleared');
      expect(h.refreshCalls, 1, reason: 'no renewal loop');
    });

    test('a money write is not retried after the session ends', () async {
      final writes = <http.Request>[];
      final h = _Harness((request) async {
        if (request.url.path == '/v1/auth/refresh') return offlineRefusal();
        writes.add(request);
        return offlineRefusal();
      });
      await h.start();
      await expectLater(
        h.ledger.payOut(accessToken: 'ignored', supplierId: 's1', amountPaise: 500, method: 'CASH',
            occurredAt: DateTime.utc(2026, 11, 30), businessDate: '2026-11-30', idempotencyKey: 'key-1'),
        throwsA(isA<SessionEndedException>()),
      );
      expect(writes, hasLength(1), reason: 'refused before it happened; never sent again');
    });

    test('the OTP sign-in that follows uses the same device key', () async {
      String? sentKey;
      final h = _Harness((request) async {
        if (request.url.path == '/v1/auth/refresh') return offlineRefusal();
        if (request.url.path == '/v1/auth/otp/verify') {
          sentKey = (jsonDecode(request.body) as Map<String, dynamic>)['device_public_key_b64'] as String;
          return _json({
            'access_token': _freshToken, 'refresh_token': 'r2', 'expires_in_s': 900, 'tenant_id': 't',
            'user_id': 'u', 'device_id': 'd', 'role': 'OWNER', 'seq_prefix': 'A', 'needs_pin_setup': false,
          }, 200);
        }
        return offlineRefusal();
      });
      await h.start();
      final key = await SecureStorage(store: h.store).loadDeviceKeyPair();
      await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
      await h.auth.verifyOtpAndSignIn(requestId: 'r', code: '123456', phone: '9876543210');
      expect(sentKey, key!.publicKeyDerBase64());
    });

    test('any other session end still clears everything (unchanged)', () async {
      final h = _Harness((request) async {
        if (request.url.path == '/v1/auth/refresh') {
          return _error('AUTH_INVALID', 401, {'reason': 'token_reuse_detected'});
        }
        return _error('AUTH_INVALID', 401);
      });
      await h.start();
      await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
      expect(await SecureStorage(store: h.store).loadDeviceKeyPair(), isNull);
    });
  });

  test('a revoked device ends the session from any request', () async {
    final h = _Harness((request) async => _error('DEVICE_REVOKED', 403));
    await h.start();
    await expectLater(h.ledger.listCustomers('ignored'), throwsA(isA<SessionEndedException>()));
    expect(h.ended, ['device_revoked']);
    expect(await h.saved(), isNull);
  });
}
