/// A thin client for the BahiSaathi backend.
///
/// Every shape here is copied directly from
/// `backend/src/bahisaathi/api/schemas.py` and
/// `backend/src/bahisaathi/api/routes_auth.py` / `routes_shop.py` — field
/// names, optionality and the error envelope all match what the server
/// actually sends, not a guess at a REST convention.
///
/// The customer/ledger/dashboard methods below (Milestone 3) were originally
/// written against a *written contract* instead, because the backend half was
/// being built in parallel rather than existing to read from. That contract
/// turned out to disagree with the server in four places — wrapped list
/// objects that are really bare arrays, and 200s that are really 201s — and
/// none of it surfaced until the app and the server first spoke to each other
/// on a device, because the widget tests mocked the same wrong shapes the
/// client assumed. They are now read from `routes_ledger.py` and `schemas.py`
/// like the auth ones above. Read the server, not a document describing it.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'device_identity.dart';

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

/// `POST /v1/auth/refresh`'s response. Deliberately smaller than
/// [SignInResult] — the refresh endpoint rotates the token pair only, it
/// does not re-state identity the caller already has saved.
class RefreshResult {
  const RefreshResult({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresInS,
  });
  final String accessToken;
  final String refreshToken;
  final int expiresInS;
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

/// One line the device proposes for `POST /v1/sales` (`SaleLineIn`).
///
/// There is deliberately no line total here: the server computes every
/// amount from `qtyBase` and `unitPricePaise` (half-up at the line) and
/// never accepts a total from the client.
class SaleLineInput {
  const SaleLineInput({
    required this.description,
    required this.qtyBase,
    this.unit,
    required this.unitPricePaise,
  });

  final String description;

  /// A decimal *string* with at most three decimals, e.g. `"1.500"` — never a
  /// JSON number, which most clients decode to a float (docs/API.md).
  final String qtyBase;
  final String? unit;
  final int unitPricePaise;

  Map<String, dynamic> toJson() => {
        'description': description,
        'qty_base': qtyBase,
        'unit': unit,
        'unit_price_paise': unitPricePaise,
      };
}

/// `SaleLineOut` — a stored line, with the total the server computed.
class SaleLineRecord {
  const SaleLineRecord({
    required this.seq,
    required this.description,
    required this.qtyBase,
    required this.unit,
    required this.unitPricePaise,
    required this.lineTotalPaise,
  });

  final int seq;
  final String description;
  final String qtyBase;
  final String? unit;
  final int unitPricePaise;
  final int lineTotalPaise;

  factory SaleLineRecord.fromJson(Map<String, dynamic> json) => SaleLineRecord(
        seq: json['seq'] as int,
        description: json['description'] as String,
        qtyBase: json['qty_base'] as String,
        unit: json['unit'] as String?,
        unitPricePaise: json['unit_price_paise'] as int,
        lineTotalPaise: json['line_total_paise'] as int,
      );
}

/// `SaleSummaryOut` (from `GET /v1/sales`) and `SaleOut` (from
/// `POST /v1/sales` and `GET /v1/sales/{id}`), in one type: `lines` is empty
/// and `customerBalancePaise` null for a summary.
///
/// `billNumber` is null and `hasLines` false for udhaar recorded before
/// itemised bills existed — those are real sales too, just without lines.
class SaleRecord {
  const SaleRecord({
    required this.txnId,
    required this.billNumber,
    required this.customerId,
    required this.customerName,
    required this.totalPaise,
    required this.discountPaise,
    required this.cashPaise,
    required this.digitalPaise,
    required this.creditPaise,
    required this.settlement,
    required this.hasLines,
    required this.note,
    required this.occurredAt,
    required this.businessDate,
    required this.recordedAt,
    this.lines = const [],
    this.customerBalancePaise,
  });

