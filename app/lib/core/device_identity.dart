/// Device key generation and request signing.
///
/// Mirrors `backend/src/bahisaathi/core/security.py` exactly, byte for byte:
///
/// - P-256 (`prime256v1` / `secp256r1`), because Android Keystore has
///   supported it since API 23, while Ed25519 only arrived in API 33
///   (`docs/ARCHITECTURE.md`'s device-binding notes).
/// - The public key crosses the wire as base64 of DER-encoded X.509
///   SubjectPublicKeyInfo (RFC 5480) — exactly what the server's
///   `serialization.load_der_public_key` parses.
/// - A request is signed by: building the same bytes
///   `assertion_payload()` builds server-side (method, path, a hex SHA-256
///   of the body, timestamp and nonce joined with `\n`), hashing *that*
///   with SHA-256 once, and ECDSA-signing the resulting 32-byte digest
///   directly, with no further hashing. The server verifies with
///   `ec.ECDSA(Prehashed(hashes.SHA256()))`, which means exactly this and
///   not "sign the payload and let the library hash it again" — getting
///   that distinction wrong produces a signature that looks plausible and
///   never verifies.
///
/// Verified against the real pointycastle 4.0.0 and asn1lib 1.6.9 sources in
/// the pub cache while writing this, not from memory: `ECDSASigner(null)`
/// skips internal hashing (`_hashMessageIfNeeded` returns the message
/// unchanged when no digest is supplied), `ASN1BitString` prepends the
/// unused-bits byte for you, and `ASN1Integer`/`encodeBigInt` produce
/// standard minimal-length DER — all three are exactly what this needs and
/// none of them do it the way a first guess might assume.
///
/// **Security gap, flagged rather than hidden:** the private key here lives
/// in Dart heap memory, exported into `flutter_secure_storage`. The
/// project's own device-binding design calls for a hardware-backed,
/// non-extractable key in the Android Keystore, which needs native Kotlin
/// code behind a platform channel — a separate, larger piece of work. This
/// makes sign-in genuinely work end-to-end today; it is not yet the
/// security posture a pilot should ship with.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:pointycastle/export.dart';

/// `id-ecPublicKey`, RFC 5480.
const _oidEcPublicKey = '1.2.840.10045.2.1';

/// The P-256 / prime256v1 / secp256r1 curve OID, RFC 5480.
const _oidPrime256v1 = '1.2.840.10045.3.1.7';

/// A P-256 keypair, plus the operations the auth flow needs from it.
class DeviceKeyPair {
  DeviceKeyPair._(this._public, this._private);

  final ECPublicKey _public;
  final ECPrivateKey _private;

  /// DER-encoded SubjectPublicKeyInfo for the public half, base64-encoded —
  /// exactly the shape `OtpVerifyIn.device_public_key_b64` expects.
  String publicKeyDerBase64() => base64Encode(_publicKeyDer());

  /// The private scalar `d`, as hex. The curve is always P-256 here, so this
  /// one number is everything [fromPrivateScalarHex] needs to reconstruct
  /// the same keypair — nothing else about the key is worth persisting.
  ///
  /// Where this is actually kept is the caller's decision, not this class's:
  /// see `lib/core/secure_storage.dart`. This method only serialises; it
  /// does not write anywhere.
  String privateScalarHex() => _private.d!.toRadixString(16);

  /// Rebuild the same keypair from a scalar saved by [privateScalarHex].
  factory DeviceKeyPair.fromPrivateScalarHex(String hex) {
    final domainParams = ECDomainParameters('prime256v1');
    final d = BigInt.parse(hex, radix: 16);
    final q = domainParams.G * d;
    return DeviceKeyPair._(
      ECPublicKey(q, domainParams),
      ECPrivateKey(d, domainParams),
    );
  }

