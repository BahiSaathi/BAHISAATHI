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

/// What a screen says when its data did not load: the server's own words when it
/// answered, otherwise what to do. Never the raw exception, which read
/// "ClientException with SocketException: Connection failed (OS Error…" (19 Dec 2026).
String loadErrorWords(Object? error) => error is ApiException
    ? error.messageHi
    : 'Internet dekh kar dobara koshish karein.';

/// The signed-in session is over: the server refused to renew it (expired,
/// revoked, theft detected) or revoked this device. The app has already
/// signed out locally by the time this is thrown (F7.2).
class SessionEndedException implements Exception {
  const SessionEndedException(this.reason);
  final String reason;

  @override
  String toString() => 'SessionEndedException($reason)';
}

/// Where an authenticated request gets its access token (F7.2). Implemented
/// by `SessionManager`; tests may supply their own. When none is attached the
/// client sends exactly the token it was given, as before.
abstract interface class AccessTokenSource {
  /// The token to send now — renewed first if it is about to expire.
  Future<String> currentToken(String fallback);

  /// [rejected] was refused as expired: a renewed token (one shared renewal
  /// for every caller), or [SessionEndedException] if the session is over.
  Future<String> renewAfterRejection(String rejected);

  /// The server revoked this device: sign out locally.
  Future<void> endSession(String reason);

  /// A token the PIN check just minted (`POST /v1/auth/pin/verify`): use it
  /// from now on, so the owner-only action that asked for the PIN can be
  /// retried (F7.4).
  void useReauthenticated(String accessToken);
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
/// Null for a helper: the all-customer dues list is the owner's (counter
/// view, F7.4); a helper sees one customer's balance via [CustomerDetail].
class CustomerSummary {
  const CustomerSummary({
    required this.id,
    required this.name,
    required this.phone,
    required this.balancePaise,
    this.archived = false,
  });

  final String id;
  final String name;
  final String? phone;
  final int? balancePaise;

  /// Taken off the list by the owner (D-072); only listed when asked for.
  final bool archived;

  factory CustomerSummary.fromJson(Map<String, dynamic> json) =>
      CustomerSummary(
        id: json['id'] as String,
        name: json['name'] as String,
        phone: json['phone'] as String?,
        balancePaise: json['balance_paise'] as int?,
        archived: json['archived'] as bool? ?? false,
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

  factory CustomerDetail.fromJson(Map<String, dynamic> json) => CustomerDetail(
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
    this.reversesTxnId,
    this.reversedByTxnId,
    this.reversedAt,
    this.reversedByName,
    this.reversalReason,
    this.reversible = false,
    this.openPaise = 0,
    this.settled = false,
  });

  final String txnId;

  /// "SALE" | "PAYMENT_IN" | "OPENING" | "REVERSAL".
  final String kind;
  final int amountPaise;
  final String? note;

  /// Device time, untrusted — kept as the raw ISO 8601 string the server
  /// sent, display-only here.
  final String occurredAt;

  /// Server time, authoritative for ordering.
  final String recordedAt;

  /// F7.6 (D-064). On a REVERSAL: the entry it takes back.
  final String? reversesTxnId;

  /// On an entry the owner took back: which reversal, when (server time), by
  /// whom and why. Null while the entry stands.
  final String? reversedByTxnId;
  final String? reversedAt;
  final String? reversedByName;
  final String? reversalReason;

  /// The server says the owner may still take this entry back: plain udhaar,
  /// a payment received or an opening balance, not yet taken back.
  final bool reversible;

  /// What is still unsettled of this entry, signed like [amountPaise]: the
  /// server settles the oldest udhaar first (D-067).
  final int openPaise;

  /// Nothing is left of it: paid-up udhaar, or a payment fully used up. Hidden
  /// unless asked for (D-073).
  final bool settled;

  /// Part paid: shown with what is left.
  bool get partlySettled => !settled && openPaise != 0 && openPaise != amountPaise;

  /// Taken back, or the reversal itself: hidden unless the owner asks to see
  /// them (the owner's choice, D-064).
  bool get hiddenByDefault => reversedByTxnId != null || kind == 'REVERSAL';

  factory LedgerEntry.fromJson(Map<String, dynamic> json) => LedgerEntry(
    txnId: json['txn_id'] as String,
    kind: json['kind'] as String,
    amountPaise: json['amount_paise'] as int,
    note: json['note'] as String?,
    occurredAt: json['occurred_at'] as String,
    recordedAt: json['recorded_at'] as String,
    reversesTxnId: json['reverses_txn_id'] as String?,
    reversedByTxnId: json['reversed_by_txn_id'] as String?,
    reversedAt: json['reversed_at'] as String?,
    reversedByName: json['reversed_by_name'] as String?,
    reversalReason: json['reversal_reason'] as String?,
    reversible: json['reversible'] as bool? ?? false,
    openPaise: json['open_paise'] as int? ?? 0,
    settled: json['settled'] as bool? ?? false,
  );
}

/// One row of `GET /v1/dues-ageing` (C2, D-067): what a customer owes and how
/// many days its oldest unpaid part is (payments settle the oldest first).
class DueAgeing {
  const DueAgeing({required this.customerId, required this.balancePaise, required this.days});

  final String customerId;
  final int balancePaise;
  final int days;

  /// Over 60 days: shown in red on Home.
  bool get overdue => days > 60;

  factory DueAgeing.fromJson(Map<String, dynamic> json) => DueAgeing(
    customerId: json['customer_id'] as String,
    balancePaise: json['balance_paise'] as int,
    days: json['days'] as int,
  );
}

/// `GET /v1/customers/{id}/reminder` (C2, D-067): a draft the owner reads and
/// sends from their own phone. Null `text` when the customer owes nothing.
class ReminderDraft {
  const ReminderDraft({required this.text, required this.days, required this.balancePaise});

  final String? text;
  final int? days;
  final int balancePaise;

  factory ReminderDraft.fromJson(Map<String, dynamic> json) => ReminderDraft(
    text: json['text'] as String?,
    days: json['days'] as int?,
    balancePaise: json['balance_paise'] as int,
  );
}

/// `POST /v1/customers/{id}/reversals`: how many entries were taken back and
/// the customer's balance afterwards, straight from the server's ledger.
class ReverseEntriesResult {
  const ReverseEntriesResult({required this.count, required this.newBalancePaise});

  final int count;
  final int newBalancePaise;

