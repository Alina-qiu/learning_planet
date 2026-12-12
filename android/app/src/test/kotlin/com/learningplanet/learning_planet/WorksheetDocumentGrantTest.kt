package com.learningplanet.learning_planet

import org.junit.Assert.*
import org.junit.Test

class WorksheetDocumentGrantTest {
    @Test fun childMaySaveOnceUntilAccountChanges() {
        var elapsed = 0L
        val grant = WorksheetDocumentGrant(null) { elapsed }
        elapsed = 8_000_000
        assertTrue(grant.isOpen())
        assertTrue(grant.acceptSave())
        assertFalse(grant.acceptSave())
        grant.revoke()
        assertFalse(grant.isOpen())
        assertTrue(grant.saveAccepted)
    }

    @Test fun parentDeadlineIncludesSuspensionAndRejectsLateChoice() {
        var elapsed = 400L
        val grant = WorksheetDocumentGrant(100) { elapsed }
        elapsed = 499
        assertTrue(grant.isOpen())
        elapsed = 500
        assertFalse(grant.acceptSave())
        assertFalse(grant.isOpen())
        assertFalse(grant.saveAccepted)
    }

    @Test fun changeOfAccountInvalidatesOldPickerWithoutAffectingNext() {
        val old = WorksheetDocumentGrant(null) { 3L }
        old.revoke()
        val next = WorksheetDocumentGrant(100) { 3L }
        assertFalse(old.acceptSave())
        assertTrue(next.acceptSave())
    }
}
