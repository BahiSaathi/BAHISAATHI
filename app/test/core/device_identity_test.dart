// Self-contained regression tests for device_identity.dart — these run
// under plain `flutter test`, with no Python backend needed.
//
// The authoritative check that this scheme actually interoperates with the
// server lives outside this file, because Dart code alone cannot prove it:
// run `dart run tool/crypto_interop_check.dart` from this package and feed
// its output to `backend/scripts/verify_interop_check.py`. That has been
// run and passed five times while this was written, each with a fresh key
// and nonce — see the implementation report. These tests exist to catch a
// regression before that manual step is ever re-run.

import 'dart:convert';
import 'dart:typed_data';

import 'package:bahisaathi/core/device_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

void main() {
  group('generateDeviceKeyPair', () {
    test('exports a 91-byte P-256 SubjectPublicKeyInfo DER key', () {
      final keyPair = generateDeviceKeyPair();
      final der = base64Decode(keyPair.publicKeyDerBase64());

      // 91 bytes is the fixed size of an uncompressed P-256 SPKI key: this
      // is a cheap, strong sanity check that no OID or point byte went
      // missing or doubled.
      expect(der.length, 91);
      // SEQUENCE tag.
      expect(der[0], 0x30);
    });

    test('two keys are never the same', () {
      final a = generateDeviceKeyPair();
      final b = generateDeviceKeyPair();
      expect(a.publicKeyDerBase64(), isNot(b.publicKeyDerBase64()));
    });
  });

  group('private scalar round-trip', () {
    test('restoring from the saved scalar reproduces the same public key',
        () {
      final original = generateDeviceKeyPair();
      final restored =
          DeviceKeyPair.fromPrivateScalarHex(original.privateScalarHex());

      expect(restored.publicKeyDerBase64(), original.publicKeyDerBase64());
    });
  });

  group('signRequest', () {
    test('produces a DER ECDSA-Sig-Value that pointycastle itself accepts '
        'over the exact prehashed digest', () {
      final keyPair = generateDeviceKeyPair();
      final body = Uint8List.fromList(utf8.encode('{"pin":"1234"}'));

      final headers = keyPair.signRequest(
        method: 'POST',
        path: '/v1/auth/pin/set',
        body: body,
      );

      expect(headers['X-Device-Timestamp'], isNotNull);
      expect(headers['X-Device-Nonce'], hasLength(32)); // 16 bytes, hex
      final signatureDer = base64Decode(headers['X-Device-Assertion']!);
      // SEQUENCE { INTEGER, INTEGER } starts with a SEQUENCE tag.
      expect(signatureDer[0], 0x30);

      // Recompute the same digest this call must have signed, and ask
      // pointycastle's own verifier whether the signature matches it —
      // independent proof that signRequest() hashed the payload exactly
      // once, not zero or twice.
      final digest = assertionDigest(
        method: 'POST',
        path: '/v1/auth/pin/set',
        body: body,
        timestamp: int.parse(headers['X-Device-Timestamp']!),
        nonce: headers['X-Device-Nonce']!,
      );

      final r = _readDerInteger(signatureDer, 0);
      final s = _readDerInteger(signatureDer, r.nextOffset);
      final verifier = ECDSASigner(null)
        ..init(false, PublicKeyParameter(_publicKeyOf(keyPair)));
      final verified = verifier.verifySignature(
        digest,
        ECSignature(r.value, s.value),
      );
      expect(verified, isTrue);
    });

    test('two signatures over the same request never reuse a nonce', () {
      final keyPair = generateDeviceKeyPair();
      final body = Uint8List.fromList(utf8.encode('{}'));
      final first = keyPair.signRequest(method: 'POST', path: '/v1/x', body: body);
      final second = keyPair.signRequest(method: 'POST', path: '/v1/x', body: body);
      expect(first['X-Device-Nonce'], isNot(second['X-Device-Nonce']));
    });
  });
}

/// Pulls the public key back out of a [DeviceKeyPair] via its own DER
/// export, so this test never reaches into the class's private fields —
/// it only uses the same public surface the rest of the app does.
ECPublicKey _publicKeyOf(DeviceKeyPair keyPair) {
  final der = base64Decode(keyPair.publicKeyDerBase64());
  // SubjectPublicKeyInfo's BIT STRING (the point) is the trailing 65 bytes
  // of this fixed-shape 91-byte structure: tag(1) + unused-bits(1) + 0x04 +
  // X(32) + Y(32).
  final point = der.sublist(der.length - 65);
  final domainParams = ECDomainParameters('prime256v1');
  final q = domainParams.curve.decodePoint(point)!;
  return ECPublicKey(q, domainParams);
}

class _DerInt {
  _DerInt(this.value, this.nextOffset);
  final BigInt value;
  final int nextOffset;
}

/// Reads one DER INTEGER starting at [offset] inside a
/// `SEQUENCE { INTEGER, INTEGER }`, skipping the 2-byte SEQUENCE header the
/// first call is given.
_DerInt _readDerInteger(Uint8List der, int offset) {
  var pos = offset;
  if (der[pos] == 0x30) {
    pos += 2; // sequence tag + one-byte length (ECDSA sigs never exceed 127)
  }
  assert(der[pos] == 0x02); // INTEGER tag
  final length = der[pos + 1];
  final bytes = der.sublist(pos + 2, pos + 2 + length);
  var value = BigInt.zero;
  for (final b in bytes) {
    value = (value << 8) | BigInt.from(b);
  }
  return _DerInt(value, pos + 2 + length);
}
