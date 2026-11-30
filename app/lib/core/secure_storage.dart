/// Where the sign-in session and the device's private key live on the
/// phone.
///
/// `flutter_secure_storage` on Android is backed by the Android Keystore
/// (EncryptedSharedPreferences); this does not make the *private key itself*
/// hardware-bound — see the security note in `device_identity.dart` — but it
/// does mean the access token, refresh token and the private key's exported
/// scalar are encrypted at rest, not sitting in plain shared preferences.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'device_identity.dart';

/// The minimal key-value operations [SecureStorage] needs. `FlutterSecureStorage`
/// talks to a platform channel, which does not exist under `flutter test`
/// with no device attached — so tests inject an in-memory fake against this
/// interface instead of touching the platform at all. This is a test
/// double confined to tests (CLAUDE.md rule 10), not a stand-in used by the
/// app itself.
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
  Future<void> deleteAll();
}

class _FlutterSecureKeyValueStore implements KeyValueStore {
  const _FlutterSecureKeyValueStore(this._storage);
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);

  @override
  Future<void> deleteAll() => _storage.deleteAll();
}

class StoredSession {
  const StoredSession({
    required this.accessToken,
    required this.refreshToken,
    required this.tenantId,
    required this.userId,
    required this.deviceId,
    required this.role,
    required this.seqPrefix,
  });

  final String accessToken;
  final String refreshToken;
  final String tenantId;
  final String userId;
  final String deviceId;
  final String role;
  final String seqPrefix;
}

class SecureStorage {
  SecureStorage({KeyValueStore? store})
    : _store =
          store ?? const _FlutterSecureKeyValueStore(FlutterSecureStorage());

  final KeyValueStore _store;

  static const _kPrivateScalar = 'bahi.device_private_scalar_hex';
  static const _kAccessToken = 'bahi.access_token';
  static const _kRefreshToken = 'bahi.refresh_token';
  static const _kTenantId = 'bahi.tenant_id';
  static const _kUserId = 'bahi.user_id';
  static const _kDeviceId = 'bahi.device_id';
  static const _kRole = 'bahi.role';
  static const _kSeqPrefix = 'bahi.seq_prefix';
  static const _pendingMoneyPrefix = 'bahi.pending_money.';

  Future<String?> readPendingMoneyWrite(String kind) =>
      _store.read('$_pendingMoneyPrefix$kind');

  Future<void> savePendingMoneyWrite(String kind, String json) =>
      _store.write('$_pendingMoneyPrefix$kind', json);

  Future<void> clearPendingMoneyWrite(String kind) =>
      _store.delete('$_pendingMoneyPrefix$kind');

  /// The device's private key scalar, generated once per install and reused
  /// on every later sign-in. `null` means this install has never generated
  /// one yet.
  Future<String?> readDevicePrivateScalar() => _store.read(_kPrivateScalar);

  Future<void> saveDevicePrivateScalar(String hex) =>
      _store.write(_kPrivateScalar, hex);

  /// This device's keypair: loaded from the saved scalar if one exists,
  /// otherwise generated once and persisted before being returned. Shared
  /// here — rather than duplicated in `AuthRepository` (which needs it at
  /// sign-in) and `LedgerRepository` (which needs the same key to sign
  /// money-writing requests) — because "generate a new device key" is a
  /// one-time, irreversible event that must happen in exactly one place, not
  /// wherever a caller happens to be first.
  Future<DeviceKeyPair> loadOrCreateDeviceKeyPair() async {
    final saved = await readDevicePrivateScalar();
    if (saved != null) {
      return DeviceKeyPair.fromPrivateScalarHex(saved);
    }
    final generated = generateDeviceKeyPair();
    await saveDevicePrivateScalar(generated.privateScalarHex());
    return generated;
  }

  /// This device's keypair if one exists — never creates one. A renewal uses
  /// this: a session with no key can only have been signed out (F7.2 review).
  Future<DeviceKeyPair?> loadDeviceKeyPair() async {
    final saved = await readDevicePrivateScalar();
    return saved == null ? null : DeviceKeyPair.fromPrivateScalarHex(saved);
  }

  Future<void> saveSession(StoredSession session) async {
    await _store.write(_kAccessToken, session.accessToken);
    await _store.write(_kRefreshToken, session.refreshToken);
    await _store.write(_kTenantId, session.tenantId);
    await _store.write(_kUserId, session.userId);
    await _store.write(_kDeviceId, session.deviceId);
    await _store.write(_kRole, session.role);
    await _store.write(_kSeqPrefix, session.seqPrefix);
  }

  /// `null` if there is no complete saved session — a partial write (should
  /// not happen, but storage is fallible) is treated the same as none.
  Future<StoredSession?> readSession() async {
    final accessToken = await _store.read(_kAccessToken);
    final refreshToken = await _store.read(_kRefreshToken);
    final tenantId = await _store.read(_kTenantId);
    final userId = await _store.read(_kUserId);
    final deviceId = await _store.read(_kDeviceId);
    final role = await _store.read(_kRole);
    final seqPrefix = await _store.read(_kSeqPrefix);

    if (accessToken == null ||
        refreshToken == null ||
        tenantId == null ||
        userId == null ||
        deviceId == null ||
        role == null ||
        seqPrefix == null) {
      return null;
    }
    return StoredSession(
      accessToken: accessToken,
      refreshToken: refreshToken,
      tenantId: tenantId,
      userId: userId,
      deviceId: deviceId,
      role: role,
      seqPrefix: seqPrefix,
    );
  }

  /// Signs this device all the way out: clears the session AND the device
  /// key. After this, the next sign-in registers as a new device.
  Future<void> clearAll() => _store.deleteAll();

  /// Ends only the session: the device key and everything else stored on the
  /// phone stay. Used when the server requires a fresh OTP sign-in (offline
  /// limit, F7.3): the same phone signs back in as the same device.
  Future<void> clearSession() async {
    for (final key in const [
      _kAccessToken,
      _kRefreshToken,
      _kTenantId,
      _kUserId,
      _kDeviceId,
      _kRole,
      _kSeqPrefix,
    ]) {
      await _store.delete(key);
    }
  }
}
