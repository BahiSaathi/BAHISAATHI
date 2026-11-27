/// A thin client for the BahiSaathi backend.
///
/// Every shape here is copied directly from
/// `backend/src/bahisaathi/api/schemas.py` and
/// `backend/src/bahisaathi/api/routes_auth.py` / `routes_shop.py` — field
/// names, optionality and the error envelope all match what the server
/// actually sends, not a guess at a REST convention.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

/// Where the backend is reached. `make run` serves on :8000; this app is
/// being developed and tested against the Windows desktop target, where
/// `127.0.0.1` reaches the same machine's backend directly. A real phone on
/// a real network will need this to be the dev machine's LAN address or a
/// deployed URL — that is a packaging-time decision, not made here.
const String kApiBaseUrl = 'http://127.0.0.1:8000';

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
  /// shop/settings data exists today; `customers`/`products`/etc. come back
  /// as empty arrays until the ledger migration lands (Milestone 3), which
  /// is a true statement about the server, not something to paper over.
  Future<Map<String, dynamic>> bootstrap(String accessToken) async {
    final response = await _client.get(
      _uri('/v1/bootstrap'),
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    return _decodeOrThrow(response);
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> payload, {
    int expectedStatus = 200,
  }) async {
    final response = await _client.post(
      _uri(path),
      headers: const {'Content-Type': 'application/json'},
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
