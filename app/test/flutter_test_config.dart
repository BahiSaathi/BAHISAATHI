// Shared setup for every test file (picked up by `flutter test` automatically).
//
// `flutter test` has no Android underneath, and a platform-channel call that
// nobody answers never completes there. The fingerprint check (D-065) asks the
// phone on every PIN check, so without this every PIN test would wait forever.
// The answer given is the honest one for a test machine: no fingerprint here.
// Tests about the fingerprint replace the whole port with their own fake
// (`useFingerprintForTests`), so they never reach this channel.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('bahisaathi/fingerprint'),
    (call) async => switch (call.method) {
      'available' || 'hasKey' => false,
      _ => throw PlatformException(code: 'UNAVAILABLE'),
    },
  );
  await testMain();
}
