package com.learningplanet.learning_planet

import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.print.PageRange
import android.print.PrintAttributes
import android.print.PrintDocumentAdapter
import android.print.PrintDocumentInfo
import android.print.PrintJob
import android.print.PrintJobInfo
import android.print.PrintManager
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.UUID
import kotlin.concurrent.thread

/** The system receives only an opaque request ID in an intent. Process death invalidates the grant. */
internal class WorksheetDocumentOutput(private val activity: Activity) {
    private var pending: Request? = null

    internal class Request(
        val id: UUID, val save: Boolean, val bytes: ByteArray, val filename: String,
        remainingMs: Long?, private val reply: MethodChannel.Result,
        private val onFinished: () -> Unit,
    ) {
        val grant = WorksheetDocumentGrant(remainingMs, SystemClock::elapsedRealtime)
        private val main = Handler(Looper.getMainLooper())
        private val expiry = Runnable { cancel() }
        var host: WorksheetDocumentActivity? = null
        private var settled = false

        init { if (remainingMs != null) main.postDelayed(expiry, remainingMs) }

        fun cancel() {
            if (settled || grant.saveAccepted) return
            finish(host?.printDelivered() == true)
        }

        fun finish(ok: Boolean, error: String? = null) {
            if (settled) return
            settled = true
            grant.revoke()
            main.removeCallbacks(expiry)
            val window = host
            host = null
            onFinished()
            if (window != null && !window.isFinishing) window.dismissOutput()
            if (error == null) reply.success(ok) else reply.error("worksheet_output", error, null)
        }

        fun savePicked(uri: Uri?, resolver: ContentResolver) {
            if (settled || grant.saveAccepted) return
            if (uri?.scheme != ContentResolver.SCHEME_CONTENT || !grant.acceptSave()) {
                finish(false)
                return
            }
            // The user confirmed this named destination while authorized. Later sign-out
            // must not cancel a partly written file or delete the user's chosen document.
            main.removeCallbacks(expiry)
            thread(name = "worksheet-save") {
                val problem = runCatching {
                    val hasData = resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
                        it.moveToFirst() && !it.isNull(0) && it.getLong(0) > 0
                    } ?: false
                    if (hasData) throw IOException("请选择新文件，已有文件保留")
                    val target = resolver.openOutputStream(uri, "w") ?: throw IOException("无法打开文件")
                    target.use { it.write(bytes) }
                }.exceptionOrNull()
                main.post { finish(problem == null, problem?.let { it.localizedMessage ?: "无法保存文件" }) }
            }
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = WorksheetShareFiles.canonicalId(call.argument<String>("request"))
        if (call.method == "cancel") {
            if (id != null && pending?.id == id) pending?.cancel()
            result.success(null)
            return
        }
        if (call.method != "save" && call.method != "print") { result.notImplemented(); return }
        val job = WorksheetShareFiles.canonicalId(call.argument<String>("job"))
        val filename = call.argument<String>("filename")
        val bytes = call.argument<ByteArray>("bytes")
        val remaining = when (val value = call.argument<Any>("remainingMs")) {
            null -> null
            is Int -> value.toLong()
            is Long -> value
            else -> { result.error("invalid", "授权期限无效", null); return }
        }
        if (id == null || job == null || filename == null || !filename.equals("worksheet-$job.pdf", true) ||
            bytes == null || bytes.size !in 5..20_971_520 || !bytes.copyOfRange(0, 5).contentEquals("%PDF-".toByteArray())) {
            result.error("invalid", "试卷文件无效", null)
            return
        }
        if (remaining != null && remaining <= 0) { result.success(false); return }
        if (pending != null || active != null) { result.error("busy", "正在导出试卷", null); return }
        val request = Request(id, call.method == "save", bytes, filename, remaining, result) {
            if (pending?.id == id) pending = null
            if (active?.id == id) active = null
        }
        active = request
        pending = request
        try {
            activity.startActivity(Intent(activity, WorksheetDocumentActivity::class.java).putExtra("request", id.toString()))
        } catch (e: RuntimeException) { request.finish(false, e.localizedMessage ?: "无法启动系统导出") }
    }

    fun close() { pending?.cancel() }

    companion object {
        private var active: Request? = null
        fun find(id: String?): Request? = active?.takeIf { it.id.toString() == id }
    }
}

