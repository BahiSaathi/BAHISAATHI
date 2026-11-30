import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../fakes/fake_key_value_store.dart';

void main() {
  const date = '2026-11-30';
  final occurredAt = DateTime.utc(2026, 11, 30, 10);

  test(
    'retries the same live attempt with the same key after a lost response',
    () async {
      final values = <Map<String, dynamic>>[];
      var calls = 0;
      final client = MockClient((request) async {
        values.add(jsonDecode(request.body) as Map<String, dynamic>);
        calls++;
        if (calls == 1) throw http.ClientException('response lost');
        return http.Response(
          '{"txn_id":"txn-1","new_balance_paise":2500}',
          201,
          headers: const {'content-type': 'application/json'},
        );
      });
      final repo = LedgerRepository(
        apiClient: BahiApiClient(client: client, baseUrl: kApiBaseUrl),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      );

      Future<RecordTxnResult> attempt() => repo.recordUdhaar(
        accessToken: 'token',
        customerId: 'customer-1',
        amountPaise: 2500,
        note: 'milk',
        occurredAt: occurredAt,
        businessDate: date,
        idempotencyKey: 'same-key',
      );

      await expectLater(attempt(), throwsA(isA<http.ClientException>()));
      final result = await attempt();
      expect(result.txnId, 'txn-1');
      expect(values, hasLength(2));
      expect(values[1], values[0]);
      expect(values[1]['idempotency_key'], 'same-key');
    },
  );

  test(
    'after process restart, replays stored request and refuses the new form',
    () async {
      final store = FakeKeyValueStore();
      final storage = SecureStorage(store: store);
      const session = StoredSession(
        accessToken: 'token',
        refreshToken: 'refresh',
        tenantId: 'shop',
        userId: 'owner',
        deviceId: 'device',
        role: 'OWNER',
        seqPrefix: 'A',
      );
      await storage.saveSession(session);
      final bodies = <Map<String, dynamic>>[];
      final paths = <String>[];
      var first = true;
      final firstRepo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((_) async {
            if (first) {
              first = false;
              throw http.ClientException('response lost');
            }
            return http.Response('', 500);
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      final original = firstRepo.recordUdhaar(
        accessToken: 'token',
        customerId: 'customer-old',
        amountPaise: 1000,
        note: 'old entry',
        occurredAt: occurredAt,
        businessDate: date,
        idempotencyKey: 'original-key',
      );
      await expectLater(original, throwsA(isA<http.ClientException>()));

      final restartedRepo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((request) async {
            bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
            paths.add(request.url.path);
            return http.Response(
              '{"txn_id":"txn-old","new_balance_paise":1000}',
              201,
              headers: const {'content-type': 'application/json'},
            );
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        restartedRepo.recordUdhaar(
          accessToken: 'token',
          customerId: 'customer-new',
          amountPaise: 9000,
          note: 'new entry',
          occurredAt: occurredAt.add(const Duration(minutes: 1)),
          businessDate: date,
          idempotencyKey: 'new-key',
        ),
        throwsA(isA<PendingMoneyWriteRecovered>()),
      );
      expect(bodies, hasLength(1));
      expect(paths.single, contains('customer-old'));
      expect(bodies.single['amount_paise'], 1000);
      expect(bodies.single['idempotency_key'], 'original-key');
      expect(await storage.readPendingMoneyWrite('udhaar'), isNull);
    },
  );

  test(
    'does not replay a pending entry when the signed-in identity changed',
    () async {
      final store = FakeKeyValueStore();
      final storage = SecureStorage(store: store);
      const firstSession = StoredSession(
        accessToken: 'a',
        refreshToken: 'ra',
        tenantId: 'shop-a',
        userId: 'owner-a',
        deviceId: 'device-a',
        role: 'OWNER',
        seqPrefix: 'A',
      );
      const otherSession = StoredSession(
        accessToken: 'b',
        refreshToken: 'rb',
        tenantId: 'shop-a',
        userId: 'helper-b',
        deviceId: 'device-a',
        role: 'HELPER',
        seqPrefix: 'A',
      );
      await storage.saveSession(firstSession);
      final firstRepo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient(
            (_) async => throw http.ClientException('response lost'),
          ),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        firstRepo.recordUdhaar(
          accessToken: 'a',
          customerId: 'customer-a',
          amountPaise: 1000,
          occurredAt: occurredAt,
          businessDate: date,
          idempotencyKey: 'key-a',
        ),
        throwsA(isA<http.ClientException>()),
      );

      await storage.saveSession(otherSession);
      var requests = 0;
      final otherRepo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((_) async {
            requests++;
            return http.Response('', 500);
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        otherRepo.recordUdhaar(
          accessToken: 'b',
          customerId: 'customer-b',
          amountPaise: 9000,
          occurredAt: occurredAt,
          businessDate: date,
          idempotencyKey: 'key-b',
        ),
        throwsA(isA<PendingMoneyWriteIdentityMismatch>()),
      );
      expect(requests, 0);
      expect(await storage.readPendingMoneyWrite('udhaar'), isNotNull);
    },
  );

  test(
    'retains the request after an ambiguous 408 and replays its original key',
    () async {
      final storage = SecureStorage(store: FakeKeyValueStore());
      final bodies = <Map<String, dynamic>>[];
      var calls = 0;
      final repo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((request) async {
            bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
            calls++;
            if (calls == 1) {
              return http.Response(
                '{"error":{"code":"TIMEOUT","message_en":"Timed out","message_hi":"Timeout","details":{}}}',
                408,
                headers: const {'content-type': 'application/json'},
              );
            }
            return http.Response(
              '{"txn_id":"txn-1","new_balance_paise":1000}',
              201,
              headers: const {'content-type': 'application/json'},
            );
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      Future<RecordTxnResult> attempt() => repo.recordUdhaar(
        accessToken: 'token',
        customerId: 'customer-1',
        amountPaise: 1000,
        occurredAt: occurredAt,
        businessDate: date,
        idempotencyKey: 'timeout-key',
      );

      await expectLater(attempt(), throwsA(isA<ApiException>()));
      expect(await storage.readPendingMoneyWrite('udhaar'), isNotNull);
      expect((await attempt()).txnId, 'txn-1');
      expect(bodies[1]['idempotency_key'], 'timeout-key');
      expect(bodies[1], bodies[0]);
    },
  );

  test(
    'blocks malformed pending data without sending or deleting it',
    () async {
      final storage = SecureStorage(store: FakeKeyValueStore());
      await storage.savePendingMoneyWrite('udhaar', 'not-json');
      var requests = 0;
      final repo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((_) async {
            requests++;
            return http.Response('', 500);
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        repo.recordUdhaar(
          accessToken: 'token',
          customerId: 'customer',
          amountPaise: 1000,
          occurredAt: occurredAt,
          businessDate: date,
          idempotencyKey: 'new-key',
        ),
        throwsA(isA<PendingMoneyWriteCorrupt>()),
      );
      expect(requests, 0);
      expect(await storage.readPendingMoneyWrite('udhaar'), 'not-json');
    },
  );

  test('blocks a wrapped pending record with invalid scalar types', () async {
    final store = FakeKeyValueStore();
    final storage = SecureStorage(store: store);
    const session = StoredSession(
      accessToken: 'token',
      refreshToken: 'refresh',
      tenantId: 'shop',
      userId: 'owner',
      deviceId: 'device',
      role: 'OWNER',
      seqPrefix: 'A',
    );
    await storage.saveSession(session);
    await storage.savePendingMoneyWrite(
      'udhaar',
      jsonEncode({
        'version': 1,
        'identity': {
          'tenant_id': 'shop',
          'user_id': 'owner',
          'device_id': 'device',
        },
        'request': {
          'customer_id': 'customer',
          'amount_paise': '1000',
          'note': null,
          'occurred_at': occurredAt.toIso8601String(),
          'business_date': date,
          'idempotency_key': 'stored-key',
        },
      }),
    );
    var requests = 0;
    final repo = LedgerRepository(
      apiClient: BahiApiClient(
        client: MockClient((_) async {
          requests++;
          return http.Response('', 500);
        }),
        baseUrl: kApiBaseUrl,
      ),
      secureStorage: storage,
    );
    await expectLater(
      repo.recordUdhaar(
        accessToken: 'token',
        customerId: 'customer',
        amountPaise: 1000,
        occurredAt: occurredAt,
        businessDate: date,
        idempotencyKey: 'new-key',
      ),
      throwsA(isA<PendingMoneyWriteCorrupt>()),
    );
    expect(requests, 0);
    expect(await storage.readPendingMoneyWrite('udhaar'), isNotNull);
  });

  test(
    'does not replay an unscoped request after the repository restarts',
    () async {
      final store = FakeKeyValueStore();
      final storage = SecureStorage(store: store);
      final firstRepo = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient(
            (_) async => throw http.ClientException('response lost'),
          ),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        firstRepo.recordUdhaar(
          accessToken: 'unscoped-token',
          customerId: 'customer',
          amountPaise: 1000,
          occurredAt: occurredAt,
          businessDate: date,
          idempotencyKey: 'unscoped-key',
        ),
        throwsA(isA<http.ClientException>()),
      );
      var requests = 0;
      final restarted = LedgerRepository(
        apiClient: BahiApiClient(
          client: MockClient((_) async {
            requests++;
            return http.Response('', 500);
          }),
          baseUrl: kApiBaseUrl,
        ),
        secureStorage: storage,
      );
      await expectLater(
        restarted.recordUdhaar(
          accessToken: 'other-token',
          customerId: 'other-customer',
          amountPaise: 9000,
          occurredAt: occurredAt,
          businessDate: date,
          idempotencyKey: 'other-key',
        ),
        throwsA(isA<PendingMoneyWriteIdentityMismatch>()),
      );
      expect(requests, 0);
      expect(await storage.readPendingMoneyWrite('udhaar'), isNotNull);
    },
  );
}
