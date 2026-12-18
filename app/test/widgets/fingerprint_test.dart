// D-065: fingerprint in place of the PIN check, on a person's own phone.
// The phone's fingerprint (a Keystore key behind BiometricPrompt) is replaced
// here by a fake (CLAUDE.md rule 10: doubles only in tests); the server by a
// MockClient. What must hold:
// - when the server asks for a fresh check, the fingerprint answers it and the
//   action runs exactly once more — no PIN dialog;
// - cancelled, refused or not on: the PIN dialog, as before;
// - turning it on asks the PIN (never the fingerprint being set up), and a
//   shared counter phone never shows the switch.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/fingerprint.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:bahisaathi/widgets/fingerprint_setting.dart';
import 'package:bahisaathi/widgets/pin_check.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../fakes/fake_key_value_store.dart';

http.Response _json(Object body, int status) =>
    http.Response(jsonEncode(body), status, headers: const {'content-type': 'application/json'});

http.Response _error(String code, int status, [Map<String, Object?> details = const {}]) => _json({
      'error': {'code': code, 'message_en': code, 'message_hi': code, 'details': details},
    }, status);

class _Tokens implements AccessTokenSource {
  String current = 'plain-token';

  @override
  Future<String> currentToken(String fallback) async => current;

  @override
  Future<String> renewAfterRejection(String rejected) async => current;

  @override
  Future<void> endSession(String reason) async {}

  @override
  void useReauthenticated(String accessToken) => current = accessToken;
}

class _FakeFingerprint implements FingerprintPort {
  bool isAvailable = true;
  String? signError;
  final keys = <String>{};
  final signed = <String>[];
  var created = 0;
  var deleted = 0;

  @override
  Future<bool> available() async => isAvailable;

  @override
  Future<bool> hasKey(String alias) async => keys.contains(alias);

  @override
  Future<String> createKey(String alias) async {
    created++;
    keys.add(alias);
    return 'PUBLIC-KEY-$created';
  }

  @override
  Future<void> deleteKey(String alias) async {
    deleted++;
    keys.remove(alias);
  }

  @override
  Future<String> sign(String alias, String message,
      {required String title, required String subtitle, required String cancel}) async {
    if (signError != null) throw FingerprintException(signError!);
    signed.add(message);
    return 'SIG($message)';
  }
}

/// The server side of a fresh check: a PIN or a fingerprint-signed challenge.
class _Server {
  _Server({this.allowed = true, this.enabled = true, this.bioRefusal});

  final bool allowed;
  bool enabled;
  final String? bioRefusal;
  final tokens = _Tokens();
  final requests = <String>[];
  final enrolledKeys = <String>[];
  var revokes = 0;

  late final MockClient client = MockClient((r) async {
    requests.add('${r.method} ${r.url.path}');
    final auth = r.headers['Authorization'] ?? '';
    switch ((r.method, r.url.path)) {
      case ('GET', '/v1/auth/biometric'):
        return _json({'allowed': allowed, 'enabled': enabled, 'key_id': enabled ? 'k1' : null}, 200);
      case ('POST', '/v1/auth/biometric/challenge'):
        return enabled
            ? _json({'challenge': 'CHALLENGE-1', 'expires_in_s': 60}, 200)
            : _error('BIOMETRIC_INVALID', 400, {'reason': 'not_enabled'});
      case ('POST', '/v1/auth/biometric/verify'):
        if (bioRefusal != null) return _error('BIOMETRIC_INVALID', 400, {'reason': bioRefusal});
        final body = jsonDecode(r.body) as Map;
        return body['signature_b64'] == 'SIG(${body['challenge']})'
            ? _json({'ok': true, 'access_token': 'bio-token', 'expires_in_s': 900}, 200)
            : _error('BIOMETRIC_INVALID', 400, {'reason': 'signature'});
      case ('POST', '/v1/auth/pin/verify'):
        return (jsonDecode(r.body) as Map)['pin'] == '4321'
            ? _json({'ok': true, 'access_token': 'pin-token', 'expires_in_s': 900}, 200)
            : _error('PIN_INVALID', 400);
      case ('POST', '/v1/auth/biometric/enroll'):
        if (auth != 'Bearer pin-token') return _error('REAUTH_REQUIRED', 403, {'window_s': 300});
        enrolledKeys.add((jsonDecode(r.body) as Map)['public_key_b64'] as String);
        enabled = true;
        return _json({'key_id': 'k2'}, 201);
      case ('POST', '/v1/auth/biometric/disable'):
        enabled = false;
        return http.Response('', 204);
      case ('POST', '/v1/auth/devices/d2/revoke'):
        revokes++;
        return auth == 'Bearer bio-token' || auth == 'Bearer pin-token'
            ? http.Response('', 204)
            : _error('REAUTH_REQUIRED', 403, {'window_s': 300});
    }
    return _error('NOT_FOUND', 404);
  });

  LedgerRepository repo() => LedgerRepository(
        apiClient: BahiApiClient(client: client),
        secureStorage: SecureStorage(store: FakeKeyValueStore()),
      )..tokenSource = tokens;
}

