package com.learningplanet.learning_planet

import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.TimeUnit

/** The chooser URI names a different directory from the unpublished document. */
internal class WorksheetShareFiles(private val cache: File) {
    private val staging = File(cache, "worksheet-share-pending")
    private val delivered = File(cache, "worksheet-share-delivered")

    fun target(request: UUID, job: UUID) =
        File(File(delivered, request.toString()), "worksheet-$job.pdf")

    fun stage(request: UUID, bytes: ByteArray) {
        if (!staging.mkdirs() && !staging.isDirectory) throw IOException("无法准备分享文件")
        File(staging, request.toString()).writeBytes(bytes)
    }

    fun discard(request: UUID) {
        File(staging, request.toString()).delete()
    }

    fun publish(request: UUID, job: UUID) {
        val target = target(request, job)
        val folder = target.parentFile!!
        if (!folder.mkdirs() || !File(staging, request.toString()).renameTo(target)) {
            folder.delete()
            throw IOException("无法交付分享文件")
        }
        target.setLastModified(System.currentTimeMillis())
    }

    // Called on the serialized file worker before any new staging in this process.
    fun recover() {
        staging.listFiles()?.filter { canonicalId(it.name) != null }?.forEach { it.delete() }
        pruneDelivered(System.currentTimeMillis())
    }

    fun pruneDelivered(now: Long) {
        fun expired(file: File) = now - file.lastModified() >= TimeUnit.DAYS.toMillis(30)
        delivered.listFiles()?.forEach { folder ->
            if (canonicalId(folder.name) != null && folder.isDirectory) {
                folder.listFiles()?.filter { namedPdf(it) && expired(it) }?.forEach { it.delete() }
                folder.delete() // succeeds only once it is empty
            }
        }
        // Older versions used printing's shared directory. Keep recent handoffs readable.
        File(cache, "share").listFiles()?.filter { namedPdf(it) && expired(it) }?.forEach { it.delete() }
    }

    private fun namedPdf(file: File) = file.isFile && file.name.startsWith("worksheet-") &&
        file.name.endsWith(".pdf") && canonicalId(file.name.removePrefix("worksheet-").removeSuffix(".pdf")) != null

    companion object {
        fun canonicalId(text: String?): UUID? {
            if (text == null || text.length != 36) return null
            return runCatching { UUID.fromString(text) }.getOrNull()?.takeIf { it.toString().equals(text, true) }
        }
    }
}
