// The voice ticket request is signed by the device key (the server refuses
// it otherwise), and the stream address and its bearer header are built from
// the client's own origin.

import 'dart:convert';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/ledger_repository.dart';
import 'package:bahisaathi/core/secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../fakes/fake_key_value_store.dart';

void main() {
  test('POST /v1/voice/ticket is signed and parsed; the stream URL is ws://', () async {
    late http.Request seen;
    final mock = MockClient((request) async {
      seen = request;
      return http.Response(
        jsonEncode({
          'ticket': 'abc.def.ghi',
          'expires_in_s': 60,
          'max_utterance_ms': 60000,
          'sample_rate_hz': 16000,
          'encoding': 'pcm_s16le',
          'stream_path': '/v1/voice/stream',
        }),
        200,
        headers: const {'content-type': 'application/json'},
      );
    });
    final ledger = LedgerRepository(
      apiClient: BahiApiClient(client: mock, baseUrl: 'http://10.0.2.2:8000'),
      secureStorage: SecureStorage(store: FakeKeyValueStore()),
    );

    final ticket = await ledger.requestVoiceTicket('tok', languageCode: 'en-IN');
    expect(seen.method, 'POST');
    expect(seen.url.path, '/v1/voice/ticket');
    expect(jsonDecode(seen.body), {'language_code': 'en-IN'});
    for (final name in ['X-Device-Assertion', 'X-Device-Timestamp', 'X-Device-Nonce']) {
      expect(seen.headers[name], isNotEmpty, reason: name);
    }
    expect(ticket.maxUtteranceMs, 60000);

    final (uri, headers) = await ledger.voiceStreamTarget('tok', ticket);
    expect(uri.toString(), 'ws://10.0.2.2:8000/v1/voice/stream');
    expect(uri.query, isEmpty, reason: 'the ticket must never be in the URL');
    expect(headers, {'Authorization': 'Bearer tok', 'X-Voice-Ticket': 'abc.def.ghi'});
  });

  test('an https origin streams over wss', () {
    final client = BahiApiClient(baseUrl: 'https://api.example.test');
    final uri = client.voiceStreamUri(const VoiceTicket(
      ticket: 't',
      expiresInS: 60,
      maxUtteranceMs: 60000,
      sampleRateHz: 16000,
      streamPath: '/v1/voice/stream',
    ));
    expect(uri.scheme, 'wss');
    expect(uri.host, 'api.example.test');
    client.close();
  });
}