/// A screen with one owner action behind the fresh check (removing a phone).
Future<List<bool?>> _pumpAction(WidgetTester tester, _Server server) async {
  final results = <bool?>[];
  final repo = server.repo();
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => TextButton(
        onPressed: () async => results.add(await runWithPin<bool>(
          context,
          ledgerRepository: repo,
          accessToken: 'plain-token',
          action: () async {
            await repo.revokeDevice(accessToken: 'plain-token', deviceId: 'd2');
            return true;
          },
        )),
        child: const Text('Phone hatayein'),
      ),
    ),
  ));
  return results;
}

void main() {
  late _FakeFingerprint fp;
  setUp(() {
    fp = _FakeFingerprint()..keys.add(kFingerprintAlias);
    useFingerprintForTests(fp);
  });
  tearDown(() => useFingerprintForTests(const ChannelFingerprint()));

  testWidgets('a fingerprint answers the fresh check: no PIN, one retry', (tester) async {
    final server = _Server();
    final results = await _pumpAction(tester, server);
    await tester.tap(find.text('Phone hatayein'));
    await tester.pumpAndSettle();

    expect(find.text('PIN daalein'), findsNothing, reason: 'the fingerprint stood in for it');
    expect(fp.signed, ['CHALLENGE-1'], reason: "the server's own challenge is what is signed");
    expect(server.revokes, 2, reason: 'refused once, then retried exactly once');
    expect(server.tokens.current, 'bio-token');
    expect(results, [true]);
    expect(server.requests, isNot(contains('POST /v1/auth/pin/verify')));
  });

  for (final (label, setUpCase) in <(String, void Function(_Server, _FakeFingerprint))>[
    ('the person chose the PIN', (_, f) => f.signError = 'CANCELLED'),
    ('fingers changed on the phone', (_, f) => f.signError = 'KEY_INVALIDATED'),
    ('no fingerprint on this phone', (_, f) => f.isAvailable = false),
    ('fingerprint is not on for this phone', (_, f) => f.keys.clear()),
  ]) {
    testWidgets('PIN instead when $label', (tester) async {
      final server = _Server();
      setUpCase(server, fp);
      final results = await _pumpAction(tester, server);
      await tester.tap(find.text('Phone hatayein'));
      await tester.pumpAndSettle();

      expect(find.text('PIN daalein'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();
      expect(server.revokes, 2);
      expect(server.tokens.current, 'pin-token');
      expect(results, [true]);
    });
  }

  testWidgets('refused by the server (turned off elsewhere): this phone is tidied, PIN asked',
      (tester) async {
    final server = _Server(enabled: false);
    await _pumpAction(tester, server);
    await tester.tap(find.text('Phone hatayein'));
    await tester.pumpAndSettle();
    expect(fp.deleted, 1, reason: 'a key the server no longer knows is removed');
    expect(find.text('PIN daalein'), findsOneWidget);
  });

  testWidgets('a refused signature never runs the action without the PIN', (tester) async {
    final server = _Server(bioRefusal: 'signature');
    final results = await _pumpAction(tester, server);
    await tester.tap(find.text('Phone hatayein'));
    await tester.pumpAndSettle();
    expect(find.text('PIN daalein'), findsOneWidget);
    await tester.tap(find.text('Rehne dein'));
    await tester.pumpAndSettle();
    expect(server.revokes, 1, reason: 'only the first, refused, attempt');
    expect(results, [null]);
  });

  group('More → "Fingerprint se PIN"', () {
    Future<void> pumpTile(WidgetTester tester, _Server server) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: FingerprintSettingTile(ledgerRepository: server.repo(), accessToken: 'plain-token'),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('a shared counter phone never shows it', (tester) async {
      await pumpTile(tester, _Server(allowed: false, enabled: false));
      expect(find.text('Fingerprint se PIN'), findsNothing);
    });

    testWidgets('a phone without a fingerprint never shows it', (tester) async {
      fp.isAvailable = false;
      await pumpTile(tester, _Server());
      expect(find.text('Fingerprint se PIN'), findsNothing);
    });

    testWidgets('turning it on asks the PIN — never the fingerprint being set up', (tester) async {
      fp.keys.clear();
      final server = _Server(enabled: false);
      await pumpTile(tester, server);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);

      await tester.tap(find.text('Fingerprint se PIN'));
      await tester.pumpAndSettle();
      expect(find.text('PIN daalein'), findsOneWidget);
      expect(fp.signed, isEmpty, reason: 'the new key is not on the server yet');
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '4321');
      await tester.tap(find.text('Aage badhein'));
      await tester.pumpAndSettle();

      expect(server.enrolledKeys, ['PUBLIC-KEY-1'], reason: 'only the public half is sent');
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue);
      expect(find.textContaining('Fingerprint chalu'), findsOneWidget);
    });

    testWidgets('cancelling the PIN leaves it off and removes the unused key', (tester) async {
      fp.keys.clear();
      final server = _Server(enabled: false);
      await pumpTile(tester, server);
      await tester.tap(find.text('Fingerprint se PIN'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rehne dein'));
      await tester.pumpAndSettle();
      expect(server.enrolledKeys, isEmpty);
      expect(fp.keys, isEmpty);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
    });

    testWidgets('turning it off tells the server and removes the key', (tester) async {
      final server = _Server();
      await pumpTile(tester, server);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue);
      await tester.tap(find.text('Fingerprint se PIN'));
      await tester.pumpAndSettle();
      expect(server.requests, contains('POST /v1/auth/biometric/disable'));
      expect(fp.keys, isEmpty);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
    });
  });
}