  factory ReverseEntriesResult.fromJson(Map<String, dynamic> json) => ReverseEntriesResult(
    count: (json['reversals'] as List).length,
    newBalancePaise: json['new_balance_paise'] as int,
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
    this.productId,
  });

  final String description;

  /// A decimal *string* with at most three decimals, e.g. `"1.500"` — never a
  /// JSON number, which most clients decode to a float (docs/API.md).
  final String qtyBase;
  final String? unit;
  final int unitPricePaise;

  /// Set when the line is an item from Items: the server then takes it out of
  /// stock (F3). Absent for a typed, amount-only line (D-049).
  final String? productId;

  /// `product_id` is emitted only when set, so a typed line's body is exactly
  /// what it was before items existed — and an older request still replays.
  Map<String, dynamic> toJson() => {
    'description': description,
    'qty_base': qtyBase,
    'unit': unit,
    'unit_price_paise': unitPricePaise,
    'product_id': ?productId,
  };
}

/// `SaleLineOut` — a stored line, with the total the server computed.
class SaleLineRecord {
  const SaleLineRecord({
    required this.seq,
    this.productId,
    required this.description,
    required this.qtyBase,
    required this.unit,
    required this.unitPricePaise,
    required this.lineTotalPaise,
  });

  final int seq;
  final String? productId;
  final String description;
  final String qtyBase;
  final String? unit;
  final int unitPricePaise;
  final int lineTotalPaise;

  factory SaleLineRecord.fromJson(Map<String, dynamic> json) => SaleLineRecord(
    seq: json['seq'] as int,
    productId: json['product_id'] as String?,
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
    this.business,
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

  /// The business details this bill was issued under (F6, D-052) — what its
  /// invoice prints, whatever the shop's details are today. Only on a single
  /// sale (`GET /v1/sales/{id}`, `POST /v1/sales`), not in lists.
  final BusinessProfileRecord? business;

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
    business: json['business'] == null
        ? null
        : BusinessProfileRecord.fromJson(
            json['business'] as Map<String, dynamic>,
          ),
  );
}

/// `BusinessProfileOut` (F6): one version of the shop's business details.
/// Versions are append-only on the server, so a bill can keep the details it
/// was issued with. Optional fields are null when not set.
class BusinessProfileRecord {
  const BusinessProfileRecord({
    required this.version,
    required this.businessName,
    this.ownerName,
    this.businessType,
    this.phone1,
    this.phone2,
    this.email,
    this.addressLine,
    this.city,
    this.state,
    this.pinCode,
    this.licenceNo,
    this.gstin,
  });

  final int version;
  final String businessName;
  final String? ownerName;
  final String? businessType;

  /// Stored normalised as `+91XXXXXXXXXX`.
  final String? phone1;
  final String? phone2;
  final String? email;
  final String? addressLine;
  final String? city;
  final String? state;
  final String? pinCode;
  final String? licenceNo;
  final String? gstin;

  /// "Shop 4, Station Road, Pune, Maharashtra 411001" — only the parts set.
  String get fullAddress {
    final place = [state, pinCode].whereType<String>().join(' ');
    return [
      addressLine,
      city,
      if (place.isNotEmpty) place,
    ].whereType<String>().join(', ');
  }

  /// A stored `+91XXXXXXXXXX` as the shopkeeper writes it: 10 digits.
  static String? localPhone(String? stored) => stored == null
      ? null
      : (stored.startsWith('+91') ? stored.substring(3) : stored);

  factory BusinessProfileRecord.fromJson(Map<String, dynamic> json) =>
      BusinessProfileRecord(
        version: json['version'] as int,
        businessName: json['business_name'] as String,
        ownerName: json['owner_name'] as String?,
        businessType: json['business_type'] as String?,
        phone1: json['phone1'] as String?,
        phone2: json['phone2'] as String?,
        email: json['email'] as String?,
        addressLine: json['address_line'] as String?,
        city: json['city'] as String?,
        state: json['state'] as String?,
        pinCode: json['pin_code'] as String?,
        licenceNo: json['licence_no'] as String?,
        gstin: json['gstin'] as String?,
      );

  /// The body of `POST /v1/shop/profile`; empty strings mean "not set".
  /// [version] goes as `base_version`: the version the form was filled from,
  /// so a save from stale details is refused (409) instead of overwriting.
  Map<String, dynamic> toJson() => {
    'base_version': version,
    'business_name': businessName,
    'owner_name': ownerName,
    'business_type': businessType,
    'phone1': phone1,
    'phone2': phone2,
    'email': email,
    'address_line': addressLine,
    'city': city,
    'state': state,
    'pin_code': pinCode,
    'licence_no': licenceNo,
    'gstin': gstin,
  };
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
    this.partyKind,
    this.supplierDueChangePaise = 0,
    this.expenseCategory,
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

  /// 'CUSTOMER' or 'SUPPLIER' for [partyId] (F4).
  final String? partyKind;

  /// What the entry changed in supplier dues: + the shop owes more (F4).
  final int supplierDueChangePaise;

  /// An `EXPENSE` entry's category name (F5).
  final String? expenseCategory;

  factory TransactionRecord.fromJson(Map<String, dynamic> json) =>
      TransactionRecord(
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
        partyKind: json['party_kind'] as String?,
        supplierDueChangePaise:
            (json['supplier_due_change_paise'] as int?) ?? 0,
        expenseCategory: json['expense_category'] as String?,
      );
}

/// `ProductOut` — one item and its stock (F3). Stock is the server's
/// `SUM(stock_movement)`, a decimal string in the item's own unit.
class ProductRecord {
  const ProductRecord({
    required this.id,
    required this.name,
    required this.unit,
    required this.salePricePaise,
    required this.purchasePricePaise,
    required this.lowStockQty,
    required this.stockQty,
    required this.isNegative,
    required this.isLow,
    required this.archived,
    this.barcode,
  });

  final String id;
  final String name;

  /// Printed code on the pack, if one was scanned in; unique per shop.
  final String? barcode;

  /// '' when the item has no unit; otherwise kg, l, pcs, …
  final String unit;
  final int salePricePaise;

  /// Null means unknown — never treated as zero.
  final int? purchasePricePaise;
  final String? lowStockQty;
  final String stockQty;
  final bool isNegative;
  final bool isLow;
  final bool archived;

