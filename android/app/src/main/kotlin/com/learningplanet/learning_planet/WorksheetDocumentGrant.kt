package com.learningplanet.learning_planet

/** Elapsed time includes deep sleep. A save accepted by the system picker is a completed consent. */
internal class WorksheetDocumentGrant(remainingMs: Long?, private val elapsedMs: () -> Long) {
    private val started = elapsedMs()
    private val lifetime = remainingMs
    var saveAccepted = false
        private set
    @Volatile private var revoked = false

    fun isOpen(): Boolean = !revoked && (lifetime == null || elapsedMs() - started < lifetime)

    // The system picker callback and revocations are serialized on Android's main looper.
    fun acceptSave(): Boolean {
        if (saveAccepted || !isOpen()) return false
        saveAccepted = true
        return true
    }

    fun revoke() { revoked = true }
}
