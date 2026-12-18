package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Test

class ObstacleTrackerTest {
    private val tracker = ObstacleTracker()
    private fun patch(x: Float, end: Float = x, z: Float = -1.6f) = LowFootprint(x, end, z, z)
    private fun expect(ms: Long, patch: LowFootprint?, decision: Association, id: Int = 0) {
        assertEquals(TrackResult(decision, id), tracker.observe(ms * 1_000_000L + 1, patch))
    }

    private fun start(a: LowFootprint = patch(0f)) {
        expect(0, a, Association.PENDING)
        expect(100, a, Association.FIRST, 1)
    }

    @Test fun smallJitterAndAnIsolatedJumpCannotCreateAnotherId() {
        start()
        expect(200, patch(-.035f), Association.SAME, 1)
        expect(300, patch(.15f), Association.PENDING)
        expect(400, patch(.01f), Association.PENDING)
        expect(500, patch(.02f), Association.RETURN, 1)
    }

    @Test fun twoNearbySurfacesRetainTheirIdsAfterSelectionReverses() {
        start(patch(-.02f, .02f))
        expect(200, patch(.13f, .17f), Association.PENDING)
        expect(300, patch(.14f, .18f), Association.NEW, 2)
        expect(400, patch(-.02f, .17f), Association.AMBIGUOUS)
        expect(500, patch(0f), Association.PENDING)
        expect(600, patch(0f), Association.RETURN, 1)
        expect(700, patch(.16f), Association.PENDING)
        expect(800, patch(.16f), Association.RETURN, 2)
    }

    @Test fun movingCentreOnAnOverlappingFaceIsNotANewObstacle() {
        start(patch(-.35f, .10f))
        expect(200, patch(-.05f, .35f), Association.SAME, 1)
        expect(300, patch(.31f, .36f), Association.AMBIGUOUS)
    }

    @Test fun uncertainGapOrChainOfSmallStepsIsNotAConfidentMatch() {
        start()
        expect(200, patch(.04f), Association.SAME, 1)
        expect(300, patch(.08f), Association.AMBIGUOUS)
        expect(400, patch(.08f), Association.AMBIGUOUS)
        expect(500, patch(.08f), Association.AMBIGUOUS)
    }

    @Test fun elapsedTimeAloneDoesNotProveANewObstacle() {
        start()
        expect(350, patch(0f), Association.PENDING)
        expect(450, patch(0f), Association.RETURN, 1)
        expect(2450, patch(0f), Association.PENDING)
        expect(2550, patch(0f), Association.FIRST, 2)
    }

    @Test fun duplicateReversedAndMissingSamplesBreakConfirmation() {
        start()
        val b = patch(0f, z = -.95f)
        expect(200, b, Association.PENDING)
        expect(200, b, Association.MISSING)
        expect(150, b, Association.MISSING)
        expect(300, b, Association.PENDING)
        expect(400, null, Association.MISSING)
        expect(500, b, Association.PENDING)
        expect(600, patch(Float.NaN), Association.MISSING)
        expect(700, patch(.1f, 0f), Association.MISSING)
        expect(800, b, Association.PENDING)
        expect(1050, b, Association.PENDING)
        expect(1099, b, Association.PENDING)
        expect(1100, b, Association.NEW, 2)
    }

    @Test fun tooManyPatchesCannotEvictAnActiveIdentityToCreateANewOne() {
        start()
        for (i in 1..7) {
            val next = patch(0f, z = -1.6f + i * .13f)
            expect(i * 200L, next, Association.PENDING)
            expect(i * 200L + 100, next, Association.NEW, i + 1)
        }
        expect(1600, patch(.25f), Association.PENDING)
        expect(1700, patch(.25f), Association.AMBIGUOUS)
        expect(1800, patch(0f), Association.PENDING)
        expect(1900, patch(0f), Association.RETURN, 1)
    }
}
