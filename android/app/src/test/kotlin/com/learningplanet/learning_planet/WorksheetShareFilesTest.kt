package com.learningplanet.learning_planet

import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class WorksheetShareFilesTest {
    @get:Rule val temporary = TemporaryFolder()
    private val files get() = WorksheetShareFiles(temporary.root)
    private val bytes = "%PDF-虚构练习卷".toByteArray()

    @Test fun cancelledChooserNeverExposesTheDocument() {
        val request = UUID.randomUUID()
        val job = UUID.randomUUID()
        files.stage(request, bytes)
        assertFalse(files.target(request, job).exists())
        files.discard(request)
        assertTrue(File(temporary.root, "worksheet-share-pending").listFiles()!!.isEmpty())
        assertFalse(files.target(request, job).exists())
    }

    @Test fun sameWorksheetHasIndependentHandOffsAndSurvivesLaterAccountCleanup() {
        val first = UUID.randomUUID()
        val second = UUID.randomUUID()
        val job = UUID.randomUUID()
        files.stage(first, bytes)
        files.publish(first, job)
        files.stage(second, byteArrayOf(42))
        files.discard(first)
        assertFalse(files.target(second, job).exists())
        files.recover() // new process, including a pending share from the other family
        assertTrue(File(temporary.root, "worksheet-share-pending").listFiles()!!.isEmpty())
        assertArrayEquals(bytes, files.target(first, job).readBytes())
    }

    @Test fun cleanupOnlyRemovesExpiredAppDocumentsAndKeepsRecentLegacyTransfers() {
        val request = UUID.randomUUID()
        val job = UUID.randomUUID()
        files.stage(request, bytes)
        files.publish(request, job)
        val legacy = File(temporary.newFolder("share"), "worksheet-$job.pdf").apply { writeBytes(bytes) }
        val unrelated = File(legacy.parentFile, "another.pdf").apply { writeText("other") }
        files.pruneDelivered(System.currentTimeMillis())
        assertTrue(legacy.exists())
        assertTrue(files.target(request, job).exists())
        files.pruneDelivered(System.currentTimeMillis() + TimeUnit.DAYS.toMillis(31))
        assertFalse(legacy.exists())
        assertFalse(files.target(request, job).exists())
        assertTrue(unrelated.exists())
    }

    @Test fun pathsOnlyAcceptFullUuidIdentifiers() {
        assertNull(WorksheetShareFiles.canonicalId("../worksheet.pdf"))
        assertNull(WorksheetShareFiles.canonicalId("0-0-0-0-0"))
        assertNotNull(WorksheetShareFiles.canonicalId(UUID.randomUUID().toString()))
    }
}