  factory ProductRecord.fromJson(Map<String, dynamic> json) => ProductRecord(
    id: json['id'] as String,
    name: json['name'] as String,
    unit: json['unit'] as String,
    salePricePaise: json['sale_price_paise'] as int,
    purchasePricePaise: json['purchase_price_paise'] as int?,
    lowStockQty: json['low_stock_qty'] as String?,
    stockQty: json['stock_qty'] as String,
    isNegative: json['is_negative'] as bool,
    isLow: json['is_low'] as bool,
    archived: json['archived'] as bool,
    barcode: json['barcode'] as String?,
  );
}

/// `StockMovementOut` — one entry in an item's stock history.
class StockMovementRecord {
  const StockMovementRecord({
    required this.id,
    required this.reason,
    required this.qtyBase,
    required this.note,
    required this.businessDate,
    required this.recordedAt,
  });

  final String id;

  /// SALE, PURCHASE, OPENING, DAMAGE or CORRECTION.
  final String reason;

  /// Signed: + received, − issued.
  final String qtyBase;
  final String? note;
  final String businessDate;
  final String recordedAt;

  factory StockMovementRecord.fromJson(Map<String, dynamic> json) =>
      StockMovementRecord(
        id: json['id'] as String,
        reason: json['reason'] as String,
        qtyBase: json['qty_base'] as String,
        note: json['note'] as String?,
        businessDate: json['business_date'] as String,
        recordedAt: json['recorded_at'] as String,
      );
}

/// `SupplierOut` (F4). [balancePaise] is what the shop owes the supplier;
/// negative means an advance was paid. Null for a helper: supplier dues are
/// the owner's (counter view, F7.4).
class SupplierRecord {
  const SupplierRecord({
    required this.id,
    required this.name,
    required this.balancePaise,
    this.archived = false,
  });

  final String id;
  final String name;
  final int? balancePaise;

  /// Taken off the list by the owner (D-072); only listed when asked for.
  final bool archived;

  factory SupplierRecord.fromJson(Map<String, dynamic> json) => SupplierRecord(
    id: json['id'] as String,
    name: json['name'] as String,
    balancePaise: json['balance_paise'] as int?,
    archived: json['archived'] as bool? ?? false,
  );
}

/// A person of the shop, from `bootstrap()`'s `users` (F7.4).
class ShopUser {
  const ShopUser({
    required this.id,
    required this.role,
    required this.displayName,
    required this.hasPin,
  });

  final String id;
  final String role;
  final String displayName;
  final bool hasPin;

  bool get isOwner => role == 'OWNER';

  factory ShopUser.fromJson(Map<String, dynamic> json) => ShopUser(
    id: json['id'] as String,
    role: json['role'] as String,
    displayName: json['display_name'] as String,
    hasPin: json['has_pin'] as bool,
  );
}

/// `DeviceOut`: a phone signed in to this shop (owner only, F7.4).
class ShopDevice {
  const ShopDevice({
    required this.id,
    required this.kind,
    required this.seqPrefix,
    required this.model,
    required this.lastSyncAt,
    required this.revokedAt,
    this.switchFailCount = 0,
    this.switchLockedUntil,
  });

  final String id;
  final String kind;
  final String seqPrefix;
  final String? model;
  final String? lastSyncAt;
  final String? revokedAt;

  /// Wrong PINs typed into "switch profile" on this phone (F7.4): shown to the
  /// owner, since someone tried to switch to another person on it.
  final int switchFailCount;
  final String? switchLockedUntil;

  bool get revoked => revokedAt != null;

  factory ShopDevice.fromJson(Map<String, dynamic> json) => ShopDevice(
    id: json['id'] as String,
    kind: json['kind'] as String,
    seqPrefix: json['seq_prefix'] as String,
    model: json['model'] as String?,
    lastSyncAt: json['last_sync_at'] as String?,
    revokedAt: json['revoked_at'] as String?,
    switchFailCount: json['switch_fail_count'] as int? ?? 0,
    switchLockedUntil: json['switch_locked_until'] as String?,
  );
}

/// A pending no-code PIN reset (F7.4): effective 24 hours after it was asked
/// for, shown on every phone of the shop, cancellable by the owner.
class PinResetState {
  const PinResetState({
    required this.requestedAt,
    required this.effectiveAt,
    required this.ready,
  });

  final String requestedAt;
  final String effectiveAt;
  final bool ready;

  static PinResetState? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    return PinResetState(
      requestedAt: json['requested_at'] as String,
      effectiveAt: json['effective_at'] as String,
      ready: json['ready'] as bool,
    );
  }
}

/// `ExpenseCategoryOut` (F5): a built-in ([builtinCode] RENT, …) or one the
/// owner added ([builtinCode] null).
class ExpenseCategoryRecord {
  const ExpenseCategoryRecord({
    required this.id,
    required this.name,
    required this.builtinCode,
  });

  final String id;
  final String name;
  final String? builtinCode;

  factory ExpenseCategoryRecord.fromJson(Map<String, dynamic> json) =>
      ExpenseCategoryRecord(
        id: json['id'] as String,
        name: json['name'] as String,
        builtinCode: json['builtin_code'] as String?,
      );
}

/// `ExpenseOut` — one stored expense, every figure the server's.
class ExpenseRecord {
  const ExpenseRecord({
    required this.txnId,
    required this.categoryId,
    required this.categoryName,
    required this.amountPaise,
    required this.method,
    required this.reference,
    required this.note,
    required this.businessDate,
    required this.recordedAt,
  });

  final String txnId;
  final String categoryId;
  final String categoryName;
  final int amountPaise;

  /// CASH or DIGITAL — an expense is paid when recorded (D-051).
  final String method;
  final String? reference;
  final String? note;
  final String businessDate;
  final String recordedAt;

  factory ExpenseRecord.fromJson(Map<String, dynamic> json) => ExpenseRecord(
    txnId: json['txn_id'] as String,
    categoryId: json['category_id'] as String,
    categoryName: json['category_name'] as String,
    amountPaise: json['amount_paise'] as int,
    method: json['method'] as String,
    reference: json['reference'] as String?,
    note: json['note'] as String?,
    businessDate: json['business_date'] as String,
    recordedAt: json['recorded_at'] as String,
  );
}

/// One category's share of an [ExpenseSummary].
class ExpenseCategoryTotal {
  const ExpenseCategoryTotal({
    required this.categoryId,
    required this.name,
    required this.totalPaise,
    required this.count,
  });

  final String categoryId;
  final String name;
  final int totalPaise;
  final int count;

  factory ExpenseCategoryTotal.fromJson(Map<String, dynamic> json) =>
      ExpenseCategoryTotal(
        categoryId: json['category_id'] as String,
        name: json['name'] as String,
        totalPaise: json['total_paise'] as int,
        count: json['count'] as int,
      );
}

