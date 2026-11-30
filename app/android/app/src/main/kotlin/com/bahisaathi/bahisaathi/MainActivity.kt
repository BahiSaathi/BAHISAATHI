package com.bahisaathi.bahisaathi

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.media.MediaPlayer
import android.speech.tts.TextToSpeech
import android.util.Base64
import java.io.File
import java.util.Locale
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * One small channel for Voice V1 (D-057): the `record` package says only whether the
 * microphone is granted, so this answers whether Android would still ask again
 * ("denied") or not ("permanently denied", only the settings page can fix it), and
 * opens this app's settings page.
 */
class MainActivity : FlutterActivity() {
    // Voice V2: the reply is spoken with Android's own text-to-speech (D-002), Hindi
    // (India) when the phone has it. Nothing leaves the phone for this.
    private var tts: TextToSpeech? = null
    private var player: MediaPlayer? = null

    // Voice V2: a reply spoken by Sarvam (WAV bytes from our backend), played here.
    private fun playAudio(b64: String): Boolean {
        stopAudio()
        return try {
            val file = File(cacheDir, "bahi_reply.wav")
            file.writeBytes(Base64.decode(b64, Base64.DEFAULT))
            player = MediaPlayer().apply {
                setDataSource(file.absolutePath)
                setOnCompletionListener { it.release(); if (player === it) player = null }
                prepare()
                start()
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun stopAudio() {
        player?.let { try { it.stop() } catch (_: Exception) {}; it.release() }
        player = null
        tts?.stop()
    }

    private fun speak(text: String) {
        val engine = tts
        if (engine == null) {
            tts = TextToSpeech(this) { status ->
                if (status == TextToSpeech.SUCCESS) {
                    tts?.language = Locale("hi", "IN")
                    tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "bahi")
                }
            }
        } else {
            engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "bahi")
        }
    }

    override fun onDestroy() {
        stopAudio()
        tts?.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bahisaathi/mic_permission")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "shouldShowRationale" -> {
                        // Below API 23 permissions are granted at install; never "permanent".
                        val rationale = Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                            shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO)
                        result.success(rationale)
                    }
                    "openAppSettings" -> {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", packageName, null),
                        )
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    }
                    "share" -> {
                        val send = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, call.argument<String>("text") ?: "")
                        }
                        startActivity(Intent.createChooser(send, "Bill share karein"))
                        result.success(true)
                    }
                    "playAudio" -> result.success(playAudio(call.argument<String>("audio") ?: ""))
                    "stopAudio" -> {
                        stopAudio()
                        result.success(true)
                    }
                    "speak" -> {
                        speak(call.argument<String>("text") ?: "")
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
