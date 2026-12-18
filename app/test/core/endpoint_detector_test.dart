import 'dart:typed_data';

import 'package:bahisaathi/core/voice/endpoint_detector.dart';
import 'package:flutter_test/flutter_test.dart';

/// 100 ms of PCM16 whose RMS is exactly [amplitude] (a square wave).
Uint8List frame(int amplitude) {
  final data = ByteData(3200);
  for (var i = 0; i < 1600; i++) {
    data.setInt16(i * 2, i.isEven ? amplitude : -amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

List<EndpointEvent> feed(EndpointDetector d, List<int> amplitudes) =>
    [for (final a in amplitudes) ...d.add(frame(a))];

void main() {
  test('frameRms of a square wave is its amplitude', () {
    expect(frameRms(ByteData.sublistView(frame(1000))), closeTo(1000, 0.001));
    expect(frameRms(ByteData.sublistView(frame(0))), 0);
  });

  test('silence and steady room noise never start speech', () {
    final d = EndpointDetector();
    expect(feed(d, List.filled(50, 0)), isEmpty);
    expect(feed(d, List.filled(50, 300)), isEmpty);
    expect(d.inSpeech, isFalse);
  });

  test('speech starts after 200 ms of loud frames and ends after 800 ms of quiet', () {
    final d = EndpointDetector();
    expect(feed(d, List.filled(5, 100)), isEmpty);
    expect(feed(d, [3000]), isEmpty, reason: 'one loud frame is not yet speech');
    expect(feed(d, [3000]), [EndpointEvent.speechStart]);
    expect(feed(d, List.filled(10, 3000)), isEmpty);
    expect(feed(d, List.filled(7, 100)), isEmpty, reason: '700 ms of pause is mid-sentence');
    expect(feed(d, [100]), [EndpointEvent.speechEnd]);
    expect(d.inSpeech, isFalse);
  });

  test('a short pause inside a sentence does not end it', () {
    final d = EndpointDetector();
    feed(d, [100, 100, 100, 3000, 3000]);
    expect(feed(d, [...List.filled(5, 100), 3000, 3000, ...List.filled(5, 100)]), isEmpty);
    expect(d.inSpeech, isTrue);
  });

  test('a noisy room needs speech louder than its floor', () {
    final d = EndpointDetector();
    feed(d, List.filled(30, 800)); // a loud shop: floor ~800, threshold ~2000
    expect(d.noiseFloor, closeTo(800, 1));
    expect(feed(d, [1500, 1500, 1500]), isEmpty, reason: 'not clearly above the shop');
    expect(feed(d, [4000, 4000]), [EndpointEvent.speechStart]);
  });

  test('chunks of any size are framed correctly', () {
    final d = EndpointDetector();
    feed(d, [100, 100, 100]);
    final loud = [frame(3000), frame(3000)].expand((f) => f).toList();
    final first = d.add(Uint8List.fromList(loud.sublist(0, 1000)));
    final rest = d.add(Uint8List.fromList(loud.sublist(1000)));
    expect([...first, ...rest], [EndpointEvent.speechStart]);
  });

  test('the first 300 ms only measure the room, taking its quietest frame', () {
    final d = EndpointDetector();
    expect(feed(d, [3000, 3000, 200]), isEmpty, reason: 'calibration never starts speech');
    expect(d.noiseFloor, 200);
  });

  test('reset keeps the learned floor unless asked not to', () {
    final d = EndpointDetector();
    feed(d, [100, 100, 100, 3000, 3000]);
    expect(d.inSpeech, isTrue);
    d.reset();
    expect(d.inSpeech, isFalse);
    expect(d.noiseFloor, 100);
    expect(feed(d, [3000, 3000]), [EndpointEvent.speechStart], reason: 'no recalibration');
    d.reset(keepFloor: false);
    expect(d.noiseFloor, 0);
  });
}
