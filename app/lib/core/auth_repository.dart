/// Ties together the device key, the API client and secure storage so the
/// screens only ever call three verbs: request a code, verify it, create a
/// shop. Everything about *how* sign-in works lives here, once.
library;

import 'api_client.dart';
import 'device_identity.dart';
import 'secure_storage.dart';

class AuthRepository {
  AuthRepository({
    BahiApiClient? apiClient,
    SecureStorage? secureStorage,
  }) : _api = apiClient ?? BahiApiClient(),
       _storage = secureStorage ?? SecureStorage();

  final BahiApiClient _api;
  final SecureStorage _storage;

  Future<OtpRequestResult> requestOtp(String phone) => _api.requestOtp(phone);

  Future<CreateShopResult> createShop({
    required String shopName,
    required String ownerPhone,
    required String ownerName,
  }) {
    return _api.createShop(
      shopName: shopName,
      ownerPhone: ownerPhone,
      ownerName: ownerName,
    );
  }

  /// Verifies the code and completes sign-in: generates this device's key
  /// the first time it is ever needed (and only then — a device keeps the
  /// same key across every later sign-in), registers it with the server,
  /// and saves the resulting session.
  Future<SignInResult> verifyOtpAndSignIn({
    required String requestId,
    required String code,
    required String phone,
    String deviceKind = 'PERSONAL',
  }) async {
    final keyPair = await _getOrCreateDeviceKeyPair();

    final result = await _api.verifyOtp(
      requestId: requestId,
      code: code,
      phone: phone,
      devicePublicKeyB64: keyPair.publicKeyDerBase64(),
      deviceKind: deviceKind,
    );

    await _storage.saveSession(
      StoredSession(
        accessToken: result.accessToken,
        refreshToken: result.refreshToken,
        tenantId: result.tenantId,
        userId: result.userId,
        deviceId: result.deviceId,
        role: result.role,
        seqPrefix: result.seqPrefix,
      ),
    );
    return result;
  }

  /// The already-signed-in session, or `null` if this device has never
  /// completed sign-in (or was signed out).
  Future<StoredSession?> currentSession() => _storage.readSession();

  /// `GET /v1/bootstrap` for the saved session's access token.
  Future<Map<String, dynamic>> bootstrap(String accessToken) =>
      _api.bootstrap(accessToken);

  Future<void> signOut() => _storage.clearAll();

  Future<DeviceKeyPair> _getOrCreateDeviceKeyPair() async {
    final saved = await _storage.readDevicePrivateScalar();
    if (saved != null) {
      return DeviceKeyPair.fromPrivateScalarHex(saved);
    }
    final generated = generateDeviceKeyPair();
    await _storage.saveDevicePrivateScalar(generated.privateScalarHex());
    return generated;
  }

  void dispose() => _api.close();
}
