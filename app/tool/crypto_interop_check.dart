// Prints a Dart-generated device key, a signed request, and everything
// needed to verify it, as JSON on stdout.
//
// Not a test on its own -- it has nothing in Dart to compare against. The
// point is to feed this output to the REAL backend code
// (`backend/src/bahisaathi/core/security.py`) and see whether it verifies,
// which is the only trustworthy way to confirm this client's signing scheme
// actually interoperates with the server's. See
// `backend/scripts/verify_interop_check.py`, which consumes this.
//
// Run with: dart run tool/crypto_interop_check.dart
import 'dart:convert';
import 'dart:typed_data';

import 'package:bahisaathi/core/device_identity.dart';

void main() {
  final keyPair = generateDeviceKeyPair();

  const method = 'POST';
  const path = '/v1/auth/pin/set';
  final bodyBytes = Uint8List.fromList(utf8.encode('{"pin":"1234"}'));

  final headers = keyPair.signRequest(method: method, path: path, body: bodyBytes);

  final out = {
    'public_key_der_b64': keyPair.publicKeyDerBase64(),
    'method': method,
    'path': path,
    'body_b64': base64Encode(bodyBytes),
    'timestamp': int.parse(headers['X-Device-Timestamp']!),
    'nonce': headers['X-Device-Nonce'],
    'signature_b64': headers['X-Device-Assertion'],
  };

  // ignore: avoid_print
  print(jsonEncode(out));
}
