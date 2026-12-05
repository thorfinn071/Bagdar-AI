package com.example.bagdar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SmsPartConfirmationTest {
    @Test
    fun acceptsOnlyAfterEveryPartSucceedsInAnyOrder() {
        val parts = SmsPartConfirmation(3)
        assertNull(parts.record(2, true))
        assertNull(parts.record(2, true))
        assertNull(parts.record(-1, true))
        assertNull(parts.record(0, true))
        assertEquals(SmsSendStatus.ACCEPTED, parts.record(1, true))
        assertNull(parts.finish(SmsSendStatus.UNCONFIRMED))
    }

    @Test
    fun mixedResultsStayUnconfirmed() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(1, true))
        assertEquals(SmsSendStatus.UNCONFIRMED, parts.record(0, false))
        assertNull(parts.record(0, true))
    }

    @Test
    fun allFailedAllowsTheComposerFallback() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(0, false))
        assertEquals(SmsSendStatus.REJECTED, parts.record(1, false))
    }

    @Test
    fun timeoutCompletesOnlyOnceAndIgnoresLateReceipts() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(0, true))
        assertEquals(SmsSendStatus.UNCONFIRMED, parts.finish(SmsSendStatus.UNCONFIRMED))
        assertNull(parts.record(1, true))
        assertNull(parts.finish(SmsSendStatus.REJECTED))
    }
}
