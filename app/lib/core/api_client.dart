/// A thin client for the BahiSaathi backend.
///
/// Every shape here is copied directly from
/// `backend/src/bahisaathi/api/schemas.py` and
/// `backend/src/bahisaathi/api/routes_auth.py` / `routes_shop.py` — field
/// names, optionality and the error envelope all match what the server
/// actually sends, not a guess at a REST convention.
///
/// The customer/ledger/dashboard methods below (Milestone 3) are instead
/// copied from the written API contract for that work, because the backend
/// side of it is being built in parallel against the same contract rather
/// than already existing to read from. Field names and shapes here must be
/// reconciled against the real backend once both land, the same way the
/// auth ones above were once read from real server code.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

/// Where the backend is reached. `make run` serves on :8000.
///
/// Overridable at build time, with no code edit, because the right value is
/// a packaging decision and differs per target:
///
///     flutter run --dart-define=BAHI_API_BASE_URL=http://192.168.1.5:8000
///
/// The three cases:
///
///  * **Android emulator** — the default here, and what this app is tested
///    on. `10.0.2.2` is the emulator's special alias for the *host*
///    machine's loopback. `127.0.0.1` inside the emulator is the emulator's
///    own loopback and never reaches the backend on the dev machine, which
///    is why it is not the default any more.
///  * **A physical phone** on the same Wi-Fi — no loopback alias exists at
///    all, so this must be overridden with the dev machine's LAN address
///    (and the backend bound to `0.0.0.0`, not `127.0.0.1`). That host also
///    has to be added to `android/app/src/main/res/xml/
///    network_security_config.xml` while it is in use, since it is plain
///    `http://`.
///  * **A deployed backend** — override with the real `https://` origin.
///    This is the only case that needs no cleartext exception, and the one
///    a real release must use.
///
/// `BahiApiClient`'s `baseUrl` constructor argument still overrides this at
/// runtime, which is how tests point the client at a `MockClient`-backed
/// origin without touching the compile-time default.
const String kApiBaseUrl = String.fromEnvironment(
  'BAHI_API_BASE_URL',
  defaultValue: 'http://10.0.2.2:8000',
);

/// The `{"error": {"code", "message_en", "message_hi", "details"}}` envelope
/// every backend error uses (`core/errors.py`). `messageHi` exists because
/// this is a Hindi-first app — callers should generally show it, not
/// `messageEn`.
class ApiException implements Exception {
  const ApiException({
    required this.statusCode,
    required this.code,
    required this.messageEn,
    required this.messageHi,
    required this.details,
  });

  final int statusCode;
  final String code;
  final String messageEn;
  final String messageHi;
  final Map<String, dynamic> details;

  @override
  String toString() => 'ApiException($code: $messageEn)';
}

/// Raised when the server's response could not even be parsed as the
/// expected shape — a genuinely unexpected failure, not a modelled one.
class ApiProtocolException implements Exception {
  const ApiProtocolException(this.message);
  final String message;

  @override
  String toString() => 'ApiProtocolException($message)';
}

class OtpRequestResult {
  const OtpRequestResult({
    required this.requestId,
    required this.expiresInS,
    required this.deliveredToPhone,
    required this.sender,
  });
  final String requestId;
  final int expiresInS;
  final bool deliveredToPhone;
  final String sender;
}

class SignInResult {
  const SignInResult({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresInS,
    required this.tenantId,
    required this.userId,
    required this.deviceId,
    required this.role,
    required this.seqPrefix,
    required this.needsPinSetup,
  });
  final String accessToken;
  final String refreshToken;
  final int expiresInS;
  final String tenantId;
  final String userId;
  final String deviceId;
  final String role;
  final String seqPrefix;
  final bool needsPinSetup;
}

class CreateShopResult {
  const CreateShopResult({
    required this.tenantId,
    required this.ownerUserId,
    required this.recoveryCode,
  });
  final String tenantId;
  final String ownerUserId;

  /// Shown once. The server keeps only its hash — there is no "show it
  /// again" screen to build, because there is nothing left on the server to
  /// show.
  final String recoveryCode;
}

/// One row of `GET /v1/customers` (and of `bootstrap()`'s `customers`
/// array). `balancePaise` positive means the customer owes the shop money
/// ("you'll get") — never a `double`, the field is integer paise end to end.
class CustomerSummary {
  const CustomerSummary({
    required this.id,
    required this.name,
    required this.phone,
    required this.balancePaise,
  });

  final String id;
  final String name;
  final String? phone;
  final int balancePaise;

  factory CustomerSummary.fromJson(Map<String, dynamic> json) =>
      CustomerSummary(
        id: json['id'] as String,
        name: json['name'] as String,
        phone: json['phone'] as String?,
        balancePaise: json['balance_paise'] as int,
      );
}

/// `GET /v1/customers/{id}` — the summary plus the one field that list
/// endpoint doesn't carry.
class CustomerDetail {
  const CustomerDetail({
    required this.id,
    required this.name,
    required this.phone,
    required this.balancePaise,
    required this.creditLimitPaise,
  });