/** Separate owner so revocation can dismiss Android's print configurator without closing Flutter. */
class WorksheetDocumentActivity : Activity() {
    private var request: WorksheetDocumentOutput.Request? = null
    private var pickerOpen = false
    private var job: PrintJob? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val operation = WorksheetDocumentOutput.find(intent.getStringExtra("request"))
        if (operation == null || operation.host != null || !operation.grant.isOpen()) {
            operation?.takeIf { it.host == null }?.cancel()
            finish()
            return
        }
        request = operation
        operation.host = this
        try {
            if (operation.save) {
                val create = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).apply {
                    type = "application/pdf"
                    putExtra(Intent.EXTRA_TITLE, operation.filename)
                }
                startActivityForResult(create, PICK_DOCUMENT)
                pickerOpen = true
            } else {
                val printer = getSystemService(Context.PRINT_SERVICE) as? PrintManager
                    ?: throw IllegalStateException("系统没有可用的打印服务")
                preparePrint(operation, printer)
            }
        } catch (e: RuntimeException) { operation.finish(false, e.localizedMessage ?: "无法打开系统导出") }
    }

    private fun preparePrint(operation: WorksheetDocumentOutput.Request, printer: PrintManager) {
        thread(name = "worksheet-print-layout") {
            val layout = runCatching { initialPaper(operation.bytes) }
            main.post {
                if (request !== operation || isFinishing || isDestroyed) return@post
                if (!operation.grant.isOpen()) { operation.cancel(); return@post }
                try {
                    val paper = layout.getOrThrow()
                    val attributes = PrintAttributes.Builder().setMediaSize(paper).build()
                    job = printer.print(operation.filename, adapter(operation), attributes)
                    if (job == null) operation.finish(false, "系统未能创建打印作业")
                } catch (_: Exception) {
                    operation.finish(false, "无法读取试卷或打开系统打印")
                }
            }
        }
    }

    private fun initialPaper(bytes: ByteArray): PrintAttributes.MediaSize {
        // PdfRenderer needs a seekable descriptor. Unlink the empty file before
        // writing so a process exit cannot leave a named copy of an answer sheet.
        val file = File.createTempFile("worksheet-layout-", ".tmp", cacheDir)
        return RandomAccessFile(file, "rw").use { source ->
            if (!file.delete()) throw IOException("无法准备临时文件")
            source.write(bytes)
            source.seek(0)
            ParcelFileDescriptor.dup(source.fd).use { descriptor ->
                PdfRenderer(descriptor).use { document ->
                    document.openPage(0).use { page ->
                        val a4 = PrintAttributes.MediaSize.ISO_A4
                        if (page.width > page.height) a4.asLandscape() else a4
                    }
                }
            }
        }
    }

    @Deprecated("System document picker callback")
    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        if (code != PICK_DOCUMENT || !pickerOpen) return
        pickerOpen = false
        request?.savePicked(data?.data.takeIf { result == RESULT_OK }, applicationContext.contentResolver)
    }

    internal fun dismissOutput() {
        if (pickerOpen) { pickerOpen = false; finishActivity(PICK_DOCUMENT) }
        finish()
    }

    private fun printState() = runCatching { job?.info?.state }.getOrNull()

    internal fun printDelivered(): Boolean = when (printState()) {
        PrintJobInfo.STATE_QUEUED, PrintJobInfo.STATE_STARTED, PrintJobInfo.STATE_BLOCKED,
        PrintJobInfo.STATE_COMPLETED -> true
        else -> false
    }

    private fun adapter(operation: WorksheetDocumentOutput.Request) = object : PrintDocumentAdapter() {
        override fun onLayout(old: PrintAttributes?, new: PrintAttributes?, signal: CancellationSignal,
                              callback: LayoutResultCallback, extras: Bundle?) {
            if (signal.isCanceled || !operation.grant.isOpen()) {
                callback.onLayoutCancelled()
                return
            }
            val info = PrintDocumentInfo.Builder(operation.filename)
                .setContentType(PrintDocumentInfo.CONTENT_TYPE_DOCUMENT)
                .setPageCount(PrintDocumentInfo.PAGE_COUNT_UNKNOWN).build()
            callback.onLayoutFinished(info, false)
        }

        override fun onWrite(pages: Array<out PageRange>, destination: ParcelFileDescriptor, signal: CancellationSignal,
                             callback: WriteResultCallback) {
            // Return the original document and declare all pages. Android applies the selected page range.
            thread(name = "worksheet-print") {
                val problem = runCatching {
                    ParcelFileDescriptor.AutoCloseOutputStream(destination).use { output ->
                        var offset = 0
                        while (offset < operation.bytes.size && operation.grant.isOpen() && !signal.isCanceled) {
                            val length = minOf(32768, operation.bytes.size - offset)
                            output.write(operation.bytes, offset, length)
                            offset += length
                        }
                    }
                }.exceptionOrNull()
                main.post {
                    when {
                        !operation.grant.isOpen() || signal.isCanceled -> callback.onWriteCancelled()
                        problem != null -> callback.onWriteFailed("无法写入试卷")
                        else -> callback.onWriteFinished(arrayOf(PageRange.ALL_PAGES))
                    }
                }
            }
        }

        override fun onFinish() {
            // onFinish also fires on Back. The spooler publishes its terminal/queued
            // state after finishing the adapter, so allow its asynchronous update.
            val until = SystemClock.elapsedRealtime() + 5000
            fun checkResult() {
                if (request !== operation || isFinishing || isDestroyed) return
                when {
                    printDelivered() -> operation.finish(true)
                    printState() in setOf(PrintJobInfo.STATE_CANCELED, PrintJobInfo.STATE_FAILED) || !operation.grant.isOpen() || SystemClock.elapsedRealtime() >= until ->
                        operation.finish(false)
                    else -> main.postDelayed(::checkResult, 100)
                }
            }
            checkResult()
        }
    }

    override fun onDestroy() {
        val operation = request
        request = null
        main.removeCallbacksAndMessages(null)
        if (operation?.host === this) {
            // Android's own PrintDocumentAdapterDelegate closes its picker when its host is destroyed.
            operation.cancel()
            operation.host = null
        }
        super.onDestroy()
    }

    companion object { private const val PICK_DOCUMENT = 1 }
}