  Uint8List _publicKeyDer() {
    // RFC 5480 SubjectPublicKeyInfo:
    //   SEQUENCE {
    //     SEQUENCE { OID id-ecPublicKey, OID prime256v1 },
    //     BIT STRING  -- the uncompressed point: 0x04 || X || Y
    //   }
    final algorithm = ASN1Sequence()
      ..add(ASN1ObjectIdentifier.fromComponentString(_oidEcPublicKey))
      ..add(ASN1ObjectIdentifier.fromComponentString(_oidPrime256v1));
    final point = _public.Q!.getEncoded(false);
    final spki = ASN1Sequence()
      ..add(algorithm)
      ..add(ASN1BitString(point));
    return spki.encodedBytes;
  }

  /// Sign one request and return the three headers
  /// `verify_request_assertion` (`backend/src/bahisaathi/api/deps.py`) reads:
  /// `X-Device-Assertion`, `X-Device-Timestamp`, `X-Device-Nonce`.
  ///
  /// `path` must be `request.url.path` with no query string, and `body` must
  /// be the exact bytes sent on the wire — the server hashes the body it
  /// actually received, so signing anything else fails verification.
  Map<String, String> signRequest({
    required String method,
    required String path,
    required Uint8List body,
  }) {
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final nonce = _randomNonceHex();
    final digest = assertionDigest(
      method: method,
      path: path,
      body: body,
      timestamp: timestamp,
      nonce: nonce,
    );
    return {
      'X-Device-Assertion': base64Encode(_signDigest(digest)),
      'X-Device-Timestamp': timestamp.toString(),
      'X-Device-Nonce': nonce,
    };
  }

  Uint8List _signDigest(Uint8List digest) {
    // `null` digest: do not hash `digest` again, sign exactly these bytes.
    final signer = ECDSASigner(null)
      ..init(
        true,
        ParametersWithRandom(PrivateKeyParameter(_private), secureRandom()),
      );
    final sig = signer.generateSignature(digest) as ECSignature;
    // ECDSA-Sig-Value, the plain SEQUENCE { r INTEGER, s INTEGER } the
    // server's `cryptography` library expects — no outer wrapping.
    final der = ASN1Sequence()
      ..add(ASN1Integer(sig.r))
      ..add(ASN1Integer(sig.s));
    return der.encodedBytes;
  }
}

/// Generate a new P-256 device keypair.
DeviceKeyPair generateDeviceKeyPair() {
  final generator = ECKeyGenerator()
    ..init(
      ParametersWithRandom(
        ECKeyGeneratorParameters(ECDomainParameters('prime256v1')),
        secureRandom(),
      ),
    );
  final pair = generator.generateKeyPair();
  return DeviceKeyPair._(pair.publicKey, pair.privateKey);
}

/// The exact bytes `assertion_payload()` builds server-side, hashed once
/// more with SHA-256 — the 32-byte digest that gets signed directly.
/// Exposed (not private) so the cross-language interop check can call it.
Uint8List assertionDigest({
  required String method,
  required String path,
  required Uint8List body,
  required int timestamp,
  required String nonce,
}) {
  final bodyDigestHex = hexSha256(body);
  final payload = [
    method.toUpperCase(),
    path,
    bodyDigestHex,
    timestamp.toString(),
    nonce,
  ].join('\n');
  return SHA256Digest().process(Uint8List.fromList(utf8.encode(payload)));
}

/// Lowercase hex SHA-256, matching Python's `hashlib.sha256(...).hexdigest()`.
String hexSha256(Uint8List data) {
  final digest = SHA256Digest().process(data);
  return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

String _randomNonceHex() {
  final bytes = Uint8List(16);
  final rng = Random.secure();
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// A pointycastle `SecureRandom`, seeded from the platform's own secure
/// random source (`dart:math`'s `Random.secure()`, backed by the OS CSPRNG —
/// no extra package needed for this part).
SecureRandom secureRandom() {
  final seed = Uint8List(32);
  final rng = Random.secure();
  for (var i = 0; i < seed.length; i++) {
    seed[i] = rng.nextInt(256);
  }
  return FortunaRandom()..seed(KeyParameter(seed));
}