  final String id;
  final String name;
  final String? phone;
  final int balancePaise;
  final int creditLimitPaise;

  factory CustomerDetail.fromJson(Map<String, dynamic> json) =>
      CustomerDetail(
        id: json['id'] as String,
        name: json['name'] as String,
        phone: json['phone'] as String?,
        balancePaise: json['balance_paise'] as int,
        creditLimitPaise: json['credit_limit_paise'] as int,
      );
}

/// One row of `GET /v1/customers/{id}/ledger`. `amountPaise` is signed —
/// this customer's own accounts-receivable line for the transaction, not a
/// bill or payment total.
class LedgerEntry {
  const LedgerEntry({
    required this.txnId,
    required this.kind,
    required this.amountPaise,
    required this.note,
    required this.occurredAt,
    required this.recordedAt,
  });

  final String txnId;

  /// "SALE" | "PAYMENT_IN" | "OPENING".
  final String kind;
  final int amountPaise;
  final String? note;

  /// Device time, untrusted — kept as the raw ISO 8601 string the server
  /// sent, display-only here.
  final String occurredAt;

  /// Server time, authoritative for ordering.
  final String recordedAt;

  factory LedgerEntry.fromJson(Map<String, dynamic> json) => LedgerEntry(
        txnId: json['txn_id'] as String,
        kind: json['kind'] as String,
        amountPaise: json['amount_paise'] as int,
        note: json['note'] as String?,
        occurredAt: json['occurred_at'] as String,
        recordedAt: json['recorded_at'] as String,
      );
}

class CreateCustomerResult {
  const CreateCustomerResult({required this.customerId});
  final String customerId;
}

/// The response shape shared by `POST .../udhaar` and `POST .../payments`.
class RecordTxnResult {
  const RecordTxnResult({required this.txnId, required this.newBalancePaise});

  final String txnId;
  final int newBalancePaise;

  factory RecordTxnResult.fromJson(Map<String, dynamic> json) =>
      RecordTxnResult(
        txnId: json['txn_id'] as String,
        newBalancePaise: json['new_balance_paise'] as int,
      );
}

/// `GET /v1/dashboard/summary` for one business date.
class DashboardSummary {
  const DashboardSummary({
    required this.totalPaise,
    required this.moneyInPaise,
    required this.moneyOutPaise,
  });

  final int totalPaise;
  final int moneyInPaise;
  final int moneyOutPaise;

  factory DashboardSummary.fromJson(Map<String, dynamic> json) =>
      DashboardSummary(
        totalPaise: json['total_paise'] as int,
        moneyInPaise: json['money_in_paise'] as int,
        moneyOutPaise: json['money_out_paise'] as int,
      );
}

class BahiApiClient {
  BahiApiClient({http.Client? client, String? baseUrl})
      : _client = client ?? http.Client(),
        _baseUrl = baseUrl ?? kApiBaseUrl;

  final http.Client _client;
  final String _baseUrl;

  Uri _uri(String path) => Uri.parse('$_baseUrl$path');

  Future<OtpRequestResult> requestOtp(String phone) async {
    final body = await _postJson('/v1/auth/otp/request', {'phone': phone});
    return OtpRequestResult(
      requestId: body['request_id'] as String,
      expiresInS: body['expires_in_s'] as int,
      deliveredToPhone: body['delivered_to_phone'] as bool,
      sender: body['sender'] as String,
    );
  }

  Future<SignInResult> verifyOtp({
    required String requestId,
    required String code,
    required String phone,
    required String devicePublicKeyB64,
    required String deviceKind,
  }) async {
    final body = await _postJson('/v1/auth/otp/verify', {
      'request_id': requestId,
      'code': code,
      'phone': phone,
      'device_public_key_b64': devicePublicKeyB64,
      'device_kind': deviceKind,
    });
    return SignInResult(
      accessToken: body['access_token'] as String,
      refreshToken: body['refresh_token'] as String,
      expiresInS: body['expires_in_s'] as int,
      tenantId: body['tenant_id'] as String,
      userId: body['user_id'] as String,
      deviceId: body['device_id'] as String,
      role: body['role'] as String,
      seqPrefix: body['seq_prefix'] as String,
      needsPinSetup: body['needs_pin_setup'] as bool,
    );
  }

  Future<CreateShopResult> createShop({
    required String shopName,
    required String ownerPhone,
    required String ownerName,
  }) async {
    final body = await _postJson(
      '/v1/shops',
      {
        'shop_name': shopName,
        'owner_phone': ownerPhone,
        'owner_name': ownerName,
      },
      expectedStatus: 201,
    );
    return CreateShopResult(
      tenantId: body['tenant_id'] as String,
      ownerUserId: body['owner_user_id'] as String,
      recoveryCode: body['recovery_code'] as String,
    );
  }

