/// End-of-speech detection on the phone, for hands-free conversation (Phase A).
///
/// It looks only at loudness: the RMS of each 100 ms frame of 16 kHz PCM16,
/// compared with a noise floor that adapts while nobody is speaking. Speech
/// *starts* after [startFrames] loud frames in a row and *ends* after
/// [endFrames] quiet ones. That is enough to know when to open the stream to
/// the paid speech-to-text vendor (nothing is sent before speech starts) and
/// when to close it (so the shopkeeper need not press anything).
///
/// It does not understand words and keeps no audio: each frame is measured and
/// dropped. Loudness here is signal processing, not money, so doubles are fine.
library;

import 'dart:math' as math;
import 'dart:typed_data';

enum EndpointEvent { speechStart, speechEnd }

class EndpointDetector {
  EndpointDetector({
    this.frameBytes = 3200,
    this.startFrames = 2,
    this.endFrames = 8,
    this.minSpeechRms = 500,
    this.floorRatio = 2.5,
    this.floorSmoothing = 0.1,
    this.calibrationFrames = 3,
  });

  /// 100 ms of 16 kHz mono PCM16.
  final int frameBytes;

  /// Loud frames in a row before speech counts as started (200 ms).
  final int startFrames;

  /// Quiet frames in a row before speech counts as ended (800 ms).
  final int endFrames;

  /// Nothing quieter than this is speech, however quiet the room.
  final double minSpeechRms;

  /// A frame is speech when it is this many times louder than the floor.
  final double floorRatio;

  /// How fast the noise floor follows the room while nobody speaks.
  final double floorSmoothing;

  /// Frames that only measure the room, before anything can count as speech
  /// (300 ms). Without them a loud shop's first noise would start "speech".
  /// The quietest of them becomes the floor, so someone who starts talking at
  /// once does not set it to their own voice.
  final int calibrationFrames;

  final BytesBuilder _pending = BytesBuilder(copy: true);
  double? _floor;
  int _calibrated = 0;
  int _loudRun = 0;
  int _quietRun = 0;

  /// True between [EndpointEvent.speechStart] and [EndpointEvent.speechEnd].
  bool inSpeech = false;

  /// The current noise floor, for tests and diagnostics.
  double get noiseFloor => _floor ?? 0;

  double get _threshold => math.max(minSpeechRms, (_floor ?? 0) * floorRatio);

  /// Feeds microphone audio of any length; returns what happened in it.
  List<EndpointEvent> add(Uint8List chunk) {
    _pending.add(chunk);
    final events = <EndpointEvent>[];
    if (_pending.length < frameBytes) return events;
    final bytes = _pending.takeBytes();
    var offset = 0;
    while (bytes.length - offset >= frameBytes) {
      final event = _frame(ByteData.sublistView(bytes, offset, offset + frameBytes));
      if (event != null) events.add(event);
      offset += frameBytes;
    }
    if (offset < bytes.length) _pending.add(Uint8List.sublistView(bytes, offset));
    return events;
  }

  EndpointEvent? _frame(ByteData frame) {
    final rms = frameRms(frame);
    if (_calibrated < calibrationFrames) {
      _calibrated++;
      final floor = _floor;
      _floor = floor == null ? rms : math.min(floor, rms);
      return null;
    }
    final loud = rms > _threshold;
    if (!inSpeech) {
      // Only quiet frames teach the floor, so speech never raises it.
      if (!loud) {
        final floor = _floor;
        _floor = floor == null ? rms : floor + (rms - floor) * floorSmoothing;
      }
      _loudRun = loud ? _loudRun + 1 : 0;
      if (_loudRun >= startFrames) {
        inSpeech = true;
        _loudRun = 0;
        _quietRun = 0;
        return EndpointEvent.speechStart;
      }
      return null;
    }
    _quietRun = loud ? 0 : _quietRun + 1;
    if (_quietRun >= endFrames) {
      inSpeech = false;
      _quietRun = 0;
      return EndpointEvent.speechEnd;
    }
    return null;
  }

  /// A new listening window. The room's noise floor is kept by default: the
  /// next window starts right after a reply, when the shopkeeper may already
  /// be talking, so the floor learned in a quiet moment is the better one.
  void reset({bool keepFloor = true}) {
    _pending.clear();
    if (!keepFloor) {
      _floor = null;
      _calibrated = 0;
    }
    _loudRun = 0;
    _quietRun = 0;
    inSpeech = false;
  }
}

/// Root-mean-square loudness of little-endian PCM16 samples.
double frameRms(ByteData frame) {
  final samples = frame.lengthInBytes ~/ 2;
  if (samples == 0) return 0;
  var sum = 0.0;
  for (var i = 0; i < samples; i++) {
    final s = frame.getInt16(i * 2, Endian.little);
    sum += s * s;
  }
  return math.sqrt(sum / samples);
}