/// Totals over the WHOLE filter, computed by the server — never a sum of the
/// rows the device happens to have loaded.
class ExpenseSummary {
  const ExpenseSummary({
    required this.totalPaise,
    required this.count,
    required this.cashPaise,
    required this.digitalPaise,
    required this.byCategory,
  });

  final int totalPaise;
  final int count;
  final int cashPaise;
  final int digitalPaise;
  final List<ExpenseCategoryTotal> byCategory;

  factory ExpenseSummary.fromJson(Map<String, dynamic> json) => ExpenseSummary(
    totalPaise: json['total_paise'] as int,
    count: json['count'] as int,
    cashPaise: json['cash_paise'] as int,
    digitalPaise: json['digital_paise'] as int,
    byCategory: [
      for (final c in json['by_category'] as List)
        ExpenseCategoryTotal.fromJson(c as Map<String, dynamic>),
    ],
  );
}

/// `ExpensePageOut` — one page plus the summary; [nextCursor] null at the end.
class ExpensePage {
  const ExpensePage({
    required this.items,
    required this.nextCursor,
    required this.summary,
  });

  final List<ExpenseRecord> items;
  final String? nextCursor;
  final ExpenseSummary summary;

  factory ExpensePage.fromJson(Map<String, dynamic> json) => ExpensePage(
    items: [
      for (final e in json['items'] as List)
        ExpenseRecord.fromJson(e as Map<String, dynamic>),
    ],
    nextCursor: json['next_cursor'] as String?,
    summary: ExpenseSummary.fromJson(json['summary'] as Map<String, dynamic>),
  );
}

/// One line the device proposes for `POST /v1/purchases`: always an item
/// (D-050), a decimal-string quantity in its unit, and a unit cost. No line
/// total — the server computes it.
class PurchaseLineInput {
  const PurchaseLineInput({
    required this.productId,
    required this.qtyBase,
    required this.unitCostPaise,
  });

  final String productId;
  final String qtyBase;
  final int unitCostPaise;

  Map<String, dynamic> toJson() => {
    'product_id': productId,
    'qty_base': qtyBase,
    'unit_cost_paise': unitCostPaise,
  };
}

/// `PurchaseOut` — a stored purchase, every amount the server's.
class PurchaseRecord {
  const PurchaseRecord({
    required this.txnId,
    required this.supplierName,
    required this.totalPaise,
    required this.cashPaise,
    required this.digitalPaise,
    required this.creditPaise,
    required this.supplierBalancePaise,
  });

  final String txnId;
  final String? supplierName;
  final int totalPaise;
  final int cashPaise;
  final int digitalPaise;
  final int creditPaise;
  final int? supplierBalancePaise;

  factory PurchaseRecord.fromJson(Map<String, dynamic> json) => PurchaseRecord(
    txnId: json['txn_id'] as String,
    supplierName: json['supplier_name'] as String?,
    totalPaise: json['total_paise'] as int,
    cashPaise: json['cash_paise'] as int,
    digitalPaise: json['digital_paise'] as int,
    creditPaise: json['credit_paise'] as int,
    supplierBalancePaise: json['supplier_balance_paise'] as int?,
  );
}

/// A voice ticket (`POST /v1/voice/ticket`). Opaque to the app: it is only
/// ever handed back to the server, in the stream's `X-Voice-Ticket` header.
class VoiceTicket {
  const VoiceTicket({
    required this.ticket,
    required this.expiresInS,
    required this.maxUtteranceMs,
    required this.sampleRateHz,
    required this.streamPath,
  });

  final String ticket;
  final int expiresInS;
  final int maxUtteranceMs;
  final int sampleRateHz;
  final String streamPath;

  factory VoiceTicket.fromJson(Map<String, dynamic> json) => VoiceTicket(
        ticket: json['ticket'] as String,
        expiresInS: json['expires_in_s'] as int,
        maxUtteranceMs: json['max_utterance_ms'] as int,
        sampleRateHz: json['sample_rate_hz'] as int,
        streamPath: json['stream_path'] as String,
      );
}

class BahiApiClient {
  BahiApiClient({http.Client? client, String? baseUrl})
    : _client = client ?? http.Client(),
      _baseUrl = baseUrl ?? kApiBaseUrl;

  final http.Client _client;
  final String _baseUrl;

  /// Attached once signed in (F7.2); see [_authed].
  AccessTokenSource? tokenSource;

  /// An empty base (the web build behind nginx) means "the origin this page was
  /// served from": the API is proxied at `/v1` on the same host, so no CORS.
  Uri _uri(String path) => _baseUrl.isEmpty ? Uri.base.resolve(path) : Uri.parse('$_baseUrl$path');

  /// Every authenticated request goes through here (F7.2).
  ///
  /// [send] builds and sends the request for a given token — including, for a
  /// signed write, a FRESH device signature and nonce on each call, over the
  /// same body (so the same idempotency key). The token comes from
  /// [tokenSource] when one is attached, not from the caller's copy, which
  /// may be long expired.
  ///
  /// The one automatic resend: a 401 `AUTH_INVALID`, which the server returns
  /// while checking the token — before it reads the body or writes anything —
  /// so the request did not happen. It is renewed (one shared renewal) and
  /// sent once more. Nothing else is ever resent: a timeout or dropped
  /// connection may have reached the server, and only the screen's own
  /// same-key retry may decide to send that again. A 403 `DEVICE_REVOKED`
  /// ends the session.
  Future<http.Response> _authed(
    String? accessToken,
    Future<http.Response> Function(String? token) send,
  ) async {
    final source = tokenSource;
    if (accessToken == null || source == null) return send(accessToken);
    var token = await source.currentToken(accessToken);
    var response = await send(token);
    if (_errorCode(response, 401) == 'AUTH_INVALID') {
      token = await source.renewAfterRejection(token);
      response = await send(token);
    }
    if (_errorCode(response, 403) == 'DEVICE_REVOKED') {
      await source.endSession('device_revoked');
      throw const SessionEndedException('device_revoked');
    }
    return response;
  }