  /// `GET /v1/bootstrap` — the full snapshot for a signed-in device. Real
  /// shop/settings data exists today; `customers` is real too as of
  /// Milestone 3 (see `CustomerSummary`) — `products`/etc. still come back
  /// as empty arrays until their own migration lands, which is a true
  /// statement about the server, not something to paper over.
  Future<Map<String, dynamic>> bootstrap(String accessToken) =>
      _getJson('/v1/bootstrap', accessToken: accessToken);

  Future<CreateCustomerResult> createCustomer({
    required String accessToken,
    required String name,
    String? phone,
    int creditLimitPaise = 0,
    int openingBalancePaise = 0,
  }) async {
    final body = await _postJson(
      '/v1/customers',
      {
        'name': name,
        'phone': phone,
        'credit_limit_paise': creditLimitPaise,
        'opening_balance_paise': openingBalancePaise,
      },
      accessToken: accessToken,
    );
    return CreateCustomerResult(customerId: body['customer_id'] as String);
  }

  Future<List<CustomerSummary>> listCustomers(String accessToken) async {
    final body = await _getJson('/v1/customers', accessToken: accessToken);
    final list = (body['customers'] as List).cast<Map<String, dynamic>>();
    return list.map(CustomerSummary.fromJson).toList();
  }

  Future<CustomerDetail> getCustomer(
    String accessToken,
    String customerId,
  ) async {
    final body = await _getJson(
      '/v1/customers/$customerId',
      accessToken: accessToken,
    );
    return CustomerDetail.fromJson(body);
  }

  Future<List<LedgerEntry>> customerLedger(
    String accessToken,
    String customerId,
  ) async {
    final body = await _getJson(
      '/v1/customers/$customerId/ledger',
      accessToken: accessToken,
    );
    final list = (body['entries'] as List).cast<Map<String, dynamic>>();
    return list.map(LedgerEntry.fromJson).toList();
  }

  /// `POST /v1/customers/{id}/udhaar`. `idempotencyKey` belongs to the
  /// screen's write *attempt*, not to this call: a retry of the same attempt
  /// must send the same key (and the same `amountPaise`, `note`,
  /// `occurredAt` and `businessDate`, which the server hashes into
  /// `content_hash` alongside it) so the server replays the stored result
  /// instead of recording a second transaction. This method just sends
  /// whatever it is given — see `LedgerRepository.recordUdhaar`.
  Future<RecordTxnResult> recordUdhaar({
    required String accessToken,
    required String customerId,
    required int amountPaise,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final body = await _postJson(
      '/v1/customers/$customerId/udhaar',
      {
        'amount_paise': amountPaise,
        'note': note,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
    );
    return RecordTxnResult.fromJson(body);
  }

  /// `POST /v1/customers/{id}/payments`.
  Future<RecordTxnResult> recordPayment({
    required String accessToken,
    required String customerId,
    required int amountPaise,
    required String method,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final body = await _postJson(
      '/v1/customers/$customerId/payments',
      {
        'amount_paise': amountPaise,
        'method': method,
        'note': note,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
    );
    return RecordTxnResult.fromJson(body);
  }

  /// `GET /v1/dashboard/summary?business_date=...` — always passed
  /// explicitly from the device's own local date, per CLAUDE.md's
  /// `business_date` rule; this method never defaults it server-side.
  Future<DashboardSummary> dashboardSummary(
    String accessToken,
    String businessDate,
  ) async {
    final body = await _getJson(
      '/v1/dashboard/summary?business_date=$businessDate',
      accessToken: accessToken,
    );
    return DashboardSummary.fromJson(body);
  }

  Future<Map<String, dynamic>> _getJson(
    String path, {
    String? accessToken,
  }) async {
    final response = await _client.get(
      _uri(path),
      headers: {
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      },
    );
    return _decodeOrThrow(response);
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> payload, {
    int expectedStatus = 200,
    String? accessToken,
  }) async {
    final response = await _client.post(
      _uri(path),
      headers: {
        'Content-Type': 'application/json',
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      },
      body: jsonEncode(payload),
    );
    return _decodeOrThrow(response, expectedStatus: expectedStatus);
  }

  Map<String, dynamic> _decodeOrThrow(
    http.Response response, {
    int expectedStatus = 200,
  }) {
    late final dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (e) {
      throw ApiProtocolException(
        'response was not valid JSON (status ${response.statusCode}): $e',
      );
    }

    if (response.statusCode != expectedStatus) {
      if (decoded is Map<String, dynamic> && decoded['error'] is Map) {
        final error = decoded['error'] as Map<String, dynamic>;
        throw ApiException(
          statusCode: response.statusCode,
          code: error['code'] as String? ?? 'UNKNOWN',
          messageEn: error['message_en'] as String? ?? 'Something went wrong.',
          messageHi: error['message_hi'] as String? ?? 'कुछ गड़बड़ हो गई।',
          details: (error['details'] as Map<String, dynamic>?) ?? const {},
        );
      }
      throw ApiProtocolException(
        'unexpected status ${response.statusCode}: ${response.body}',
      );
    }

    if (decoded is! Map<String, dynamic>) {
      throw ApiProtocolException('expected a JSON object, got: $decoded');
    }
    return decoded;
  }

  void close() => _client.close();
}
