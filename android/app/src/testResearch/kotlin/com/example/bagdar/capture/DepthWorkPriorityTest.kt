package com.example.bagdar.capture

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class DepthWorkPriorityTest {
    @Test(timeout = 5000) fun blockedPreviewCannotHoldOrdinaryWork() {
        val owner = DepthWorkPriority()
        val worker = Executors.newSingleThreadExecutor()
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        try {
            val preview = owner.beginPreview(1, 10)!!
            val result = worker.submit<DepthWorkPriority.Job> {
                started.countDown()
                release.await()
                preview
            }
            assertTrue(started.await(2, TimeUnit.SECONDS))
            for (i in 2L..10L) {
                val job = owner.beginOrdinary(i, 10 + i)!!
                assertNull(owner.beginPreview(i, 10 + i))
                assertTrue(owner.finish(job, 10 + i))
            }
            assertFalse(result.isDone)
            release.countDown()
            assertFalse(owner.finish(result.get(2, TimeUnit.SECONDS), 30))
            assertNotNull(owner.beginPreview(11, 31))
        } finally {
            release.countDown()
            worker.shutdownNow()
        }
    }

    @Test fun pairedJobsCanFinishInEitherOrderWithoutSharingASlot() {
        for (ordinaryFirst in listOf(true, false)) {
            val owner = DepthWorkPriority()
            val regular = owner.beginOrdinary(10, 1)!!
            val extra = owner.beginPreview(10, 1)!!
            assertNull(owner.beginOrdinary(11, 2))
            assertNull(owner.beginPreview(11, 2))
            val first = if (ordinaryFirst) regular else extra
            val second = if (ordinaryFirst) extra else regular
            assertTrue(owner.finish(first, 2))
            assertFalse(owner.finish(first, 3))
            assertTrue(owner.finish(second, 4))
        }
    }

    @Test fun staleDuplicateAndForeignCallbacksCannotPublishOrReleaseNewerWork() {
        val owner = DepthWorkPriority()
        val ttl = LiveDepthReading.RESULT_TTL_NS
        val first = owner.beginPreview(1, 100)!!
        assertFalse(owner.finish(first, 100 + ttl))
        val next = owner.beginPreview(2, 101 + ttl)!!
        assertFalse(owner.finish(first, 102 + ttl))
        assertFalse(owner.finish(DepthWorkPriority().beginPreview(2, 101 + ttl)!!, 102 + ttl))
        assertNull(owner.beginPreview(3, 103 + ttl))
        assertTrue(owner.finish(next, 100 + 2 * ttl))
        assertNull(owner.beginPreview(2, 101 + 2 * ttl))
        val ordinary = owner.beginOrdinary(4, 110 + 2 * ttl)!!
        assertFalse(owner.finish(ordinary, 110 + 3 * ttl))
        assertNull(owner.beginPreview(3, 111 + 3 * ttl))
        assertNull(owner.beginOrdinary(4, 111 + 3 * ttl))
        assertNotNull(owner.beginOrdinary(5, 111 + 3 * ttl))
    }

    @Test fun invalidOrReversedTimestampsDoNotCreateUsableResults() {
        val owner = DepthWorkPriority()
        assertNull(owner.beginOrdinary(0, 1))
        assertNull(owner.beginPreview(1, 0))
        assertFalse(owner.finish(owner.beginPreview(1, 5)!!, 4))
        assertFalse(owner.finish(owner.beginOrdinary(2, 6)!!, 5))
    }
}
