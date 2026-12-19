package com.bahisaathi.bahisaathi

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.print.PageRange
import android.print.PrintAttributes
import android.print.PrintDocumentAdapter
import android.print.PrintDocumentInfo
import android.print.PrintManager
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import kotlin.concurrent.thread

/** Its own class, so it never clashes with a FileProvider that a plugin declares. */
class ExportFileProvider : FileProvider()

/**
 * Files out of and into the app (D-074, D-075) through Android's own sheets: share, save,
 * print, and choosing a PDF. No storage permission: the user picks each place themselves.
 */
class FileActions(private val activity: Activity) {
    private var waiting: MethodChannel.Result? = null
    private var toSave: ByteArray? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pdf" -> {
                    @Suppress("UNCHECKED_CAST")
                    val report = call.arguments as Map<String, Any?>
                    thread {
                        val bytes = try { ReportPdf(report).render() } catch (_: Exception) { null }
                        activity.runOnUiThread {
                            if (bytes != null) result.success(bytes) else result.error("FAILED", "pdf", null)
                        }
                    }
                }
                "share" -> {
                    share(
                        call.argument<String>("name")!!,
                        call.argument<String>("mime")!!,
                        call.argument<ByteArray>("bytes")!!,
                    )
                    result.success(true)
                }
                "print" -> {
                    print(call.argument<String>("name")!!, call.argument<ByteArray>("bytes")!!)
                    result.success(true)
                }
                "save" -> {
                    val bytes = call.argument<ByteArray>("bytes")!!
                    ask(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = call.argument<String>("mime")
                        putExtra(Intent.EXTRA_TITLE, call.argument<String>("name"))
                    }, SAVE, result)
                    toSave = bytes
                }
                "pickPdf" -> ask(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "application/pdf"
                }, PICK, result)
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("FAILED", e.javaClass.simpleName, null)
        }
    }

    private fun ask(intent: Intent, code: Int, result: MethodChannel.Result) {
        waiting?.success(null) // an older question that was never answered
        waiting = null
        toSave = null
        activity.startActivityForResult(intent, code)
        waiting = result
    }

    /** True when the answer belonged here. */
    fun onResult(code: Int, resultCode: Int, data: Intent?): Boolean {
        if (code != SAVE && code != PICK) return false
        val result = waiting ?: return true
        waiting = null
        val bytes = toSave
        toSave = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null) // closed without choosing
            return true
        }
        val resolver = activity.contentResolver
        thread {
            val answer: Any? = try {
                if (code == SAVE) {
                    // "Saved" is answered only once every byte is written.
                    resolver.openOutputStream(uri, "wt")!!.use { it.write(bytes!!) }
                    true
                } else {
                    resolver.openInputStream(uri)!!.use { input ->
                        val out = ByteArrayOutputStream()
                        val chunk = ByteArray(64 * 1024)
                        // Just past the limit is enough for the app to say "too big".
                        while (out.size() <= MAX_PICK) {
                            val n = input.read(chunk)
                            if (n < 0) break
                            out.write(chunk, 0, n)
                        }
                        out.toByteArray()
                    }
                }
            } catch (_: Exception) {
                FAILED
            }
            activity.runOnUiThread {
                if (answer === FAILED) result.error("FAILED", "file", null) else result.success(answer)
            }
        }
        return true
    }

    private fun share(name: String, mime: String, bytes: ByteArray) {
        val dir = File(activity.cacheDir, "exports").apply { mkdirs() }
        // Bills carry customers' names: earlier copies do not stay in the cache.
        val old = System.currentTimeMillis() - 60 * 60 * 1000
        dir.listFiles()?.forEach { if (it.lastModified() < old) it.delete() }
        val file = File(dir, File(name).name)
        file.writeBytes(bytes)
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.exports", file)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newRawUri(name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        activity.startActivity(Intent.createChooser(send, name))
    }

    private fun print(name: String, bytes: ByteArray) {
        val manager = activity.getSystemService(Context.PRINT_SERVICE) as PrintManager
        val adapter = object : PrintDocumentAdapter() {
            override fun onLayout(
                oldAttributes: PrintAttributes?,
                newAttributes: PrintAttributes?,
                cancellationSignal: CancellationSignal?,
                callback: LayoutResultCallback,
                extras: Bundle?,
            ) {
                callback.onLayoutFinished(
                    PrintDocumentInfo.Builder(name)
                        .setContentType(PrintDocumentInfo.CONTENT_TYPE_DOCUMENT).build(),
                    oldAttributes != newAttributes,
                )
            }

            override fun onWrite(
                pages: Array<out PageRange>?,
                destination: ParcelFileDescriptor,
                cancellationSignal: CancellationSignal?,
                callback: WriteResultCallback,
            ) {
                try {
                    FileOutputStream(destination.fileDescriptor).use { it.write(bytes) }
                    callback.onWriteFinished(arrayOf(PageRange.ALL_PAGES))
                } catch (_: Exception) {
                    callback.onWriteFailed(null)
                }
            }
        }
        manager.print(
            name, adapter,
            PrintAttributes.Builder().setMediaSize(PrintAttributes.MediaSize.ISO_A4).build(),
        )
    }

    private companion object {
        const val SAVE = 7401
        const val PICK = 7402
        const val MAX_PICK = 5 * 1024 * 1024
        val FAILED = Any()
    }
}
