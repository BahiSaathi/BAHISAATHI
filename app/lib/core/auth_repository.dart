/// Ties together the device key, the API client and secure storage so the
/// screens only ever call three verbs: request a code, verify it, create a
/// shop. Everything about *how* sign-in works lives here, once.
library;

import 'dart:async';

import 'api_client.dart';
import 'secure_storage.dart';

/// How long a token renewal may take before it counts as a lost response.
const kRenewalTimeout = Duration(seconds: 20);

class AuthRepository {
  AuthRepository({BahiApiClient? apiClient, SecureStorage? secureStorage})
    : _api = apiClient ?? BahiApiClient(),
      _storage = secureStorage ?? SecureStorage();

  final BahiApiClient _api;
  final SecureStorage _storage;

  /// Where authenticated requests (bootstrap, devices) get their token (F7.2).
  set tokenSource(AccessTokenSource? source) => _api.tokenSource = source;

  Future<OtpRequestResult> requestOtp(String phone) => _api.requestOtp(phone);

  Future<bool> demoLoginEnabled() => _api.demoLoginEnabled();

  /// Demo login: sign in, or (with [shopName]/[ownerName]) create a shop, with a
  /// login ID + PIN. The session that comes back is the ordinary one.
  Future<SignInResult> demoAuth({
    required String loginId,
    required String pin,
    String? shopName,
    String? ownerName,
  }) async {
    final pair = await _storage.loadOrCreateDeviceKeyPair();
    final body = await _api.demoAuth(
      signUp: shopName != null,
      loginId: loginId,
      pin: pin,
      devicePublicKeyB64: pair.publicKeyDerBase64(),
      shopName: shopName,
      ownerName: ownerName,
    );
    final session = _signInResult(body);
    await _saveSignIn(session);
    return session;
  }

  Future<SignInResult?> signInWithGoogle(String idToken) async {
    final pair = await _storage.loadOrCreateDeviceKeyPair();
    final body = await _api.googleSignIn(
      idToken: idToken,
      devicePublicKeyB64: pair.publicKeyDerBase64(),
    );
    if (body['status'] == 'SIGNUP_REQUIRED') return null;
    final session = _signInResult(body['session'] as Map<String, dynamic>);
    await _saveSignIn(session);
    return session;
  }

  Future<(SignInResult, String)> createGoogleShop({
    required String idToken,
    required String shopName,
    required String ownerName,
  }) async {
    final pair = await _storage.loadOrCreateDeviceKeyPair();
    final body = await _api.createGoogleShop(
      idToken: idToken,
      devicePublicKeyB64: pair.publicKeyDerBase64(),
      shopName: shopName,
      ownerName: ownerName,
    );
    final session = _signInResult(body['session'] as Map<String, dynamic>);
    await _saveSignIn(session);
    return (session, body['recovery_code'] as String);
  }

  Future<(SignInResult, String)> claimGoogleShop({
    required String idToken,
    required String phone,
    required String recoveryCode,
  }) async {
    final pair = await _storage.loadOrCreateDeviceKeyPair();
    final body = await _api.claimGoogleShop(
      idToken: idToken,
      devicePublicKeyB64: pair.publicKeyDerBase64(),
      phone: phone,
      recoveryCode: recoveryCode,
    );
    final session = _signInResult(body['session'] as Map<String, dynamic>);
    await _saveSignIn(session);
    return (session, body['recovery_code'] as String);
  }

  SignInResult _signInResult(Map<String, dynamic> body) => SignInResult(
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

  Future<void> _saveSignIn(SignInResult r) => _storage.saveSession(
    StoredSession(
      accessToken: r.accessToken,
      refreshToken: r.refreshToken,
      tenantId: r.tenantId,
      userId: r.userId,
      deviceId: r.deviceId,
      role: r.role,
      seqPrefix: r.seqPrefix,
    ),
  );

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
    final keyPair = await _storage.loadOrCreateDeviceKeyPair();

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

  /// Rotates the saved session's token pair via `POST /v1/auth/refresh`, for
  /// resuming a cold start: the access token saved at sign-in lives only 15
  /// minutes (`ACCESS_TOKEN_TTL_S`), so it must be assumed dead on relaunch
  /// rather than trusted as-is.
  ///
  /// Throws (an [ApiException], an [ApiProtocolException], or a transport
  /// error) if there is no saved session, or if the refresh is rejected for
  /// any reason — an expired/revoked refresh token, a device the server no
  /// longer recognises, no network, anything. This method does not decide
  /// what a failure means; it does not touch storage on failure, either, so
  /// the still-stale session is left exactly as it was for the caller to act
  /// on (see `app.dart`'s `_resumeSession`, which clears it via [signOut]).
  /// On success, the new token pair is saved over the old one and returned
  /// as the updated [StoredSession].
  Future<StoredSession> refreshSession() async {
    final session = await _storage.readSession();
    if (session == null) {
      throw StateError('refreshSession called with no saved session');
    }
    // Never create a key here: a session whose key is gone was signed out, and
    // a new key could only produce signatures the server rejects forever.
    final keyPair = await _storage.loadDeviceKeyPair();
    if (keyPair == null) {
      throw const SessionEndedException('device_key_missing');
    }
    // Bounded, so a dropped response fails fast enough for one prompt retry to
    // land inside the server's 60 s lost-response grace (F7.2 review).
    final result = await _api
        .refresh(
          refreshToken: session.refreshToken,
          deviceId: session.deviceId,
          tenantId: session.tenantId,
          deviceKeyPair: keyPair,
        )
        .timeout(kRenewalTimeout);
    // Save only over the very session that was renewed: if the user signed out
    // or signed in again meanwhile, this late result must not resurrect the
    // old session over theirs (F7.2 review).
    final now = await _storage.readSession();
    if (now == null || now.refreshToken != session.refreshToken) {
      throw const SessionEndedException('superseded');
    }
    final updated = StoredSession(
      accessToken: result.accessToken,
      refreshToken: result.refreshToken,
      tenantId: session.tenantId,
      userId: session.userId,
      deviceId: session.deviceId,
      role: session.role,
      seqPrefix: session.seqPrefix,
    );
    await _storage.saveSession(updated);
    return updated;
  }

  /// Signs this device all the way out (clears the session and the device
  /// key — see [SecureStorage.clearAll]). A subsequent [currentSession] call
  /// returns `null`, so a later relaunch starts at Welcome rather than
  /// resuming.
  Future<void> signOut() => _storage.clearAll();

  /// Ends the session but keeps the device key and all other local data, so a
  /// fresh OTP sign-in continues as the same device (F7.3).
  Future<void> endSessionKeepingDevice() => _storage.clearSession();

  void dispose() => _api.close();
}
