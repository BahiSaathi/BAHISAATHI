/// Phone (Android) side of speaking, playing and sharing: small calls into
/// `MainActivity.kt`. The browser build uses `platform_voice_web.dart` instead.
library;

import 'package:flutter/services.dart';

/// Browser speech recognition exists only in the web build.
bool get browserSpeechAvailable => false;

void browserListenStart(
  String language, {
  required void Function(String partial) onPartial,
  required void Function(String text, String? error) onDone,
  bool autoStop = true,
}) {}

bool get browserListening => false;

void browserListenStop() {}


/// Voice V2: speak a short reply with Android's own text-to-speech. Best effort —
/// silently does nothing where it is unavailable (tests, web).
Future<void> speakText(String text) async {
  if (text.trim().isEmpty) return;
  try {
    await const MethodChannel('bahisaathi/mic_permission').invokeMethod<bool>('speak', {'text': text});
  } catch (_) {}
}


/// Android's own share sheet (WhatsApp, SMS, ...) for a piece of text.
Future<void> shareText(String text) async {
  try {
    await const MethodChannel('bahisaathi/mic_permission').invokeMethod<bool>('share', {'text': text});
  } catch (_) {}
}


/// Play BahiSaathi's spoken reply (WAV, base64) with Android's own MediaPlayer.
Future<bool> playAudioB64(String audioB64) async {
  try {
    return await const MethodChannel('bahisaathi/mic_permission').invokeMethod<bool>('playAudio', {'audio': audioB64}) ?? false;
  } catch (_) {
    return false;
  }
}

/// Waits until BahiSaathi has finished speaking (Sarvam audio or the phone's own
/// voice), so hands-free listening never hears its own reply (D-062). Gives up
/// after [timeout]; never throws.
Future<void> waitUntilSilent({Duration timeout = const Duration(minutes: 3)}) async {
  try {
    await const MethodChannel('bahisaathi/mic_permission').invokeMethod<bool>('awaitIdle').timeout(timeout);
  } catch (_) {}
}

/// Stop a reply that is still playing (the shopkeeper started speaking).
Future<void> stopAudio() async {
  try {
    await const MethodChannel('bahisaathi/mic_permission').invokeMethod<bool>('stopAudio');
  } catch (_) {}
}
