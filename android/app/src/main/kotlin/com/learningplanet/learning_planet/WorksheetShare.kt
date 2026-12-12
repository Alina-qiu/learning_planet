package com.learningplanet.learning_planet

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.os.SystemClock
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.Executors

class WorksheetShareProvider : FileProvider()

/** The OS asks for refinement before it may start the recipient, even on a direct-share target. */
class WorksheetShareSelection : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        val reply = intent.getParcelableExtra<ResultReceiver>(Intent.EXTRA_RESULT_RECEIVER) ?: return
        val source = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
        val id = WorksheetShareFiles.canonicalId(intent.data?.lastPathSegment)
        val share = WorksheetShare.current
        if (id == null || source == null || share == null || !share.select(id, source, reply)) {
            // Includes a callback delivered after process death or cancellation.
            reply.send(Activity.RESULT_CANCELED, null)
        }
    }
}

internal class WorksheetShare(private val activity: Activity) {
    private data class Request(
        val id: UUID, val job: UUID, val code: Int, val deadline: Long?,
        val result: MethodChannel.Result, val uri: Uri, val selection: PendingIntent,
        var launched: Boolean = false,
    )

    private val files = WorksheetShareFiles(activity.cacheDir)
    private val main = Handler(Looper.getMainLooper())
    private var pending: Request? = null
    private val chooserResults = mutableSetOf<Int>()
    private val expire = Runnable { pending?.let { cancel(it.id.toString()) } }

    init {
        if (!recovered) {
            recovered = true
            worker.execute { files.recover() }
        }
    }

    fun start(call: MethodCall, result: MethodChannel.Result) {
        val id = WorksheetShareFiles.canonicalId(call.argument("request"))
        val job = WorksheetShareFiles.canonicalId(call.argument("job"))
        val bytes = call.argument<ByteArray>("bytes")
        if (id == null || job == null || bytes == null || bytes.isEmpty()) {
            result.error("invalid", "试卷分享信息无效", null)
            return
        }
        if (current != null) {
            result.error("busy", "请先完成当前分享", null)
            return
        }
        val remaining = call.argument<Number>("remainingMs")?.toLong()
        if (remaining != null && remaining <= 0) {
            result.success(false)
            return
        }
        val now = SystemClock.elapsedRealtime()
        val deadline = remaining?.let { now + it.coerceAtMost(Long.MAX_VALUE - now) }
        val code = (FIRST_CODE..LAST_CODE).firstOrNull { it !in chooserResults }
        if (code == null) {
            result.error("busy", "请先返回当前分享窗口", null)
            return
        }
        val callback = Intent(activity, WorksheetShareSelection::class.java)
            .setData(Uri.parse("worksheet-share://selection/$id"))
        val flags = PendingIntent.FLAG_ONE_SHOT or
            (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
        try {
            val uri = FileProvider.getUriForFile(activity, activity.packageName + ".worksheet-share", files.target(id, job))
            val selection = PendingIntent.getBroadcast(activity, code, callback, flags)
            val item = Request(id, job, code, deadline, result, uri, selection)
            pending = item
            current = this
            if (remaining != null) main.postDelayed(expire, remaining)
            worker.execute {
                val failure = runCatching {
                    files.pruneDelivered(System.currentTimeMillis())
                    files.stage(id, bytes)
                }.exceptionOrNull()
                main.post {
                    if (pending !== item) return@post
                    if (failure != null) fail(item)
                    else if (expired(item)) cancel(id.toString())
                    else launch(item)
                }
            }
        } catch (_: Exception) {
            result.error("share", "无法准备系统分享", null)
        }
    }

    private fun expired(request: Request) =
        request.deadline?.let { SystemClock.elapsedRealtime() >= it } == true

    private fun launch(item: Request) {
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "application/pdf"
            putExtra(Intent.EXTRA_STREAM, item.uri)
            clipData = ClipData.newRawUri("练习卷", item.uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(send, null).putExtra(
            Intent.EXTRA_CHOOSER_REFINEMENT_INTENT_SENDER, item.selection.intentSender,
        )
        try {
            activity.startActivityForResult(chooser, item.code)
            chooserResults.add(item.code)
            item.launched = true
        } catch (_: Exception) {
            fail(item)
        }
    }

    @Suppress("DEPRECATION")
    fun select(id: UUID, source: Intent, reply: ResultReceiver): Boolean {
        val item = pending ?: return false
        if (item.id != id) return false
        if (!item.launched || expired(item) || source.action != Intent.ACTION_SEND ||
            source.type != "application/pdf" || source.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) != item.uri) {
            cancel(id.toString())
            return false
        }
        try {
            // Both paths are in the app cache. A rename publishes the bytes atomically.
            files.publish(id, item.job)
        } catch (_: Exception) {
            fail(item)
            return false
        }
        // From this point the user chose the recipient while authorized. Its temporary
        // read grant may be used after Flutter resumes or a different family logs in.
        finish(item)
        reply.send(Activity.RESULT_OK, Bundle().apply { putParcelable(Intent.EXTRA_INTENT, source) })
        item.result.success(true)
        return true
    }

    fun cancel(raw: String?): Boolean {
        val item = pending ?: return false
        if (item.id != WorksheetShareFiles.canonicalId(raw)) return false
        finish(item)
        // Some system/OEM sheets may already have closed. The unpublished URI
        // and refinement callback have already been invalidated in either case.
        if (item.launched) runCatching { activity.finishActivity(item.code) }
        item.result.success(false)
        return true
    }

    fun activityResult(code: Int): Boolean {
        if (!chooserResults.remove(code)) return false
        pending?.takeIf { it.code == code }?.let {
            finish(it)
            it.result.success(false)
        }
        return true
    }

    fun close() { pending?.let { cancel(it.id.toString()) } }

    private fun fail(item: Request) {
        finish(item)
        item.result.error("share", "无法交付试卷文件", null)
    }

    private fun finish(item: Request) {
        pending = null
        if (current === this) current = null
        main.removeCallbacks(expire)
        item.selection.cancel()
        worker.execute { files.discard(item.id) }
    }

    companion object {
        private const val FIRST_CODE = 0x5400
        private const val LAST_CODE = 0x57ff
        private var recovered = false
        private val worker = Executors.newSingleThreadExecutor()
        var current: WorksheetShare? = null
            private set
    }
}
