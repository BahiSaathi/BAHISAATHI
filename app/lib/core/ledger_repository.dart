/// Ties together the API client and the device-side types for every khata
/// write, so the screens only ever call plain verbs — the same shape as
/// `AuthRepository` for the auth flow. Idempotency keys are *minted* here
/// ([newIdempotencyKey]) but owned by the calling screen, which holds one
/// per write attempt; see [LedgerRepository.recordUdhaar].
library;

import 'dart:async';
import 'dart:math';
import 'dart:convert';
import 'dart:typed_data';

import 'api_client.dart';
import 'secure_storage.dart';

/// A previously uncertain write was replayed from encrypted storage. The
/// current form was intentionally not sent; the user should inspect the
/// ledger before entering another transaction.
class PendingMoneyWriteRecovered<T> implements Exception {
  const PendingMoneyWriteRecovered(this.result);
  final T result;
}

abstract class PendingMoneyWriteBlocked implements Exception {
  const PendingMoneyWriteBlocked();
  String get messageHi;
}

class PendingMoneyWriteIdentityMismatch extends PendingMoneyWriteBlocked {
  const PendingMoneyWriteIdentityMismatch();
  @override
  String get messageHi =>
      'Is device par doosre account ki ek adhuri entry hai. Purane account mein sign in karke uska hisaab dekhein.';
}

class PendingMoneyWriteCorrupt extends PendingMoneyWriteBlocked {
  const PendingMoneyWriteCorrupt();
  @override
  String get messageHi =>
      'Ek purani adhuri entry khul nahi pa rahi. Nayi entry dobara bhejne se pehle ledger check karein ya support se baat karein.';
}

class LedgerRepository {
  LedgerRepository({BahiApiClient? apiClient, SecureStorage? secureStorage})
    : _api = apiClient ?? BahiApiClient(),
      _storage = secureStorage ?? SecureStorage();

  final BahiApiClient _api;
  final Map<String, String> _activeMoneyWrites = {};
  final Map<String, String> _activeMoneyTokens = {};
  final Map<String, Future<void>> _moneyWriteTails = {};

  /// Where this device's signing key lives — the same key `AuthRepository`
  /// generates at sign-in, loaded here rather than regenerated, since every
  /// money-writing call below needs to sign with it too.
  final SecureStorage _storage;

  Future<T> _durableMoneyWrite<T>(
    String kind,
    String accessToken,
    Map<String, dynamic> request,
    Future<T> Function(Map<String, dynamic>) send,
  ) async {
    final previous = _moneyWriteTails[kind] ?? Future<void>.value();
    final release = Completer<void>();
    _moneyWriteTails[kind] = release.future;
    await previous;
    try {
      return await _durableMoneyWriteLocked(kind, accessToken, request, send);
    } finally {
      release.complete();
      if (identical(_moneyWriteTails[kind], release.future)) {
        _moneyWriteTails.remove(kind);
      }
    }
  }

