/// Fingerprint in place of the PIN check (D-065), on a person's own phone.
///
/// The phone's hardware Keystore holds a P-256 key that signs only right after a
/// fingerprint (Android's own BiometricPrompt, `MainActivity` → `FingerprintKey.kt`).
/// The server keeps its public half and checks a signature over a one-minute challenge.
/// Nothing about the finger leaves the phone, and the PIN always remains.
library;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

/// One key per app install: a PERSONAL phone has one person on it.
const kFingerprintAlias = 'bahisaathi_fingerprint';

/// A fingerprint step that did not produce a signature: CANCELLED (the person
/// chose the PIN), KEY_INVALIDATED (fingers changed on the phone), NO_KEY,
/// UNAVAILABLE or FAILED.
class FingerprintException implements Exception {
  const FingerprintException(this.code);
  final String code;

  @override
  String toString() => 'FingerprintException($code)';
}

abstract interface class FingerprintPort {
  /// Android 9+ with a strong fingerprint enrolled on the phone.
  Future<bool> available();

  Future<bool> hasKey(String alias);

  /// A new fingerprint-bound key; its public half (SubjectPublicKeyInfo DER), base64.
  Future<String> createKey(String alias);

  Future<void> deleteKey(String alias);

  /// Shows the fingerprint prompt; the signature of [message] (base64) on success.
  Future<String> sign(String alias, String message,
      {required String title, required String subtitle, required String cancel});
}

/// The real one: the `bahisaathi/fingerprint` channel on Android.
class ChannelFingerprint implements FingerprintPort {
  const ChannelFingerprint();
  static const _channel = MethodChannel('bahisaathi/fingerprint');

  @override
  Future<bool> available() async {
    if (kIsWeb) return false;
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> hasKey(String alias) async {
    if (kIsWeb) return false;
    try {
      return await _channel.invokeMethod<bool>('hasKey', {'alias': alias}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<String> createKey(String alias) async {
    try {
      final key = await _channel.invokeMethod<String>('createKey', {'alias': alias});
      if (key == null || key.isEmpty) throw const FingerprintException('FAILED');
      return key;
    } on PlatformException catch (e) {
      throw FingerprintException(e.code);
    } on MissingPluginException {
      throw const FingerprintException('UNAVAILABLE');
    }
  }

  @override
  Future<void> deleteKey(String alias) async {
    try {
      await _channel.invokeMethod<bool>('deleteKey', {'alias': alias});
    } on MissingPluginException {
      // Not on Android: nothing to delete.
    } on PlatformException {
      // Best effort: the server side is what turns it off.
    }
  }

  @override
  Future<String> sign(String alias, String message,
      {required String title, required String subtitle, required String cancel}) async {
    try {
      final signature = await _channel.invokeMethod<String>('sign', {
        'alias': alias,
        'message': message,
        'title': title,
        'subtitle': subtitle,
        'cancel': cancel,
      });
      if (signature == null || signature.isEmpty) throw const FingerprintException('FAILED');
      return signature;
    } on PlatformException catch (e) {
      throw FingerprintException(e.code);
    } on MissingPluginException {
      throw const FingerprintException('UNAVAILABLE');
    }
  }
}

/// The phone's fingerprint, replaceable in tests only (rule 10).
FingerprintPort fingerprintPort = const ChannelFingerprint();

@visibleForTesting
void useFingerprintForTests(FingerprintPort port) => fingerprintPort = port;
