package com.bahisaathi.bahisaathi

import android.app.Activity
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.hardware.fingerprint.FingerprintManager
import android.os.Build
import android.os.CancellationSignal
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec

/**
 * Fingerprint in place of the PIN check (D-065), with Android's own BiometricPrompt —
 * no extra package.
 *
 * A P-256 key lives in the Android Keystore and can sign only right after a
 * fingerprint (`setUserAuthenticationRequired`, strong biometrics). Adding a new finger
 * to the phone destroys it (`setInvalidatedByBiometricEnrollment`), so someone who adds
 * their own finger cannot use it. The server keeps only the public half and checks a
 * signature over its one-minute challenge. Nothing about the finger leaves the phone.
 *
 * Android 9 (API 28) and newer; below that `available` is false and the PIN is used.
 */
class FingerprintKey(private val activity: Activity) {
    private val keystore = "AndroidKeyStore"

    fun available(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
        return when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> {
                val bm = activity.getSystemService(BiometricManager::class.java)
                bm?.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) ==
                    BiometricManager.BIOMETRIC_SUCCESS
            }
            Build.VERSION.SDK_INT == Build.VERSION_CODES.Q -> {
                @Suppress("DEPRECATION")
                activity.getSystemService(BiometricManager::class.java)?.canAuthenticate() ==
                    BiometricManager.BIOMETRIC_SUCCESS
            }
            else -> {
                @Suppress("DEPRECATION")
                val fm = activity.getSystemService(Context.FINGERPRINT_SERVICE) as FingerprintManager?
                @Suppress("DEPRECATION")
                fm != null && fm.isHardwareDetected && fm.hasEnrolledFingerprints()
            }
        }
    }

    fun hasKey(alias: String): Boolean =
        KeyStore.getInstance(keystore).apply { load(null) }.containsAlias(alias)

    fun deleteKey(alias: String) {
        val ks = KeyStore.getInstance(keystore).apply { load(null) }
        if (ks.containsAlias(alias)) ks.deleteEntry(alias)
    }

    /** A new fingerprint-bound key; returns its public half (SubjectPublicKeyInfo DER). */
    fun createKey(alias: String): ByteArray {
        deleteKey(alias)
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Every single use needs a fresh strong fingerprint (not the screen lock).
            spec.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
        }
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, keystore)
        generator.initialize(spec.build())
        return generator.generateKeyPair().public.encoded
    }

    /**
     * Shows the fingerprint prompt and, on success, signs `message` (SHA256withECDSA,
     * DER). Answers `result` exactly once: the signature (base64), or an error code
     * CANCELLED / KEY_INVALIDATED / NO_KEY / UNAVAILABLE / FAILED.
     */
    fun sign(alias: String, message: ByteArray, title: String, subtitle: String,
             cancelLabel: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            result.error("UNAVAILABLE", "Android 9 or newer is needed", null)
            return
        }
        val signature: Signature
        try {
            val ks = KeyStore.getInstance(keystore).apply { load(null) }
            val key = ks.getKey(alias, null) as PrivateKey?
            if (key == null) {
                result.error("NO_KEY", "no fingerprint key on this phone", null)
                return
            }
            signature = Signature.getInstance("SHA256withECDSA").apply { initSign(key) }
        } catch (e: KeyPermanentlyInvalidatedException) {
            // A finger was added or removed: this key is gone for good.
            deleteKey(alias)
            result.error("KEY_INVALIDATED", "fingerprints changed on this phone", null)
            return
        } catch (e: Exception) {
            result.error("FAILED", e.javaClass.simpleName, null)
            return
        }

        var answered = false
        fun answer(block: () -> Unit) {
            if (!answered) {
                answered = true
                block()
            }
        }
        val executor = activity.mainExecutor
        val prompt = BiometricPrompt.Builder(activity)
            .setTitle(title)
            .setSubtitle(subtitle)
            .setNegativeButton(cancelLabel, executor) { _, _ ->
                answer { result.error("CANCELLED", "PIN chosen instead", null) }
            }
            .build()
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(res: BiometricPrompt.AuthenticationResult) {
                answer {
                    try {
                        val s = res.cryptoObject?.signature
                        if (s == null) {
                            result.error("FAILED", "no signature after the fingerprint", null)
                        } else {
                            s.update(message)
                            result.success(Base64.encodeToString(s.sign(), Base64.NO_WRAP))
                        }
                    } catch (e: Exception) {
                        result.error("FAILED", e.javaClass.simpleName, null)
                    }
                }
            }

            override fun onAuthenticationError(code: Int, msg: CharSequence) {
                answer { result.error("CANCELLED", msg.toString(), code) }
            }
            // onAuthenticationFailed: one finger not recognised -- the prompt stays open.
        }
        prompt.authenticate(BiometricPrompt.CryptoObject(signature), CancellationSignal(),
            executor, callback)
    }
}