  Future<T> _durableMoneyWriteLocked<T>(
    String kind,
    String accessToken,
    Map<String, dynamic> request,
    Future<T> Function(Map<String, dynamic>) send,
  ) async {
    final session = await _storage.readSession();
    final identity = session == null
        ? null
        : {
            'tenant_id': session.tenantId,
            'user_id': session.userId,
            'device_id': session.deviceId,
          };
    final encodedRequest = jsonEncode({
      'version': 1,
      'identity': identity,
      'request': request,
    });
    final priorJson = await _storage.readPendingMoneyWrite(kind);
    if (priorJson != null) {
      final dynamic decoded;
      try {
        decoded = jsonDecode(priorJson);
      } on FormatException {
        throw const PendingMoneyWriteCorrupt();
      }
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != 1 ||
          decoded['request'] is! Map<String, dynamic> ||
          (decoded['identity'] != null &&
              decoded['identity'] is! Map<String, dynamic>)) {
        throw const PendingMoneyWriteCorrupt();
      }
      final envelope = decoded;
      final priorIdentity = envelope['identity'] as Map<String, dynamic>?;
      final isSameLiveAttempt =
          _activeMoneyWrites[kind] == priorJson && encodedRequest == priorJson;
      if (priorIdentity == null && _activeMoneyTokens[kind] != accessToken) {
        throw const PendingMoneyWriteIdentityMismatch();
      }
      if (priorIdentity != null &&
          (identity == null ||
              priorIdentity['tenant_id'] != identity['tenant_id'] ||
              priorIdentity['user_id'] != identity['user_id'] ||
              priorIdentity['device_id'] != identity['device_id'])) {
        throw const PendingMoneyWriteIdentityMismatch();
      }
      final prior = envelope['request'] as Map<String, dynamic>;
      const requiredFields = {
        'udhaar': [
          'customer_id',
          'amount_paise',
          'note',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
        'payment_in': [
          'customer_id',
          'amount_paise',
          'method',
          'note',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
        'sale': [
          'customer_id',
          'lines',
          'discount_paise',
          'cash_paise',
          'digital_paise',
          'note',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
        'purchase': [
          'supplier_id',
          'supplier_bill_no',
          'lines',
          'cash_paise',
          'digital_paise',
          'note',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
        'payment_out': [
          'supplier_id',
          'amount_paise',
          'method',
          'note',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
        'expense': [
          'category_id',
          'amount_paise',
          'method',
          'note',
          'reference',
          'occurred_at',
          'business_date',
          'idempotency_key',
        ],
      };
      if (!requiredFields.containsKey(kind) ||
          !requiredFields[kind]!.every(prior.containsKey)) {
        throw const PendingMoneyWriteCorrupt();
      }
      late final T result;
      try {
        result = await send(prior);
      } on ApiException catch (error) {
        if (error.statusCode < 500 &&
            error.statusCode != 408 &&
            error.statusCode != 425 &&
            error.statusCode != 429) {
          await _storage.clearPendingMoneyWrite(kind);
          _activeMoneyWrites.remove(kind);
          _activeMoneyTokens.remove(kind);
        }
        rethrow;
      } on TypeError {
        throw const PendingMoneyWriteCorrupt();
      } on FormatException {
        throw const PendingMoneyWriteCorrupt();
      }
      await _storage.clearPendingMoneyWrite(kind);
      _activeMoneyWrites.remove(kind);
      _activeMoneyTokens.remove(kind);
      if (!isSameLiveAttempt) throw PendingMoneyWriteRecovered<T>(result);
      return result;
    }

    final encoded = encodedRequest;
    await _storage.savePendingMoneyWrite(kind, encoded);
    _activeMoneyWrites[kind] = encoded;
    _activeMoneyTokens[kind] = accessToken;
    try {
      final result = await send(request);
      await _storage.clearPendingMoneyWrite(kind);
      _activeMoneyWrites.remove(kind);
      _activeMoneyTokens.remove(kind);
      return result;
    } on ApiException catch (error) {
      // A 4xx is a definite refusal. A 5xx can happen after commit and must
      // retain the exact request for an idempotent replay.
      if (error.statusCode < 500 &&
          error.statusCode != 408 &&
          error.statusCode != 425 &&
          error.statusCode != 429) {
        await _storage.clearPendingMoneyWrite(kind);
        _activeMoneyWrites.remove(kind);
        _activeMoneyTokens.remove(kind);
      }
      rethrow;
    }
  }

  /// Where every request's access token comes from once signed in (F7.2).
  set tokenSource(AccessTokenSource? source) => _api.tokenSource = source;

  Future<List<CustomerSummary>> listCustomers(String accessToken, {bool includeArchived = false}) =>
      _api.listCustomers(accessToken, includeArchived: includeArchived);

  /// D-072: take customers (or suppliers) off the list, or bring them back.
  Future<void> archiveParties({
    required String accessToken,
    required bool suppliers,
    required List<String> ids,
    required bool archived,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.archiveParties(
      accessToken: accessToken,
      suppliers: suppliers,
      ids: ids,
      archived: archived,
      deviceKeyPair: keyPair,
    );
  }

  Future<CustomerDetail> getCustomer(String accessToken, String customerId) =>
      _api.getCustomer(accessToken, customerId);

  Future<List<LedgerEntry>> customerLedger(
    String accessToken,
    String customerId,
  ) => _api.customerLedger(accessToken, customerId);

  Future<CreateCustomerResult> createCustomer({
    required String accessToken,
    required String name,
    String? phone,
    int creditLimitPaise = 0,
    int openingBalancePaise = 0,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createCustomer(
      accessToken: accessToken,
      name: name,
      phone: phone,
      creditLimitPaise: creditLimitPaise,
      openingBalancePaise: openingBalancePaise,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  /// Records udhaar for `customerId`.
  ///
  /// `idempotencyKey` is **passed in by the caller and deliberately not
  /// generated here**, because the key belongs to one logical write
  /// *attempt*, not to one method call. The failure mode it exists for is
  /// not a double-tap (a disabled Save button covers that): it is a
  /// shopkeeper on patchy mobile data whose request reached the server and
  /// committed, but whose *response* was lost to a timeout. The UI shows an
  /// error, Save re-enables, they tap again. If that retry carried a new
  /// key the server would correctly treat it as a second, distinct sale and
  /// the customer would be charged twice.
  ///
  /// So the calling screen mints one key with [newIdempotencyKey] when the
  /// user reaches the read-back step and holds it in its state, sending the
  /// same key on every retry of that attempt, and minting a fresh one only
  /// for a genuinely new entry or after the amount/customer/note materially
  /// changes.
  ///
  /// `occurredAt` must be frozen by the caller for the same reason: the
  /// server hashes `amount_paise`, `note`, `occurred_at` and
  /// `business_date` into `content_hash` and compares it against the stored
  /// envelope for this key (`ledger/service.py`). A retry that reused the
  /// key but re-read the clock would be a 409 `IDEMPOTENCY_CONFLICT`, not
  /// an idempotent replay.
  Future<RecordTxnResult> recordUdhaar({
    required String accessToken,
    required String customerId,
    required int amountPaise,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'udhaar',
      accessToken,
      {
        'customer_id': customerId,
        'amount_paise': amountPaise,
        'note': note,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        return _api.recordUdhaar(
          accessToken: accessToken,
          customerId: p['customer_id'] as String,
          amountPaise: p['amount_paise'] as int,
          note: p['note'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  /// Records a payment received for `customerId`. Same idempotency-key
  /// contract as [recordUdhaar] — `method` is hashed into the server's
  /// `content_hash` too, so it is part of what "materially changed" means
  /// for the calling screen.
  Future<RecordTxnResult> recordPayment({
    required String accessToken,
    required String customerId,
    required int amountPaise,
    required String method,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'payment_in',
      accessToken,
      {
        'customer_id': customerId,
        'amount_paise': amountPaise,
        'method': method,
        'note': note,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        return _api.recordPayment(
          accessToken: accessToken,
          customerId: p['customer_id'] as String,
          amountPaise: p['amount_paise'] as int,
          method: p['method'] as String,
          note: p['note'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  /// Records one itemised bill. Same caller-owned idempotency-key and
  /// frozen-`occurredAt` contract as [recordUdhaar]: the server hashes the
  /// customer, every line, the discount, both received amounts, the note,
  /// `occurred_at` and `business_date`, so a retry must resend all of them
  /// unchanged with the same key.
  Future<SaleRecord> createSale({
    required String accessToken,
    String? customerId,
    required List<SaleLineInput> lines,
    int discountPaise = 0,
    int cashPaise = 0,
    int digitalPaise = 0,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'sale',
      accessToken,
      {
        'customer_id': customerId,
        'lines': [for (final line in lines) line.toJson()],
        'discount_paise': discountPaise,
        'cash_paise': cashPaise,
        'digital_paise': digitalPaise,
        'note': note,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        final savedLines = (p['lines'] as List)
            .cast<Map<String, dynamic>>()
            .map(
              (line) => SaleLineInput(
                description: line['description'] as String,
                qtyBase: line['qty_base'] as String,
                unit: line['unit'] as String?,
                unitPricePaise: line['unit_price_paise'] as int,
                productId: line['product_id'] as String?,
              ),
            )
            .toList();
        return _api.createSale(
          accessToken: accessToken,
          customerId: p['customer_id'] as String?,
          lines: savedLines,
          discountPaise: p['discount_paise'] as int,
          cashPaise: p['cash_paise'] as int,
          digitalPaise: p['digital_paise'] as int,
          note: p['note'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  Future<List<SaleRecord>> listSales(
    String accessToken, {
    String? from,
    String? to,
    String? customerId,
    int? limit,
  }) => _api.listSales(
    accessToken,
    from: from,
    to: to,
    customerId: customerId,
    limit: limit,
  );

  Future<List<TransactionRecord>> listTransactions(
    String accessToken, {
    String? from,
    String? to,
    int? limit,
  }) => _api.listTransactions(accessToken, from: from, to: to, limit: limit);

  Future<SaleRecord> getSale(String accessToken, String txnId) =>
      _api.getSale(accessToken, txnId);

  // ------------------------------------------------------------ items (F3)
  // Same caller-owned idempotency-key and frozen-occurredAt contract as the
  // money writes above.

  Future<List<ProductRecord>> listProducts(
    String accessToken, {
    bool includeArchived = false,
  }) => _api.listProducts(accessToken, includeArchived: includeArchived);

  Future<List<StockMovementRecord>> listMovements(
    String accessToken,
    String productId,
  ) => _api.listMovements(accessToken, productId);

  Future<ProductRecord> createProduct({
    required String accessToken,
    required String name,
    required String unit,
    required int salePricePaise,
    int? purchasePricePaise,
    String? lowStockQty,
    String? openingStockQty,
    String? barcode,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createProduct(
      accessToken: accessToken,
      name: name,
      unit: unit,
      salePricePaise: salePricePaise,
      purchasePricePaise: purchasePricePaise,
      lowStockQty: lowStockQty,
      openingStockQty: openingStockQty,
      barcode: barcode,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  Future<Map<String, dynamic>> readItemsPdf(String accessToken, Uint8List pdf) =>
      _api.readItemsPdf(accessToken: accessToken, pdf: pdf);

  Future<int> importProducts({
    required String accessToken,
    required List<Map<String, Object?>> items,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.importProducts(
      accessToken: accessToken,
      items: items,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  Future<ProductRecord> updateProduct({
    required String accessToken,
    required String productId,
    required Map<String, Object?> changes,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.updateProduct(
      accessToken: accessToken,
      productId: productId,
      changes: changes,
      deviceKeyPair: keyPair,
    );
  }

  Future<(StockMovementRecord, ProductRecord)> adjustStock({
    required String accessToken,
    required String productId,
    required String reason,
    String? qty,
    String? countedQty,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.adjustStock(
      accessToken: accessToken,
      productId: productId,
      reason: reason,
      qty: qty,
      countedQty: countedQty,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  // ------------------------------------------------- suppliers and purchases (F4)

  Future<List<SupplierRecord>> listSuppliers(String accessToken, {bool includeArchived = false}) =>
      _api.listSuppliers(accessToken, includeArchived: includeArchived);

  Future<SupplierRecord> createSupplier({
    required String accessToken,
    required String name,
    String? phone,
    int openingBalancePaise = 0,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createSupplier(
      accessToken: accessToken,
      name: name,
      phone: phone,
      openingBalancePaise: openingBalancePaise,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  Future<PurchaseRecord> createPurchase({
    required String accessToken,
    String? supplierId,
    String? supplierBillNo,
    required List<PurchaseLineInput> lines,
    int cashPaise = 0,
    int digitalPaise = 0,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'purchase',
      accessToken,
      {
        'supplier_id': supplierId,
        'supplier_bill_no': supplierBillNo,
        'lines': [for (final line in lines) line.toJson()],
        'cash_paise': cashPaise,
        'digital_paise': digitalPaise,
        'note': note,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        final savedLines = (p['lines'] as List)
            .cast<Map<String, dynamic>>()
            .map(
              (line) => PurchaseLineInput(
                productId: line['product_id'] as String,
                qtyBase: line['qty_base'] as String,
                unitCostPaise: line['unit_cost_paise'] as int,
              ),
            )
            .toList();
        return _api.createPurchase(
          accessToken: accessToken,
          supplierId: p['supplier_id'] as String?,
          supplierBillNo: p['supplier_bill_no'] as String?,
          lines: savedLines,
          cashPaise: p['cash_paise'] as int,
          digitalPaise: p['digital_paise'] as int,
          note: p['note'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  Future<RecordTxnResult> payOut({
    required String accessToken,
    required String supplierId,
    required int amountPaise,
    required String method,
    String? note,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'payment_out',
      accessToken,
      {
        'supplier_id': supplierId,
        'amount_paise': amountPaise,
        'method': method,
        'note': note,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        return _api.payOut(
          accessToken: accessToken,
          supplierId: p['supplier_id'] as String,
          amountPaise: p['amount_paise'] as int,
          method: p['method'] as String,
          note: p['note'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  // ------------------------------------------------------ business details (F6)

  Future<BusinessProfileRecord> getBusinessProfile(String accessToken) =>
      _api.getBusinessProfile(accessToken);

  Future<BusinessProfileRecord> saveBusinessProfile({
    required String accessToken,
    required BusinessProfileRecord details,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.saveBusinessProfile(
      accessToken: accessToken,
      details: details,
      deviceKeyPair: keyPair,
    );
  }

  // ------------------------------------------------------ PIN and team (F7.4)

  /// Sets this person's own PIN (device-signed).
  Future<void> setPin({
    required String accessToken,
    required String pin,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.setPin(
      accessToken: accessToken,
      pin: pin,
      deviceKeyPair: keyPair,
    );
  }

  /// Checks the PIN; on success the session carries a fresh PIN check for a
  /// few minutes (the server's re-check window).
  Future<void> verifyPin({required String accessToken, required String pin}) =>
      _api.verifyPin(accessToken: accessToken, pin: pin);

  /// A forgotten PIN, replaced with the shop's recovery code (device-signed).
  Future<void> resetPin({
    required String accessToken,
    required String recoveryCode,
    required String newPin,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.resetPin(
      accessToken: accessToken,
      recoveryCode: recoveryCode,
      newPin: newPin,
      deviceKeyPair: keyPair,
    );
  }

  Future<String> createRecoveryCode(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createRecoveryCode(
      accessToken: accessToken,
      deviceKeyPair: keyPair,
    );
  }

  Future<PinResetState> requestPinReset(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.requestPinReset(
      accessToken: accessToken,
      deviceKeyPair: keyPair,
    );
  }

  Future<void> cancelPinReset(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.cancelPinReset(accessToken: accessToken, deviceKeyPair: keyPair);
  }

  Future<List<ShopUser>> listUsers(String accessToken) =>
      _api.listUsers(accessToken);

  Future<List<ShopDevice>> listDevices(String accessToken) =>
      _api.listDevices(accessToken);

  Future<void> addHelper({
    required String accessToken,
    required String email,
    required String displayName,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.addHelper(
      accessToken: accessToken,
      email: email,
      displayName: displayName,
      deviceKeyPair: keyPair,
    );
  }

  Future<void> revokeDevice({
    required String accessToken,
    required String deviceId,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.revokeDevice(
      accessToken: accessToken,
      deviceId: deviceId,
      deviceKeyPair: keyPair,
    );
  }

  // ------------------------------------------------ fingerprint (D-065)

  Future<({bool allowed, bool enabled})> biometricStatus(String accessToken) =>
      _api.biometricStatus(accessToken);

  /// Device-signed; the server also wants a fresh PIN check (wrap in
  /// `runWithPin(..., allowFingerprint: false)`).
  Future<void> biometricEnroll({required String accessToken, required String publicKeyB64}) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.biometricEnroll(
        accessToken: accessToken, publicKeyB64: publicKeyB64, deviceKeyPair: keyPair);
  }

  Future<void> biometricDisable(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.biometricDisable(accessToken: accessToken, deviceKeyPair: keyPair);
  }

  Future<String> biometricChallenge(String accessToken) => _api.biometricChallenge(accessToken);

  Future<void> biometricVerify({
    required String accessToken,
    required String challenge,
    required String signatureB64,
  }) =>
      _api.biometricVerify(
          accessToken: accessToken, challenge: challenge, signatureB64: signatureB64);

  /// F7.6 (D-064): the owner takes back khata entries — device-signed, behind
  /// the PIN re-check (wrap the call in `runWithPin`). Nothing is deleted: the
  /// server adds a linked reversing entry for each. `idempotencyKey`,
  /// `occurredAt` and `businessDate` are frozen by the caller for the whole
  /// attempt, so the retry after the PIN check can never take back twice.
  Future<ReverseEntriesResult> reverseEntries({
    required String accessToken,
    required String customerId,
    required List<String> txnIds,
    String? reason,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.reverseEntries(
      accessToken: accessToken,
      customerId: customerId,
      txnIds: txnIds,
      reason: reason,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  // ------------------------------------------------------------ voice (V1, D-057)

  /// Voice V2: what the shopkeeper said, as a proposal to confirm. Nothing is written.
  Future<String> speakAudio(String accessToken, String text, {String language = 'hi-IN'}) =>
      _api.speakAudio(accessToken: accessToken, text: text, language: language);

  Future<Map<String, dynamic>> voiceFill(String accessToken, String transcript, String form) =>
      _api.voiceFill(accessToken: accessToken, transcript: transcript, form: form);

  Future<Map<String, dynamic>> scanBill(String accessToken, String imageB64, String mime) =>
      _api.scanBill(accessToken: accessToken, imageB64: imageB64, mime: mime);

  Future<Map<String, dynamic>> interpretVoice(
    String accessToken,
    String transcript, {
    List<Map<String, String>> history = const [],
    Map<String, dynamic>? pending,
  }) =>
      _api.interpretVoice(accessToken: accessToken, transcript: transcript, history: history, pending: pending);


  /// A signed request for one utterance's voice ticket. Nothing is written.
  Future<VoiceTicket> requestVoiceTicket(String accessToken, {required String languageCode}) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.requestVoiceTicket(
      accessToken: accessToken,
      languageCode: languageCode,
      deviceKeyPair: keyPair,
    );
  }

  /// Where to open the stream for [ticket], and the headers to open it with:
  /// the same device's bearer token, which the server matches to the ticket,
  /// and the ticket itself in a header (never in the URL).
  Future<(Uri, Map<String, String>)> voiceStreamTarget(String accessToken, VoiceTicket ticket) async {
    final token = await _api.currentAccessToken(accessToken);
    return (
      _api.voiceStreamUri(ticket),
      {'Authorization': 'Bearer $token', 'X-Voice-Ticket': ticket.ticket},
    );
  }

  // -------------------------------------------------------------- expenses (F5)

  Future<List<ExpenseCategoryRecord>> listExpenseCategories(
    String accessToken,
  ) => _api.listExpenseCategories(accessToken);

  Future<ExpenseCategoryRecord> createExpenseCategory({
    required String accessToken,
    required String name,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createExpenseCategory(
      accessToken: accessToken,
      name: name,
      deviceKeyPair: keyPair,
    );
  }

  Future<ExpenseRecord> createExpense({
    required String accessToken,
    required String categoryId,
    required int amountPaise,
    required String method,
    String? note,
    String? reference,
    required DateTime occurredAt,
    required String businessDate,
    required String idempotencyKey,
  }) async {
    return _durableMoneyWrite(
      'expense',
      accessToken,
      {
        'category_id': categoryId,
        'amount_paise': amountPaise,
        'method': method,
        'note': note,
        'reference': reference,
        'occurred_at': occurredAt.toUtc().toIso8601String(),
        'business_date': businessDate,
        'idempotency_key': idempotencyKey,
      },
      (p) async {
        final keyPair = await _storage.loadOrCreateDeviceKeyPair();
        return _api.createExpense(
          accessToken: accessToken,
          categoryId: p['category_id'] as String,
          amountPaise: p['amount_paise'] as int,
          method: p['method'] as String,
          note: p['note'] as String?,
          reference: p['reference'] as String?,
          occurredAt: p['occurred_at'] as String,
          businessDate: p['business_date'] as String,
          idempotencyKey: p['idempotency_key'] as String,
          deviceKeyPair: keyPair,
        );
      },
    );
  }

  Future<ExpensePage> listExpenses(
    String accessToken, {
    String? from,
    String? to,
    String? categoryId,
    String? method,
    String? cursor,
    int? limit,
  }) => _api.listExpenses(
    accessToken,
    from: from,
    to: to,
    categoryId: categoryId,
    method: method,
    cursor: cursor,
    limit: limit,
  );

  Future<DashboardSummary> dashboardSummary(
    String accessToken,
    String businessDate,
  ) => _api.dashboardSummary(accessToken, businessDate);

  /// Charan C: the day's hisaab as one sentence (owner only).
  Future<String> briefing(String accessToken, {String day = 'today'}) =>
      _api.briefing(accessToken, day: day);

  /// C2 (D-067, owner only): how old each customer's unpaid udhaar is.
  Future<Map<String, DueAgeing>> duesAgeing(String accessToken) => _api.duesAgeing(accessToken);

  /// C2 (D-067, owner only): the reminder draft for one customer.
  Future<ReminderDraft> customerReminder(String accessToken, String customerId) =>
      _api.customerReminder(accessToken, customerId);

  void dispose() => _api.close();
}

/// Mints one idempotency key for one logical write attempt. Call this when
/// the user reaches a read-back step, hold the result in the screen's state,
/// and reuse it for every retry of that attempt — see
/// [LedgerRepository.recordUdhaar] for why.
///
/// A random v4-shaped UUID, generated without adding a package: 16 bytes
/// from the OS CSPRNG (`dart:math`'s `Random.secure()`, the same source
/// `device_identity.dart` uses), with the version and variant bits set per
/// RFC 4122 §4.4, formatted as the standard 8-4-4-4-12 hex string.
String newIdempotencyKey() {
  final rng = Random.secure();
  final bytes = Uint8List(16);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  bytes[6] = (bytes[6] & 0x0F) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3F) | 0x80; // variant 10xx
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20, 32)}';
}