  final String txnId;
  final String? billNumber;
  final String? customerId;
  final String? customerName;
  final int totalPaise;
  final int discountPaise;
  final int cashPaise;
  final int digitalPaise;
  final int creditPaise;

  /// `CASH`, `DIGITAL`, `CREDIT` or `SPLIT`.
  final String settlement;
  final bool hasLines;
  final String? note;
  final String occurredAt;

  /// `YYYY-MM-DD`, as the device computed it in Asia/Kolkata.
  final String businessDate;
  final String recordedAt;
  final List<SaleLineRecord> lines;
  final int? customerBalancePaise;

  /// Money actually received for this bill (cash + digital).
  int get receivedPaise => cashPaise + digitalPaise;

  /// Sum of line totals before discount.
  int get subtotalPaise => totalPaise + discountPaise;

  factory SaleRecord.fromJson(Map<String, dynamic> json) => SaleRecord(
        txnId: json['txn_id'] as String,
        billNumber: json['bill_number'] as String?,
        customerId: json['customer_id'] as String?,
        customerName: json['customer_name'] as String?,
        totalPaise: json['total_paise'] as int,
        discountPaise: json['discount_paise'] as int,
        cashPaise: json['cash_paise'] as int,
        digitalPaise: json['digital_paise'] as int,
        creditPaise: json['credit_paise'] as int,
        settlement: json['settlement'] as String,
        hasLines: json['has_lines'] as bool,
        note: json['note'] as String?,
        occurredAt: json['occurred_at'] as String,
        businessDate: json['business_date'] as String,
        recordedAt: json['recorded_at'] as String,
        lines: ((json['lines'] as List?) ?? const [])
            .cast<Map<String, dynamic>>()
            .map(SaleLineRecord.fromJson)
            .toList(),
        customerBalancePaise: json['customer_balance_paise'] as int?,
      );
}

/// `TransactionOut` from `GET /v1/transactions` — one Daybook entry (F2).
///
/// Every money figure is the server's, read from the entry's own ledger
/// lines: a day's [moneyInPaise] always add up to that day's dashboard
/// Money In, because both come from the same lines.
class TransactionRecord {
  const TransactionRecord({
    required this.txnId,
    required this.kind,
    required this.businessDate,
    required this.occurredAt,
    required this.recordedAt,
    required this.partyId,
    required this.partyName,
    required this.billNumber,
    required this.hasLines,
    required this.settlement,
    required this.method,
    required this.totalPaise,
    required this.moneyInPaise,
    required this.moneyOutPaise,
    required this.udhaarChangePaise,
    required this.note,
  });

  final String txnId;

  /// `SALE` (an itemised bill or plain udhaar), `PAYMENT_IN`, `OPENING`.
  final String kind;
  final String businessDate;
  final String occurredAt;
  final String recordedAt;
  final String? partyId;
  final String? partyName;
  final String? billNumber;
  final bool hasLines;
  final String? settlement;
  final String? method;

  /// Bill total for a sale, the amount for a payment, the (signed) opening
  /// balance for an `OPENING` entry.
  final int totalPaise;
  final int moneyInPaise;
  final int moneyOutPaise;

  /// Signed: + added to customers' khata, − taken off it.
  final int udhaarChangePaise;
  final String? note;