  static String? _errorCode(http.Response response, int status) {
    if (response.statusCode != status) return null;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['error'] is Map)
        return (decoded['error'] as Map)['code'] as String?;
    } catch (_) {}
    return null;
  }

  Future<OtpRequestResult> requestOtp(String phone) async {
    final body = await _postJson('/v1/auth/otp/request', {'phone': phone});
    return OtpRequestResult(
      requestId: body['request_id'] as String,
      expiresInS: body['expires_in_s'] as int,
      deliveredToPhone: body['delivered_to_phone'] as bool,
      sender: body['sender'] as String,
    );
  }

  /// Demo login (login ID + PIN) is switched on only on demo servers.
  Future<bool> demoLoginEnabled() async {
    try {
      final body = await _getJson('/v1/auth/demo/enabled');
      return body['enabled'] == true;
    } catch (_) {
      return false;
    }
  }

  /// `POST /v1/auth/demo/signup` or `/signin`: a normal session from a login ID + PIN.
  Future<Map<String, dynamic>> demoAuth({
    required bool signUp,
    required String loginId,
    required String pin,
    required String devicePublicKeyB64,
    String? shopName,
    String? ownerName,
  }) => _postJson(
    signUp ? '/v1/auth/demo/signup' : '/v1/auth/demo/signin',
    {
      'login_id': loginId,
      'pin': pin,
      'device_public_key_b64': devicePublicKeyB64,
      'device_kind': 'PERSONAL',
      'shop_name': ?shopName,
      'owner_name': ?ownerName,
    },
    expectedStatus: signUp ? 201 : 200,
  );

  Future<Map<String, dynamic>> googleSignIn({
    required String idToken,
    required String devicePublicKeyB64,
  }) => _postJson('/v1/auth/google', {
    'id_token': idToken,
    'device_public_key_b64': devicePublicKeyB64,
    'device_kind': 'PERSONAL',
  });

  Future<Map<String, dynamic>> createGoogleShop({
    required String idToken,
    required String devicePublicKeyB64,
    required String shopName,
    required String ownerName,
  }) => _postJson('/v1/shops/google', {
    'id_token': idToken,
    'device_public_key_b64': devicePublicKeyB64,
    'device_kind': 'PERSONAL',
    'shop_name': shopName,
    'owner_name': ownerName,
  }, expectedStatus: 201);

  Future<Map<String, dynamic>> claimGoogleShop({
    required String idToken,
    required String devicePublicKeyB64,
    required String phone,
    required String recoveryCode,
  }) => _postJson('/v1/auth/google/claim', {
    'id_token': idToken,
    'device_public_key_b64': devicePublicKeyB64,
    'device_kind': 'PERSONAL',
    'phone': phone,
    'recovery_code': recoveryCode,
  });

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
    final response = await _client.post(
      _uri(path),
      headers: headers,
      body: bodyBytes,
    );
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
    final body = await _postJson('/v1/shops', {
      'shop_name': shopName,
      'owner_phone': ownerPhone,
      'owner_name': ownerName,
    }, expectedStatus: 201);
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

  Future<List<CustomerSummary>> listCustomers(String accessToken, {bool includeArchived = false}) async {
    final list = await _getJsonList(
      includeArchived ? '/v1/customers?include_archived=true' : '/v1/customers',
      accessToken: accessToken,
    );
    return list.map(CustomerSummary.fromJson).toList();
  }

  /// `POST /v1/customers/archive` or `/v1/suppliers/archive` (D-072): off the
  /// list or back on it, all or none. Owner with a fresh PIN, device-signed.
  Future<void> archiveParties({
    required String accessToken,
    required bool suppliers,
    required List<String> ids,
    required bool archived,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      suppliers ? '/v1/suppliers/archive' : '/v1/customers/archive',
      {'ids': ids, 'archived': archived},
      accessToken: accessToken,
      deviceKeyPair: deviceKeyPair,
    );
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

  /// `POST /v1/customers/{id}/reversals` — owner only, fresh PIN, device-signed
  /// (F7.6, D-064). All or nothing. Same idempotency contract as
  /// [recordUdhaar]: a retry of the same attempt (including the one after the
  /// PIN check) sends the same key and the same frozen fields.
  Future<ReverseEntriesResult> reverseEntries({
    required String accessToken,
    required String customerId,
    required List<String> txnIds,
    String? reason,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/customers/$customerId/reversals',
      {
        'txn_ids': txnIds,
        'reason': reason,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return ReverseEntriesResult.fromJson(body);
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

  // ------------------------------------------------------------ items (F3)

  Future<List<ProductRecord>> listProducts(
    String accessToken, {
    bool includeArchived = false,
  }) async {
    final list = await _getJsonList(
      includeArchived ? '/v1/products?include_archived=true' : '/v1/products',
      accessToken: accessToken,
    );
    return list.map(ProductRecord.fromJson).toList();
  }

  Future<List<StockMovementRecord>> listMovements(
    String accessToken,
    String productId,
  ) async {
    final list = await _getJsonList(
      '/v1/products/$productId/movements',
      accessToken: accessToken,
    );
    return list.map(StockMovementRecord.fromJson).toList();
  }

  /// `POST /v1/products` — device-signed. Both roles may add an item (D-049).
  Future<ProductRecord> createProduct({
    required String accessToken,
    required String name,
    required String unit,
    required int salePricePaise,
    int? purchasePricePaise,
    String? lowStockQty,
    String? openingStockQty,
    String? barcode,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/products',
      {
        'name': name,
        'unit': unit,
        'sale_price_paise': salePricePaise,
        'purchase_price_paise': purchasePricePaise,
        'low_stock_qty': lowStockQty,
        'opening_stock_qty': openingStockQty,
        'barcode': ?barcode,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return ProductRecord.fromJson(body);
  }

  /// `POST /v1/products/import/read` (D-075): a PDF item list -> rows to check. Read-only.
  Future<Map<String, dynamic>> readItemsPdf({required String accessToken, required Uint8List pdf}) =>
      _postJson('/v1/products/import/read', {'pdf_b64': base64Encode(pdf)}, accessToken: accessToken);

  /// `POST /v1/products/import` (D-075): the checked rows, all or none. Owner only.
  Future<int> importProducts({
    required String accessToken,
    required List<Map<String, Object?>> items,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/products/import',
      {
        'items': items,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return body['count'] as int;
  }

  /// `PATCH /v1/products/{id}` — owner only, enforced by the server. Only the
  /// keys in [changes] are sent; a null value clears an optional field.
  Future<ProductRecord> updateProduct({
    required String accessToken,
    required String productId,
    required Map<String, Object?> changes,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final path = '/v1/products/$productId';
    final bodyBytes = Uint8List.fromList(utf8.encode(jsonEncode(changes)));
    final response = await _authed(
      accessToken,
      (token) => _client.patch(
        _uri(path),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
          ...deviceKeyPair.signRequest(
            method: 'PATCH',
            path: path,
            body: bodyBytes,
          ),
        },
        body: bodyBytes,
      ),
    );
    return ProductRecord.fromJson(_decodeOrThrow(response));
  }

  /// `POST /v1/products/{id}/stock-adjustments` — owner only. DAMAGE takes the
  /// quantity lost; CORRECTION takes what was physically counted, and the
  /// server works out the difference under a lock.
  Future<(StockMovementRecord, ProductRecord)> adjustStock({
    required String accessToken,
    required String productId,
    required String reason,
    String? qty,
    String? countedQty,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/products/$productId/stock-adjustments',
      {
        'reason': reason,
        'qty': qty,
        'counted_qty': countedQty,
        'note': note,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return (
      StockMovementRecord.fromJson(body['movement'] as Map<String, dynamic>),
      ProductRecord.fromJson(body['product'] as Map<String, dynamic>),
    );
  }

  // ------------------------------------------------- suppliers and purchases (F4)

  Future<List<SupplierRecord>> listSuppliers(String accessToken, {bool includeArchived = false}) async {
    final list = await _getJsonList(
      includeArchived ? '/v1/suppliers?include_archived=true' : '/v1/suppliers',
      accessToken: accessToken,
    );
    return list.map(SupplierRecord.fromJson).toList();
  }

  /// `POST /v1/suppliers` — both roles (D-050). [openingBalancePaise]:
  /// positive = the shop already owes the supplier.
  Future<SupplierRecord> createSupplier({
    required String accessToken,
    required String name,
    String? phone,
    int openingBalancePaise = 0,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/suppliers',
      {
        'name': name,
        'phone': phone,
        'opening_balance_paise': openingBalancePaise,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return SupplierRecord.fromJson(body);
  }

  /// `POST /v1/purchases` — one PURCHASE txn: stock in at cost, paid now
  /// and/or owed to the supplier. Same idempotency contract as [createSale].
  Future<PurchaseRecord> createPurchase({
    required String accessToken,
    String? supplierId,
    String? supplierBillNo,
    required List<PurchaseLineInput> lines,
    int cashPaise = 0,
    int digitalPaise = 0,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/purchases',
      {
        'supplier_id': supplierId,
        'supplier_bill_no': supplierBillNo,
        'lines': [for (final l in lines) l.toJson()],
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
    return PurchaseRecord.fromJson(body);
  }

  /// `POST /v1/suppliers/{id}/payments` — Payment Out, owner only (D-050).
  Future<RecordTxnResult> payOut({
    required String accessToken,
    required String supplierId,
    required int amountPaise,
    required String method,
    String? note,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/suppliers/$supplierId/payments',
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

  // ------------------------------------------------------ business details (F6)

  /// Both roles may read (a helper prints invoices).
  Future<BusinessProfileRecord> getBusinessProfile(String accessToken) async =>
      BusinessProfileRecord.fromJson(
        await _getJson('/v1/shop/profile', accessToken: accessToken),
      );

  // ------------------------------------------------------ PIN and team (F7.4)

  /// `POST /v1/auth/pin/set` — device-signed; the caller's own PIN.
  Future<void> setPin({
    required String accessToken,
    required String pin,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      '/v1/auth/pin/set',
      {'pin': pin},
      accessToken: accessToken,
      expectedStatus: 204,
      deviceKeyPair: deviceKeyPair,
    );
  }

  /// `POST /v1/auth/pin/verify`. On success the server mints a token carrying
  /// a fresh PIN check, which becomes the session's token at once. Throws
  /// [ApiException] `PIN_INVALID`, `PIN_LOCKED` (with `retry_after_s`), or
  /// `NOT_FOUND` when no PIN has been set yet.
  Future<void> verifyPin({
    required String accessToken,
    required String pin,
  }) async {
    final body = await _postJson('/v1/auth/pin/verify', {
      'pin': pin,
    }, accessToken: accessToken);
    final token = body['access_token'];
    if (body['ok'] != true || token is! String) {
      throw const ApiProtocolException('pin verify returned no token');
    }
    tokenSource?.useReauthenticated(token);
  }

  // ------------------------------------------------ fingerprint (D-065)

  /// `GET /v1/auth/biometric`: may this phone use fingerprint for this person
  /// (only their own PERSONAL phone), and is it on.
  Future<({bool allowed, bool enabled})> biometricStatus(String accessToken) async {
    final body = await _getJson('/v1/auth/biometric', accessToken: accessToken);
    return (allowed: body['allowed'] == true, enabled: body['enabled'] == true);
  }

  /// `POST /v1/auth/biometric/enroll` — device-signed, after a fresh PIN check.
  Future<void> biometricEnroll({
    required String accessToken,
    required String publicKeyB64,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson('/v1/auth/biometric/enroll', {'public_key_b64': publicKeyB64},
        accessToken: accessToken, expectedStatus: 201, deviceKeyPair: deviceKeyPair);
  }

  /// `POST /v1/auth/biometric/disable` — device-signed.
  Future<void> biometricDisable({
    required String accessToken,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson('/v1/auth/biometric/disable', const {},
        accessToken: accessToken, expectedStatus: 204, deviceKeyPair: deviceKeyPair);
  }

  /// `POST /v1/auth/biometric/challenge`: the one-minute text to sign.
  Future<String> biometricChallenge(String accessToken) async {
    final body = await _postJson('/v1/auth/biometric/challenge', const {},
        accessToken: accessToken);
    final challenge = body['challenge'];
    if (challenge is! String) {
      throw const ApiProtocolException('biometric challenge missing');
    }
    return challenge;
  }

  /// `POST /v1/auth/biometric/verify`: like [verifyPin], a token carrying a
  /// fresh re-auth stamp becomes the session's token at once. Throws
  /// [ApiException] `BIOMETRIC_INVALID` (then the PIN is asked for).
  Future<void> biometricVerify({
    required String accessToken,
    required String challenge,
    required String signatureB64,
  }) async {
    final body = await _postJson('/v1/auth/biometric/verify',
        {'challenge': challenge, 'signature_b64': signatureB64},
        accessToken: accessToken);
    final token = body['access_token'];
    if (body['ok'] != true || token is! String) {
      throw const ApiProtocolException('biometric verify returned no token');
    }
    tokenSource?.useReauthenticated(token);
  }

  /// `POST /v1/auth/pin/reset` — device-signed, owner only: a forgotten PIN is
  /// replaced using the shop's recovery code. Wrong codes count towards the
  /// same lockout as wrong PINs (`PIN_INVALID` / `PIN_LOCKED`).
  Future<void> resetPin({
    required String accessToken,
    required String recoveryCode,
    required String newPin,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      '/v1/auth/pin/reset',
      {'recovery_code': recoveryCode, 'new_pin': newPin},
      accessToken: accessToken,
      expectedStatus: 204,
      deviceKeyPair: deviceKeyPair,
    );
  }

  /// `POST /v1/auth/recovery-code` — owner only, fresh PIN. Returns the new
  /// code, which the server shows only this once; the old one stops working.
  Future<String> createRecoveryCode({
    required String accessToken,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/auth/recovery-code',
      const {},
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    final code = body['recovery_code'];
    if (code is! String)
      throw const ApiProtocolException('no recovery code returned');
    return code;
  }

  /// The shop's people, from `GET /v1/bootstrap`.
  Future<List<ShopUser>> listUsers(String accessToken) async {
    final users = (await bootstrap(accessToken))['users'];
    if (users is! List)
      throw const ApiProtocolException('bootstrap without users');
    return users
        .map((u) => ShopUser.fromJson(u as Map<String, dynamic>))
        .toList();
  }

  /// `GET /v1/auth/devices` — owner only.
  Future<List<ShopDevice>> listDevices(String accessToken) async {
    final list = await _getJsonList(
      '/v1/auth/devices',
      accessToken: accessToken,
    );
    return list.map(ShopDevice.fromJson).toList();
  }

  /// `POST /v1/users/google-invite` — owner only, fresh PIN.
  Future<void> addHelper({
    required String accessToken,
    required String email,
    required String displayName,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      '/v1/users/google-invite',
      {'email': email, 'display_name': displayName},
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
  }

  /// `POST /v1/auth/devices/{id}/revoke` — owner only, fresh PIN.
  Future<void> revokeDevice({
    required String accessToken,
    required String deviceId,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      '/v1/auth/devices/$deviceId/revoke',
      const {},
      accessToken: accessToken,
      expectedStatus: 204,
      deviceKeyPair: deviceKeyPair,
    );
  }

  /// `POST /v1/auth/pin/reset-request` — owner, device-signed: no PIN and no
  /// recovery code, so a reset that becomes possible after 24 hours.
  Future<PinResetState> requestPinReset({
    required String accessToken,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/auth/pin/reset-request',
      const {},
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return PinResetState.fromJson(body)!;
  }

  /// `POST /v1/auth/pin/reset-cancel` — owner, device-signed.
  Future<void> cancelPinReset({
    required String accessToken,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    await _postJson(
      '/v1/auth/pin/reset-cancel',
      const {},
      accessToken: accessToken,
      expectedStatus: 204,
      deviceKeyPair: deviceKeyPair,
    );
  }

  /// `POST /v1/shop/profile` — owner only (D-052). 201 when a new version was
  /// written, 200 when nothing differed and the current one is returned.
  Future<BusinessProfileRecord> saveBusinessProfile({
    required String accessToken,
    required BusinessProfileRecord details,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/shop/profile',
      details.toJson(),
      accessToken: accessToken,
      expectedStatus: 201,
      alsoAccept: 200,
      deviceKeyPair: deviceKeyPair,
    );
    return BusinessProfileRecord.fromJson(body);
  }

  // -------------------------------------------------------------- expenses (F5)

  /// Owner only (D-051); a helper gets 403.
  Future<List<ExpenseCategoryRecord>> listExpenseCategories(
    String accessToken,
  ) async {
    final list = await _getJsonList(
      '/v1/expense-categories',
      accessToken: accessToken,
    );
    return list.map(ExpenseCategoryRecord.fromJson).toList();
  }

  /// `POST /v1/expense-categories` — 201 when added, 200 when a category with
  /// that name (any case) already exists and is returned instead.
  Future<ExpenseCategoryRecord> createExpenseCategory({
    required String accessToken,
    required String name,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/expense-categories',
      {'name': name},
      accessToken: accessToken,
      expectedStatus: 201,
      alsoAccept: 200,
      deviceKeyPair: deviceKeyPair,
    );
    return ExpenseCategoryRecord.fromJson(body);
  }

  /// `POST /v1/expenses` — one EXPENSE txn, paid now. Same idempotency
  /// contract as [createSale]: a retry with the same key is replayed.
  Future<ExpenseRecord> createExpense({
    required String accessToken,
    required String categoryId,
    required int amountPaise,
    required String method,
    String? note,
    String? reference,
    required String occurredAt,
    required String businessDate,
    required String idempotencyKey,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/expenses',
      {
        'category_id': categoryId,
        'amount_paise': amountPaise,
        'method': method,
        'note': note,
        'reference': reference,
        'occurred_at': occurredAt,
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      accessToken: accessToken,
      expectedStatus: 201,
      deviceKeyPair: deviceKeyPair,
    );
    return ExpenseRecord.fromJson(body);
  }

  /// `GET /v1/expenses` — one page; pass the previous page's `nextCursor`.
  Future<ExpensePage> listExpenses(
    String accessToken, {
    String? from,
    String? to,
    String? categoryId,
    String? method,
    String? cursor,
    int? limit,
  }) async {
    final query = <String, String>{
      'from': ?from,
      'to': ?to,
      'category_id': ?categoryId,
      'method': ?method,
      'cursor': ?cursor,
      'limit': ?limit?.toString(),
    };
    final path = query.isEmpty
        ? '/v1/expenses'
        : '/v1/expenses?${Uri(queryParameters: query).query}';
    return ExpensePage.fromJson(await _getJson(path, accessToken: accessToken));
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

  /// `GET /v1/dashboard/briefing` (Charan C, owner only): the hisaab of
  /// `today`, `yesterday` or the `week` (D-076) as text to show and speak. Every figure in it is the server's.
  Future<String> briefing(String accessToken, {String day = 'today'}) async {
    final body = await _getJson(
      '/v1/dashboard/briefing?day=$day',
      accessToken: accessToken,
    );
    final text = body['text'];
    if (text is! String || text.isEmpty) {
      throw const ApiProtocolException('briefing without text');
    }
    return text;
  }

  /// `GET /v1/dues-ageing` (C2, D-067, owner only): how old each customer's
  /// unpaid udhaar is (FIFO), by customer id.
  Future<Map<String, DueAgeing>> duesAgeing(String accessToken) async {
    final list = await _getJsonList('/v1/dues-ageing', accessToken: accessToken);
    return {for (final row in list.map(DueAgeing.fromJson)) row.customerId: row};
  }

  /// `GET /v1/customers/{id}/reminder` (C2, owner only): the reminder draft;
  /// `text` is null when the customer owes nothing.
  Future<ReminderDraft> customerReminder(String accessToken, String customerId) async {
    final body = await _getJson('/v1/customers/$customerId/reminder', accessToken: accessToken);
    return ReminderDraft.fromJson(body);
  }

  // ------------------------------------------------------------ voice (V1, D-057)

  /// `POST /v1/voice/ticket` — signed. A 60-second, single-use ticket for one
  /// push-to-talk utterance. 503 `VOICE_NOT_CONFIGURED` when the server has no
  /// speech vendor; 429 when the shop's voice limit is reached.
  Future<VoiceTicket> requestVoiceTicket({
    required String accessToken,
    required String languageCode,
    required DeviceKeyPair deviceKeyPair,
  }) async {
    final body = await _postJson(
      '/v1/voice/ticket',
      {'language_code': languageCode},
      accessToken: accessToken,
      deviceKeyPair: deviceKeyPair,
    );
    return VoiceTicket.fromJson(body);
  }

  /// The WebSocket address for [ticket]: this client's origin with `ws`/`wss`.
  /// `POST /v1/voice/interpret` (Voice V2): one transcript in, a PROPOSAL out.
  /// Read-only on the server; the app reads it back and saves only on "Haan".
  /// `POST /v1/voice/speak`: BahiSaathi's reply as WAV audio (base64), Sarvam Bulbul.
  Future<String> speakAudio({required String accessToken, required String text, String language = 'hi-IN'}) async {
    final body = await _postJson('/v1/voice/speak', {'text': text, 'language': language}, accessToken: accessToken);
    final audio = body['audio_b64'];
    if (audio is! String) throw const ApiProtocolException('no audio');
    return audio;
  }

  /// `POST /v1/voice/fill`: fields for one form (CUSTOMER, ITEM, SALE). Read-only.
  Future<Map<String, dynamic>> voiceFill({
    required String accessToken,
    required String transcript,
    required String form,
  }) =>
      _postJson('/v1/voice/fill', {'transcript': transcript, 'form': form}, accessToken: accessToken);

  /// `POST /v1/voice/scan`: a bill photo -> New Sale lines. Read-only.
  Future<Map<String, dynamic>> scanBill({
    required String accessToken,
    required String imageB64,
    required String mime,
  }) =>
      _postJson('/v1/voice/scan', {'image_b64': imageB64, 'mime': mime}, accessToken: accessToken);

  Future<Map<String, dynamic>> interpretVoice({
    required String accessToken,
    required String transcript,
    List<Map<String, String>> history = const [],
    Map<String, dynamic>? pending,
  }) =>
      _postJson(
        '/v1/voice/interpret',
        {'transcript': transcript, 'history': history, 'pending': pending},
        accessToken: accessToken,
      );

  /// The ticket itself goes in the `X-Voice-Ticket` header, never in the URL,
  /// so no access or proxy log can record it.
  Uri voiceStreamUri(VoiceTicket ticket) {
    final base = Uri.parse(_baseUrl);
    return base.replace(scheme: base.scheme == 'https' ? 'wss' : 'ws', path: ticket.streamPath);
  }

  /// The access token a WebSocket handshake should carry: the session's
  /// current one when a session is attached (it may have been renewed).
  Future<String> currentAccessToken(String fallback) async {
    final source = tokenSource;
    return source == null ? fallback : source.currentToken(fallback);
  }

  Future<Map<String, dynamic>> _getJson(
    String path, {
    String? accessToken,
  }) async {
    final response = await _authed(accessToken, (token) => _get(path, token));
    return _decodeOrThrow(response);
  }

  /// A GET, sent once more if the connection dropped before any response came
  /// back (`ClientException`). That is how an idle pooled connection fails when
  /// the server has already closed it (uvicorn keeps one for 5 s) -- Home once
  /// opened on "Connection closed before full header was received" this way.
  /// Only GETs are resent: they change nothing. Writes keep their own
  /// idempotent retry (F7.5).
  Future<http.Response> _get(String path, String? token) async {
    final headers = {if (token != null) 'Authorization': 'Bearer $token'};
    try {
      return await _client.get(_uri(path), headers: headers);
    } on http.ClientException {
      return _client.get(_uri(path), headers: headers);
    }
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
    int? alsoAccept,
    String? accessToken,
    DeviceKeyPair? deviceKeyPair,
  }) async {
    final bodyBytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final response = await _authed(accessToken, (token) {
      // Built per attempt: a resend carries a fresh signature and nonce over
      // the very same bytes.
      final headers = <String, String>{
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
        if (deviceKeyPair != null)
          ...deviceKeyPair.signRequest(
            method: 'POST',
            path: path,
            body: bodyBytes,
          ),
      };
      return _client.post(_uri(path), headers: headers, body: bodyBytes);
    });
    return _decodeOrThrow(
      response,
      expectedStatus: expectedStatus,
      alsoAccept: alsoAccept,
    );
  }

  /// A list endpoint. The ledger collections return a bare JSON array, not an
  /// object wrapping one — `routes_ledger.py` declares
  /// `response_model=list[...]`, so `[...]` is what arrives on the wire.
  Future<List<Map<String, dynamic>>> _getJsonList(
    String path, {
    String? accessToken,
  }) async {
    final response = await _authed(accessToken, (token) => _get(path, token));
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
    int? alsoAccept,
  }) {
    // 204 No Content (PIN set, device revoke): nothing to decode.
    if (expectedStatus == 204 && response.statusCode == 204)
      return <String, dynamic>{};
    late final dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (e) {
      throw ApiProtocolException(
        'response was not valid JSON (status ${response.statusCode}): $e',
      );
    }

    if (response.statusCode != expectedStatus &&
        response.statusCode != alsoAccept) {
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
    int? alsoAccept,
  }) {
    final decoded = _decodeBodyOrThrow(
      response,
      expectedStatus: expectedStatus,
      alsoAccept: alsoAccept,
    );
    if (decoded is! Map<String, dynamic>) {
      throw ApiProtocolException('expected a JSON object, got: $decoded');
    }
    return decoded;
  }

  void close() => _client.close();
}
