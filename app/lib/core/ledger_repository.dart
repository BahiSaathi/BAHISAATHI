/// Ties together the API client and the device-side types for every khata
/// write, so the screens only ever call plain verbs — the same shape as
/// `AuthRepository` for the auth flow. Idempotency keys are *minted* here
/// ([newIdempotencyKey]) but owned by the calling screen, which holds one
/// per write attempt; see [LedgerRepository.recordUdhaar].
library;

import 'dart:math';
import 'dart:typed_data';

import 'api_client.dart';
import 'secure_storage.dart';

class LedgerRepository {
  LedgerRepository({BahiApiClient? apiClient, SecureStorage? secureStorage})
      : _api = apiClient ?? BahiApiClient(),
        _storage = secureStorage ?? SecureStorage();

  final BahiApiClient _api;

  /// Where this device's signing key lives — the same key `AuthRepository`
  /// generates at sign-in, loaded here rather than regenerated, since every
  /// money-writing call below needs to sign with it too.
  final SecureStorage _storage;

  /// Where every request's access token comes from once signed in (F7.2).
  set tokenSource(AccessTokenSource? source) => _api.tokenSource = source;

  Future<List<CustomerSummary>> listCustomers(String accessToken) =>
      _api.listCustomers(accessToken);

  Future<CustomerDetail> getCustomer(String accessToken, String customerId) =>
      _api.getCustomer(accessToken, customerId);

  Future<List<LedgerEntry>> customerLedger(
    String accessToken,
    String customerId,
  ) =>
      _api.customerLedger(accessToken, customerId);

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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.recordUdhaar(
      accessToken: accessToken,
      customerId: customerId,
      amountPaise: amountPaise,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.recordPayment(
      accessToken: accessToken,
      customerId: customerId,
      amountPaise: amountPaise,
      method: method,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createSale(
      accessToken: accessToken,
      customerId: customerId,
      lines: lines,
      discountPaise: discountPaise,
      cashPaise: cashPaise,
      digitalPaise: digitalPaise,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
    );
  }

  Future<List<SaleRecord>> listSales(
    String accessToken, {
    String? from,
    String? to,
    String? customerId,
    int? limit,
  }) =>
      _api.listSales(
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
  }) =>
      _api.listTransactions(accessToken, from: from, to: to, limit: limit);

  Future<SaleRecord> getSale(String accessToken, String txnId) =>
      _api.getSale(accessToken, txnId);

  // ------------------------------------------------------------ items (F3)
  // Same caller-owned idempotency-key and frozen-occurredAt contract as the
  // money writes above.

  Future<List<ProductRecord>> listProducts(String accessToken, {bool includeArchived = false}) =>
      _api.listProducts(accessToken, includeArchived: includeArchived);

  Future<List<StockMovementRecord>> listMovements(String accessToken, String productId) =>
      _api.listMovements(accessToken, productId);

  Future<ProductRecord> createProduct({
    required String accessToken,
    required String name,
    required String unit,
    required int salePricePaise,
    int? purchasePricePaise,
    String? lowStockQty,
    String? openingStockQty,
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

  Future<List<SupplierRecord>> listSuppliers(String accessToken) => _api.listSuppliers(accessToken);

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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createPurchase(
      accessToken: accessToken,
      supplierId: supplierId,
      supplierBillNo: supplierBillNo,
      lines: lines,
      cashPaise: cashPaise,
      digitalPaise: digitalPaise,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.payOut(
      accessToken: accessToken,
      supplierId: supplierId,
      amountPaise: amountPaise,
      method: method,
      note: note,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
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
    return _api.saveBusinessProfile(accessToken: accessToken, details: details, deviceKeyPair: keyPair);
  }

  // ------------------------------------------------------ PIN and team (F7.4)

  /// Sets this person's own PIN (device-signed).
  Future<void> setPin({required String accessToken, required String pin}) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.setPin(accessToken: accessToken, pin: pin, deviceKeyPair: keyPair);
  }

  /// Checks the PIN; on success the session carries a fresh PIN check for a
  /// few minutes (the server's re-check window).
  Future<void> verifyPin({required String accessToken, required String pin}) =>
      _api.verifyPin(accessToken: accessToken, pin: pin);

  /// A forgotten PIN, replaced with the shop's recovery code (device-signed).
  Future<void> resetPin({required String accessToken, required String recoveryCode, required String newPin}) async {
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
    return _api.createRecoveryCode(accessToken: accessToken, deviceKeyPair: keyPair);
  }

  Future<PinResetState> requestPinReset(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.requestPinReset(accessToken: accessToken, deviceKeyPair: keyPair);
  }

  Future<void> cancelPinReset(String accessToken) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.cancelPinReset(accessToken: accessToken, deviceKeyPair: keyPair);
  }

  Future<List<ShopUser>> listUsers(String accessToken) => _api.listUsers(accessToken);

  Future<List<ShopDevice>> listDevices(String accessToken) => _api.listDevices(accessToken);

  Future<void> addHelper({required String accessToken, required String phone, required String displayName}) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.addHelper(accessToken: accessToken, phone: phone, displayName: displayName, deviceKeyPair: keyPair);
  }

  Future<void> revokeDevice({required String accessToken, required String deviceId}) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    await _api.revokeDevice(accessToken: accessToken, deviceId: deviceId, deviceKeyPair: keyPair);
  }

  // -------------------------------------------------------------- expenses (F5)

  Future<List<ExpenseCategoryRecord>> listExpenseCategories(String accessToken) =>
      _api.listExpenseCategories(accessToken);

  Future<ExpenseCategoryRecord> createExpenseCategory({
    required String accessToken,
    required String name,
  }) async {
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createExpenseCategory(accessToken: accessToken, name: name, deviceKeyPair: keyPair);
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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();
    return _api.createExpense(
      accessToken: accessToken,
      categoryId: categoryId,
      amountPaise: amountPaise,
      method: method,
      note: note,
      reference: reference,
      occurredAt: occurredAt.toUtc().toIso8601String(),
      businessDate: businessDate,
      idempotencyKey: idempotencyKey,
      deviceKeyPair: keyPair,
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
  }) =>
      _api.listExpenses(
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
  ) =>
      _api.dashboardSummary(accessToken, businessDate);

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