  factory TransactionRecord.fromJson(Map<String, dynamic> json) => TransactionRecord(
        txnId: json['txn_id'] as String,
        kind: json['kind'] as String,
        businessDate: json['business_date'] as String,
        occurredAt: json['occurred_at'] as String,
        recordedAt: json['recorded_at'] as String,
        partyId: json['party_id'] as String?,
        partyName: json['party_name'] as String?,
        billNumber: json['bill_number'] as String?,
        hasLines: json['has_lines'] as bool,
        settlement: json['settlement'] as String?,
        method: json['method'] as String?,
        totalPaise: json['total_paise'] as int,
        moneyInPaise: json['money_in_paise'] as int,
        moneyOutPaise: json['money_out_paise'] as int,
        udhaarChangePaise: json['udhaar_change_paise'] as int,
        note: json['note'] as String?,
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

  /// `POST /v1/auth/refresh`. Rotates the token pair for a device that is
  /// already registered.
  ///
  /// Unlike the three money-writing endpoints below, this one does its own
  /// inline device-assertion check (`routes_auth.py`'s `refresh` handler)
  /// instead of going through `verify_request_assertion` — there is no
  /// access token to authenticate the caller with at this point (it is
  /// expired by definition), so the device and tenant are named by their own
  /// headers, `X-Device-Id` and `X-Tenant-Id`, and the assertion is verified
  /// directly against the device they name. No `Authorization` header is
  /// sent, and none is expected.
  Future<RefreshResult> refresh({
    required String refreshToken,
    required String deviceId,
    required String tenantId,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    const path = '/v1/auth/refresh';
    final bodyBytes = Uint8List.fromList(
      utf8.encode(jsonEncode({'refresh_token': refreshToken})),
    );
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'X-Device-Id': deviceId,
      'X-Tenant-Id': tenantId,
      ...deviceKeyPair.signRequest(method: 'POST', path: path, body: bodyBytes),
    };
    final response = await _client.post(_uri(path), headers: headers, body: bodyBytes);
    final body = _decodeOrThrow(response, expectedStatus: 200);
    return RefreshResult(
      accessToken: body['access_token'] as String,
      refreshToken: body['refresh_token'] as String,
      expiresInS: body['expires_in_s'] as int,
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
    // Required unconditionally by `CreateCustomerIn.idempotency_key` --
    // matching `RecordUdhaarIn`/`RecordPaymentIn` exactly, not a fourth
    // convention -- even though a zero-balance create posts no transaction
    // and so has nothing to replay. See `AddCustomerScreen`'s `_PendingCustomer`
    // for where the key is actually minted and reused.
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/customers',
      {
        'name': name,
        'phone': phone,
        'credit_limit_paise': creditLimitPaise,
        'opening_balance_paise': openingBalancePaise,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    // The server answers 201 with the whole created customer, keyed `id` —
    // not 200 with a `customer_id`. Getting this wrong told the shopkeeper the
    // save had failed on a customer that had in fact been created, and the
    // endpoint carries no idempotency key, so tapping Save again duplicated it.
    return CreateCustomerResult(customerId: body['id'] as String);
  }

  Future<List<CustomerSummary>> listCustomers(String accessToken) async {
    final list = await _getJsonList('/v1/customers', accessToken: accessToken);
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
    final list = await _getJsonList(
      '/v1/customers/$customerId/ledger',
      accessToken: accessToken,
    );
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
    required DeviceKeyPair deviceKeyPair,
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
      // 201, not 200. Reading this wrong meant a committed sale was reported
      // to the shopkeeper as a failure — the worst possible direction for a
      // money write to be wrong in.
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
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
    required DeviceKeyPair deviceKeyPair,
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
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return RecordTxnResult.fromJson(body);
  }

  /// `POST /v1/sales` — one itemised bill as ONE server transaction with a
  /// split settlement (D-043). Device-signed, like every money write.
  ///
  /// The server computes line totals, subtotal, total and the udhaar part
  /// (`total − cash − digital`); the device only proposes quantities, prices,
  /// a discount and how much was received. Same idempotency contract as
  /// [recordUdhaar]: a retry must resend the identical body with the same key.
  Future<SaleRecord> createSale({
    required String accessToken,
    String? customerId,
    required List<SaleLineInput> lines,
    int discountPaise = 0,
    int cashPaise = 0,
    int digitalPaise = 0,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/sales',
      {
        'customer_id': customerId,
        'lines': [for (final line in lines) line.toJson()],
        'discount_paise': discountPaise,
        'cash_paise': cashPaise,
        'digital_paise': digitalPaise,
        'note': note,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return SaleRecord.fromJson(body);
  }

  /// `GET /v1/sales` — newest first, optionally limited to a business-date
  /// range (inclusive) and/or one customer.
  Future<List<SaleRecord>> listSales(
    String accessToken, {
    String? from,
    String? to,
    String? customerId,
    int? limit,
  }) async {
    final query = <String, String>{
      'from': ?from,
      'to': ?to,
      'customer_id': ?customerId,
      'limit': ?limit?.toString(),
    };
    final path = query.isEmpty
        ? '/v1/sales'
        : '/v1/sales?${Uri(queryParameters: query).query}';
    final list = await _getJsonList(path, accessToken: accessToken);
    return list.map(SaleRecord.fromJson).toList();
  }

  /// `GET /v1/transactions` — every transaction (sales, udhaar, payments,
  /// opening balances), newest first, optionally by business-date range.
  Future<List<TransactionRecord>> listTransactions(
    String accessToken, {
    String? from,
    String? to,
    int? limit,
  }) async {
    final query = <String, String>{
      'from': ?from,
      'to': ?to,
      'limit': ?limit?.toString(),
    };
    final path = query.isEmpty
        ? '/v1/transactions'
        : '/v1/transactions?${Uri(queryParameters: query).query}';
    final list = await _getJsonList(path, accessToken: accessToken);
    return list.map(TransactionRecord.fromJson).toList();
  }

  /// `GET /v1/sales/{txnId}` — one bill with its lines.
  Future<SaleRecord> getSale(String accessToken, String txnId) async {
    final body = await _getJson('/v1/sales/$txnId', accessToken: accessToken);
    return SaleRecord.fromJson(body);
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

  /// `deviceKeyPair`, when given, signs exactly the bytes sent below — not a
  /// re-encoding of `payload` computed anywhere else, which could in
  /// principle disagree in field order or whitespace. Only
  /// `createCustomer`/`recordUdhaar`/`recordPayment`/`createSale` pass one; every other
  /// caller leaves it `null` and sends no device-assertion headers at all,
  /// matching exactly which endpoints the server actually requires them on.
  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> payload, {
    int expectedStatus = 200,
    String? accessToken,
    DeviceKeyPair? deviceKeyPair,
  }) async {
    final bodyBytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (accessToken != null) 'Authorization': 'Bearer $accessToken',
    };
    if (deviceKeyPair != null) {
      headers.addAll(
        deviceKeyPair.signRequest(method: 'POST', path: path, body: bodyBytes),
      );
    }
    final response = await _client.post(_uri(path), headers: headers, body: bodyBytes);
    return _decodeOrThrow(response, expectedStatus: expectedStatus);
  }

  /// A list endpoint. The ledger collections return a bare JSON array, not an
  /// object wrapping one — `routes_ledger.py` declares
  /// `response_model=list[...]`, so `[...]` is what arrives on the wire.
  Future<List<Map<String, dynamic>>> _getJsonList(
    String path, {
    String? accessToken,
  }) async {
    final response = await _client.get(
      _uri(path),
      headers: {
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      },
    );
    final decoded = _decodeBodyOrThrow(response);
    if (decoded is! List) {
      throw ApiProtocolException('expected a JSON array, got: $decoded');
    }
    return decoded.cast<Map<String, dynamic>>();
  }

  /// Status and error-envelope handling, shared by the object and list
  /// decoders. Returns whatever JSON the body held; the callers narrow it.
  dynamic _decodeBodyOrThrow(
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
    return decoded;
  }

  Map<String, dynamic> _decodeOrThrow(
    http.Response response, {
    int expectedStatus = 200,
  }) {
    final decoded = _decodeBodyOrThrow(response, expectedStatus: expectedStatus);
    if (decoded is! Map<String, dynamic>) {
      throw ApiProtocolException('expected a JSON object, got: $decoded');
    }
    return decoded;
  }

  void close() => _client.close();
}
