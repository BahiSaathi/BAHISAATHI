// Proves exactly which outgoing requests carry the three device-assertion
// headers (`X-Device-Assertion`, `X-Device-Timestamp`, `X-Device-Nonce`) and
// which don't -- a regression here in either direction is a real security
// gap: missing on one of the three money-writing endpoints means the
// backend's new requirement (closing the finding that a bearer token alone
// could write money) breaks the app the moment it lands; present on an
// endpoint that doesn't expect it is dead weight at best.
//
// Same MockClient (`package:http/testing.dart`) + FakeKeyValueStore
// (`test/fakes/`) pattern as the rest of this suite. These go through the
// real `AuthRepository`/`LedgerRepository`, not `BahiApiClient` directly --
// that is what actually decides which calls get signed in the shipped app.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/auth_repository.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../fakes/fake_key_value_store.dart';

const _signedHeaderNames = [
  'X-Device-Assertion',
  'X-Device-Timestamp',
  'X-Device-Nonce',
];

http.Response _json(Object body, int status) => http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

void _expectSigned(Map<String, String>? headers, String path) {
  expect(headers, isNotNull, reason: '$path was never called');
  for (final name in _signedHeaderNames) {
    expect(headers![name], isNotNull, reason: '$path is missing $name');
    expect(headers[name], isNotEmpty, reason: '$path sent an empty $name');
  }
}

void _expectUnsigned(Map<String, String>? headers, String path) {
  expect(headers, isNotNull, reason: '$path was never called');
  for (final name in _signedHeaderNames) {
    expect(headers!.containsKey(name), isFalse,
        reason: '$path unexpectedly sent $name -- the backend does not '
            'check for it there');
  }
}

void main() {
  test(
      'createCustomer, recordUdhaar and recordPayment all send non-empty '
      'device-assertion headers', () async {
    final seenHeaders = <String, Map<String, String>>{};
    final mock = MockClient((request) async {
      seenHeaders[request.url.path] = request.headers;
      if (request.url.path == '/v1/customers') {
        return _json({
          'id': 'c1',
          'name': 'Test Customer',
          'credit_limit_paise': 0,
          'balance_paise': 0,
          'created_at': '2026-01-01T00:00:00+00:00',
        }, 201);
      }
      if (request.url.path.endsWith('/udhaar')) {
        return _json({'txn_id': 't1', 'new_balance_paise': 10000}, 201);
      }
      if (request.url.path.endsWith('/payments')) {
        return _json({'txn_id': 't2', 'new_balance_paise': 0}, 201);
      }
      return http.Response('not found', 404);
    });

    final ledger = LedgerRepository(
      apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

    await ledger.createCustomer(
      accessToken: 'tok',
      name: 'Test Customer',
      idempotencyKey: newIdempotencyKey(),
    );
    await ledger.recordUdhaar(
      accessToken: 'tok',
      customerId: 'cust1',
      amountPaise: 10000,
      occurredAt: DateTime.utc(2026, 1, 1),
      businessDate: '2026-01-01',
      idempotencyKey: 'key-1',
    );
    await ledger.recordPayment(
      accessToken: 'tok',
      customerId: 'cust1',
      amountPaise: 10000,
      method: 'CASH',
      occurredAt: DateTime.utc(2026, 1, 1),
      businessDate: '2026-01-01',
      idempotencyKey: 'key-2',
    );

    _expectSigned(seenHeaders['/v1/customers'], '/v1/customers');
    _expectSigned(seenHeaders['/v1/customers/cust1/udhaar'], '/v1/customers/cust1/udhaar');
    _expectSigned(seenHeaders['/v1/customers/cust1/payments'], '/v1/customers/cust1/payments');
  });

  test(
      'every other existing call -- OTP, shop creation, bootstrap, GET '
      'customers -- sends none of the device-assertion headers', () async {
    final seenHeaders = <String, Map<String, String>>{};
    final mock = MockClient((request) async {
      seenHeaders[request.url.path] = request.headers;
      if (request.url.path == '/v1/auth/otp/request') {
        return _json({
          'request_id': '11111111-1111-1111-1111-111111111111',
          'expires_in_s': 300,
          'delivered_to_phone': false,
          'sender': 'console',
        }, 200);
      }
      if (request.url.path == '/v1/auth/otp/verify') {
        return _json({
          'access_token': 'a',
          'refresh_token': 'r',
          'expires_in_s': 900,
          'tenant_id': '22222222-2222-2222-2222-222222222222',
          'user_id': '33333333-3333-3333-3333-333333333333',
          'device_id': '44444444-4444-4444-4444-444444444444',
          'role': 'OWNER',
          'seq_prefix': 'A',
          'needs_pin_setup': false,
        }, 200);
      }
      if (request.url.path == '/v1/shops') {
        return _json({
          'tenant_id': '22222222-2222-2222-2222-222222222222',
          'owner_user_id': '33333333-3333-3333-3333-333333333333',
          'recovery_code': 'RECOVERY-CODE-XYZ',
        }, 201);
      }
      if (request.url.path == '/v1/bootstrap') {
        return _json({
          'shop': {'id': '2', 'name': 'Sharma Kirana'},
          'users': [],
          'devices': [],
          'policy_version': 0,
          'schema_version': '0002_rls_and_grants',
          'server_seq': 0,
          'customers': [],
          'products': [],
          'suppliers': [],
        }, 200);
      }
      if (request.url.path == '/v1/customers' && request.method == 'GET') {
        return _json(<Object?>[], 200);
      }
      if (request.url.path == '/v1/dashboard/summary') {
        return _json(
          {'total_paise': 0, 'money_in_paise': 0, 'money_out_paise': 0},
          200,
        );
      }
      return http.Response('not found', 404);
    });

    final auth = AuthRepository(
      apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );
    final ledger = LedgerRepository(
      apiClient: BahiApiClient(client: mock, baseUrl: kApiBaseUrl),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

    await auth.requestOtp('9876543210');
    await auth.verifyOtpAndSignIn(
      requestId: '11111111-1111-1111-1111-111111111111',
      code: '123456',
      phone: '9876543210',
    );
    await auth.createShop(
      shopName: 'Sharma Kirana',
      ownerPhone: '9876543210',
      ownerName: 'Ramesh Sharma',
    );
    await auth.bootstrap('tok');
    await ledger.listCustomers('tok');
    await ledger.dashboardSummary('tok', '2026-01-01');

    _expectUnsigned(seenHeaders['/v1/auth/otp/request'], '/v1/auth/otp/request');
    _expectUnsigned(seenHeaders['/v1/auth/otp/verify'], '/v1/auth/otp/verify');
    _expectUnsigned(seenHeaders['/v1/shops'], '/v1/shops');
    _expectUnsigned(seenHeaders['/v1/bootstrap'], '/v1/bootstrap');
    _expectUnsigned(seenHeaders['/v1/customers'], '/v1/customers');
    _expectUnsigned(seenHeaders['/v1/dashboard/summary'], '/v1/dashboard/summary');
  });
}
