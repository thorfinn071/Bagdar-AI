package com.example.bagdar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SmsPartConfirmationTest {
    @Test
    fun acceptsOnlyAfterEveryPartSucceedsInAnyOrder() {
        val parts = SmsPartConfirmation(3)
        assertNull(parts.record(2, SmsSendStatus.ACCEPTED))
        assertNull(parts.record(2, SmsSendStatus.ACCEPTED))
        assertNull(parts.record(-1, SmsSendStatus.ACCEPTED))
        assertNull(parts.record(0, SmsSendStatus.ACCEPTED))
        assertEquals(SmsSendStatus.ACCEPTED, parts.record(1, SmsSendStatus.ACCEPTED))
        assertNull(parts.finish(SmsSendStatus.UNCONFIRMED))
    }

    @Test
    fun mixedResultsStayUnconfirmed() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(1, SmsSendStatus.ACCEPTED))
        assertEquals(SmsSendStatus.UNCONFIRMED, parts.record(0, SmsSendStatus.RETRYABLE))
        assertNull(parts.record(0, SmsSendStatus.ACCEPTED))
    }

    @Test
    fun aPermanentErrorPreventsRetry() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(0, SmsSendStatus.RETRYABLE))
        assertEquals(SmsSendStatus.REJECTED, parts.record(1, SmsSendStatus.REJECTED))
    }

    @Test
    fun retryRequiresAllPartsToReportRetryableFailure() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(0, SmsSendStatus.RETRYABLE))
        assertEquals(SmsSendStatus.RETRYABLE, parts.record(1, SmsSendStatus.RETRYABLE))
    }

    @Test
    fun timeoutCompletesOnlyOnceAndIgnoresLateReceipts() {
        val parts = SmsPartConfirmation(2)
        assertNull(parts.record(0, SmsSendStatus.RETRYABLE))
        assertEquals(SmsSendStatus.UNCONFIRMED, parts.finish(SmsSendStatus.UNCONFIRMED))
        assertNull(parts.record(1, SmsSendStatus.ACCEPTED))
        assertNull(parts.finish(SmsSendStatus.REJECTED))
    }
}
