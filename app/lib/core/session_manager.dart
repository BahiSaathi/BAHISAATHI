/// The signed-in session's lifecycle (F7.2, decision D-055): one place that
/// knows the current access token, renews it before or after it expires, and
/// decides when a session is truly over.
library;

import 'dart:async';
import 'dart:convert';

import 'api_client.dart';
import 'auth_repository.dart';

/// Renew a token this close to its expiry before using it.
const kRenewBeforeExpiry = Duration(seconds: 60);

/// Pause before the one retry of a renewal whose response was lost.
const kRenewalRetryDelay = Duration(seconds: 2);

/// Error codes from `POST /v1/auth/refresh` that mean the session cannot be
/// renewed by trying again: the token expired, was revoked or reused, the
/// device was revoked or is unknown, or the user is no longer active.
/// Anything else — no network, a server error, a device-signature failure
/// (often a wrong phone clock) — is temporary, and never signs anyone out.
const _sessionOverCodes = {'AUTH_INVALID', 'DEVICE_REVOKED', 'DEVICE_UNKNOWN', 'FORBIDDEN'};

/// The server's reason when a device was offline longer than the shop allows
/// (F7.3): a fresh OTP sign-in is required, but this is still the same phone.
const kOfflineLimitExceeded = 'offline_limit_exceeded';

class SessionManager implements AccessTokenSource {
  SessionManager({
    required AuthRepository authRepository,
    required this.onSessionEnded,
    DateTime Function()? clock,
  })  : _auth = authRepository,
        _clock = clock ?? DateTime.now;

  final AuthRepository _auth;
  final DateTime Function() _clock;

  /// Told once when the session ends for a server-side reason; the app goes
  /// back to sign-in. Storage has already been cleared.
  final void Function(String reason) onSessionEnded;

  String? _current;
  Future<String>? _inFlight;
  bool _ended = false;

  /// Bumped on every sign-in, sign-out and session end: a renewal that started
  /// under an older epoch must not touch the session that replaced it.
  int _epoch = 0;

  /// The token a fresh sign-in returned.
  void adopt(String accessToken) {
    _epoch++;
    _current = accessToken;
    _inFlight = null;
    _ended = false;
  }

  /// The PIN check minted a token with a fresh re-auth stamp (F7.4): use it
  /// for what follows. Not a new session, so the epoch stays; a renewal
  /// already in flight may replace it with an unstamped one, which only means
  /// the PIN is asked for again.
  @override
  void useReauthenticated(String accessToken) {
    if (!_ended) _current = accessToken;
  }

  /// Forget everything (a sign-out the user chose).
  void reset() {
    _epoch++;
    _current = null;
    _inFlight = null;
    _ended = false;
  }

  /// Cold start: renew the saved session. Throws [SessionEndedException] when
  /// there is none or the server refuses it (storage is then cleared); throws
  /// the transport/server error otherwise, leaving the saved session and the
  /// device key in place so the next attempt can succeed.
  Future<String> resume() async {
    final saved = await _auth.currentSession();
    if (saved == null) throw const SessionEndedException('no_session');
    _epoch++;
    _ended = false;
    _current = saved.accessToken;
    return _renewShared();
  }

  @override
  Future<String> currentToken(String fallback) async {
    final token = _current ?? fallback;
    if (!_expiresWithin(token, kRenewBeforeExpiry)) return token;
    try {
      return await renewAfterRejection(token);
    } on SessionEndedException {
      rethrow;
    } catch (_) {
      // Could not renew early (offline?): the token may still have up to a
      // minute left, so use it; the server is the judge.
      return token;
    }
  }

  @override
  Future<String> renewAfterRejection(String rejected) {
    if (_ended) return Future.error(const SessionEndedException('ended'));
    final current = _current;
    if (current != null && current != rejected) {
      // Someone else already renewed while this request was on its way.
      return Future.value(current);
    }
    return _renewShared();
  }

  /// Exactly one renewal in flight for every caller: two concurrent renewals
  /// with one refresh token would look like theft to the server.
  Future<String> _renewShared() => _inFlight ??= _renew().whenComplete(() => _inFlight = null);

  Future<String> _renew() async {
    final epoch = _epoch;
    try {
      final renewed = await _renewOnceRetrying(epoch);
      if (epoch != _epoch) throw const SessionEndedException('superseded');
      _current = renewed.accessToken;
      return renewed.accessToken;
    } on SessionEndedException catch (e) {
      if (epoch == _epoch && e.reason != 'superseded') await endSession(e.reason);
      rethrow;
    } on ApiException catch (e) {
      if (epoch == _epoch &&
          (e.statusCode == 401 || e.statusCode == 403) &&
          _sessionOverCodes.contains(e.code)) {
        await endSession(e.details['reason'] as String? ?? e.code);
        throw SessionEndedException(e.code);
      }
      rethrow;
    }
  }

  /// A renewal whose response is lost (dropped connection, timeout) is tried
  /// once more straight away — the server recognises a re-presented token
  /// for 60 s and reissues instead of treating it as theft (D-055). Refusals
  /// from the server are never retried.
  Future<dynamic> _renewOnceRetrying(int epoch) async {
    try {
      return await _auth.refreshSession();
    } on ApiException {
      rethrow;
    } on SessionEndedException {
      rethrow;
    } catch (_) {
      if (epoch != _epoch) rethrow;
      await Future<void>.delayed(kRenewalRetryDelay);
      if (epoch != _epoch) throw const SessionEndedException('superseded');
      return _auth.refreshSession();
    }
  }

  @override
  Future<void> endSession(String reason) async {
    if (_ended) return;
    _ended = true;
    _epoch++;
    _current = null;
    try {
      if (reason == kOfflineLimitExceeded) {
        // Not a security event about this phone: keep its device identity and
        // every local record; only the session goes (F7.3).
        await _auth.endSessionKeepingDevice();
      } else {
        await _auth.signOut();
      }
    } finally {
      // Even if clearing storage failed, the app must leave the signed-in UI.
      onSessionEnded(reason);
    }
  }

  /// Reads `exp` from the JWT payload. Not a security check (the server
  /// verifies every token) — only a hint for renewing early. An unreadable
  /// token is treated as not expiring: the server will say if it is.
  bool _expiresWithin(String token, Duration margin) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return false;
      final payload = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      final exp = (payload as Map<String, dynamic>)['exp'];
      if (exp is! int) return false;
      final expiry = DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
      return !_clock().toUtc().add(margin).isBefore(expiry);
    } catch (_) {
      return false;
    }
  }
}
