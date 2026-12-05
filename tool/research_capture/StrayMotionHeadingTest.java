import com.example.bagdar.capture.LaneObservation;
import com.example.bagdar.capture.LaneState;
import com.example.bagdar.capture.LowObstacleEvidence;

/** Run with the compiled StrayLowObstacleBenchmark and research detector on the classpath. */
class StrayMotionHeadingTest {
    private static final long SECOND_NS = 1_000_000_000L;

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static double angle(float[] direction) {
        require(direction != null, "Expected an available direction");
        return Math.toDegrees(Math.atan2(direction[0], -direction[1]));
    }

    private static void checkShortHeading() {
        var slow = new StrayLowObstacleBenchmark.HeadingComparison(true);
        var turning = new StrayLowObstacleBenchmark.HeadingComparison(true);
        var paused = new StrayLowObstacleBenchmark.HeadingComparison(true);
        for (int frame = 0; frame <= 100; frame++) {
            long sourceNs = 1 + frame * 20_000_000L;
            float seconds = frame * 0.02f;
            require(slow.observePosition(sourceNs, 0, -0.21f * seconds) == null,
                "Short progress must not change the ordinary heading");
            float afterTurn = 0.22f * Math.max(0, seconds - 1);
            turning.observePosition(sourceNs, afterTurn * 0.5f,
                -0.22f * Math.min(1, seconds) - afterTurn * 0.866f);
            paused.observePosition(sourceNs, 0, -0.42f * Math.min(1, seconds));
        }
        require(Math.abs(angle(slow.shortStraightDirection())) < 0.01, "Consistent slow progress must be usable");
        require(turning.shortStraightDirection() == null, "Different headings in the two halves must be rejected");
        require(paused.shortStraightDirection() == null, "Progress in only one half must be rejected");
        require(slow.observePosition(3 * SECOND_NS, 0, -0.42f) == null &&
            slow.shortStraightDirection() == null, "A data gap must clear short heading evidence");
    }

    private static void checkLowWarningPolicy() {
        var study = new StrayLowObstacleBenchmark.LowWarningStudy();
        var missing = new LaneObservation(LaneState.UNAVAILABLE, "recent_motion_unresolved",
            null, null, 0, null, false, null);
        var ordinary = new LaneObservation(LaneState.OBSTACLE, "positive_depth_returns",
            1.2f, 1f, 10, 1.3f, false, null);
        var evidence = new LowObstacleEvidence(0f, -1.3f, 1.3f, 10);
        var low = new LaneObservation(LaneState.NO_OBSERVATION, "no_supported_return",
            1.2f, 1f, 0, null, false, evidence);
        require(study.observe(1, missing, low).state() == LaneState.UNAVAILABLE,
            "One low return must not be promoted");
        require(study.observe(100_000_001L, missing, low).lowEvidence() == evidence,
            "Consistent fresh low returns must be promoted");
        require(study.observe(200_000_001L, missing, ordinary).state() == LaneState.UNAVAILABLE,
            "The short heading must not publish an ordinary obstacle or claim clear depth");
        require(study.observe(300_000_001L, missing, low).state() == LaneState.UNAVAILABLE,
            "An intervening unsupported frame must reset low confirmation");
        require(study.observe(600_000_001L, missing, low).state() == LaneState.UNAVAILABLE,
            "A stale low return must not confirm a new sample");
        var strong = study.observe(700_000_001L, ordinary, null);
        require(strong.state() == LaneState.OBSTACLE && strong.lowEvidence() == null,
            "Ordinary obstacle signals must retain their precedence");
        var noWarning = StrayLowObstacleBenchmark.WarningDecision.withLowEvidence(missing, low, false);
        var cameraLow = StrayLowObstacleBenchmark.WarningDecision.withLowEvidence(missing, low, true);
        require(noWarning.withAdditionalLowWarning(cameraLow) == cameraLow,
            "Fresh additional low evidence can promote an unavailable decision");
        require(strong.withAdditionalLowWarning(cameraLow) == strong,
            "The camera supplement must preserve an existing warning");
        require(noWarning.withAdditionalLowWarning(strong) == noWarning,
            "An ordinary camera return cannot become an additional low warning");

        require(strong.withOrdinaryTurnRecheck(low).state() == LaneState.UNAVAILABLE,
            "A disagreement on the corroborated new leg must leave the ordinary state unavailable");
        require(strong.withOrdinaryTurnRecheck(ordinary) == strong,
            "An ordinary obstacle visible in the new lane must remain warned");
        require(strong.withOrdinaryTurnRecheck(missing) == strong,
            "Missing depth on the new leg is insufficient to withhold an ordinary warning");
        require(cameraLow.withOrdinaryTurnRecheck(low) == cameraLow,
            "An already confirmed low warning must survive the ordinary recheck");
    }

    private static void checkLowWarningContinuity() {
        var continuity = new StrayLowObstacleBenchmark.LowWarningContinuity();
        var anchor = new LowObstacleEvidence(0f, -1.3f, 1.3f, 10);
        var nearby = new LowObstacleEvidence(0.08f, -1.3f, 1.2f, 10);
        var shifted = new LowObstacleEvidence(0.22f, -1.3f, 1.2f, 10);
        var ordinary = new StrayLowObstacleBenchmark.WarningDecision(LaneState.OBSTACLE, null, null);
        var confirmed = new StrayLowObstacleBenchmark.WarningDecision(LaneState.OBSTACLE, anchor, 1.2f);
        var both = new LaneObservation(LaneState.OBSTACLE, "positive_depth_returns",
            1.2f, 1f, 10, 1.1f, false, nearby);
        var different = new LaneObservation(LaneState.OBSTACLE, "positive_depth_returns",
            1.2f, 1f, 10, 1.1f, false, shifted);
        var missing = new LaneObservation(LaneState.UNAVAILABLE, "sparse_depth",
            null, null, 0, null, false, null);

        require(continuity.observe(1L, ordinary, both, null) == ordinary,
            "Low support cannot begin a warning without prior confirmation");
        require(continuity.observe(40_000_001L, confirmed, both, null) == confirmed,
            "An original confirmed low warning must be preserved");
        require(continuity.observe(80_000_001L, ordinary, both, null).lowEvidence() == nearby,
            "Fresh matching low support must survive an ordinary score");
        require(continuity.observe(100_000_001L, ordinary, missing, both).lowEvidence() == nearby,
            "Confirmed camera support in the movement lane can continue the same warning");
        require(continuity.observe(120_000_001L, ordinary, different, null) == ordinary,
            "Sequential drift must not associate a new object with the original anchor");
        require(continuity.observe(160_000_001L, ordinary, both, both) == ordinary,
            "A lost anchor must not be revived by unconfirmed support");

        continuity.observe(200_000_001L, confirmed, both, null);
        require(continuity.observe(451_000_001L, ordinary, both, both) == ordinary,
            "A stale observation cannot continue the low warning");
        continuity.observe(500_000_001L, confirmed, both, null);
        require(continuity.observe(520_000_001L, ordinary, missing, null) == ordinary,
            "Missing current support must immediately drop the association");
        require(continuity.observe(540_000_001L, ordinary, both, null) == ordinary,
            "Fresh support after a lost frame must be confirmed again");
        continuity.observe(560_000_001L, confirmed, both, null);
        require(continuity.observe(560_000_001L, ordinary, both, both) == ordinary,
            "A repeated timestamp cannot continue the warning");
    }

    private static void checkIndependentFits() {
        var mode = StrayLowObstacleBenchmark.ShortHeading.INDEPENDENT_FITS;
        var swaying = new StrayLowObstacleBenchmark.HeadingComparison(true, mode);
        var pausing = new StrayLowObstacleBenchmark.HeadingComparison(true, mode);
        var turning = new StrayLowObstacleBenchmark.HeadingComparison(true, mode);
        double turnRadians = Math.toRadians(30);
        for (int frame = 0; frame <= 470; frame++) {
            long sourceNs = 1 + frame * 20_000_000L;
            double seconds = frame * 0.02;
            float sideways = (float) (0.04 * Math.cos(2 * Math.PI * seconds));
            require(swaying.observePosition(sourceNs, sideways, (float) (-0.21 * seconds)) == null,
                "Sway must not enable the ordinary heading at this pace");
            if (frame == 100) require(swaying.shortDirectionFromIndependentFits() == null,
                "A single motion window must not corroborate itself");
            if (frame >= 200) require(Math.abs(angle(swaying.shortDirectionFromIndependentFits())) < 7,
                "Two runs of slow forward motion must remain usable during hand sway");

            pausing.observePosition(sourceNs, 0, (float) (-0.21 * Math.min(seconds, 5)));
            if (frame == 250) require(pausing.shortDirectionFromIndependentFits() != null,
                "A straight approach must acquire heading before the pause");
            if (frame == 270) require(pausing.shortDirectionFromIndependentFits() == null,
                "An older direction must not sustain a stationary result");

            double afterTurn = 0.21 * Math.max(0, seconds - 5);
            turning.observePosition(sourceNs, (float) (afterTurn * Math.sin(turnRadians)),
                (float) (-0.21 * Math.min(5, seconds) - afterTurn * Math.cos(turnRadians)));
            if (frame == 310) require(turning.shortDirectionFromIndependentFits() == null,
                "The older direction must not corroborate a sustained turn");
        }
        require(Math.abs(angle(turning.shortDirectionFromIndependentFits()) - 30) < 0.01,
            "Two windows on the new course must reacquire its direction");
        for (int frame = 0; frame <= 100; frame++) {
            swaying.observePosition(10 * SECOND_NS + frame * 20_000_000L, 0, -2 - 0.0042f * frame);
        }
        require(swaying.shortDirectionFromIndependentFits() == null,
            "A data gap must discard the independent reference window");
    }

    private static void checkDirectionAfterTurn() {
        for (int side : new int[] {-1, 1}) {
            var heading = new StrayLowObstacleBenchmark.HeadingComparison(true);
            boolean turned = false;
            for (int frame = 0; frame <= 220; frame++) {
                float time = frame * 0.02f;
                long stamp = 1 + frame * 20_000_000L;
                float x = side * 0.50f * Math.max(0, time - 2);
                float z = -0.50f * Math.min(2, time);
                var fitted = heading.observePosition(stamp, x, z);
                var updated = heading.directionAfterTurn(fitted);
                if (time <= 2) require(updated == null, "Straight walking must not activate the turn mode");
                if (updated != null && !turned) {
                    require(time < 3 && Math.abs(angle(updated) - side * 90) < 15,
                        "Repeatable progress on the new leg must update the lane ahead of the two-second fit");
                    require(fitted == null || Math.abs(angle(fitted) - angle(updated)) > 15,
                        "Early update must differ from the long fit or restore an unavailable direction");
                    turned = true;
                }
                if (time > 4) require(updated == null, "An aligned long fit must take back control");
            }
            require(turned, "A sustained 90-degree turn must activate in both directions");
        }

        var sway = new StrayLowObstacleBenchmark.HeadingComparison(true);
        var stop = new StrayLowObstacleBenchmark.HeadingComparison(true);
        boolean activeBeforeStop = false;
        for (int frame = 0; frame <= 170; frame++) {
            float time = frame * 0.02f;
            long stamp = 1 + frame * 20_000_000L;
            var straight = sway.observePosition(stamp, (float) (0.05 * Math.cos(2 * Math.PI * time)), -0.5f * time);
            require(sway.directionAfterTurn(straight) == null, "Straight travel with hand sway must not look like a turn");

            var fitted = stop.observePosition(stamp, 0.5f * Math.max(0, Math.min(time, 2.8f) - 2),
                -0.5f * Math.min(2, time));
            var updated = stop.directionAfterTurn(fitted);
            if (time < 2.8 && updated != null) activeBeforeStop = true;
            if (time >= 3.1) require(updated == null, "Old motion must not keep the fast lane active after a stop");
        }
        require(activeBeforeStop, "The turning approach must be active before the stop");
        var reset = stop.observePosition(5 * SECOND_NS, 0.4f, -1);
        require(stop.directionAfterTurn(reset) == null, "A capture gap must discard the turn history");
    }

    private static boolean recheckEligible(StrayLowObstacleBenchmark.HeadingComparison heading,
                                           float[] camera, float[] turned, float[] fitted) {
        return heading.corroboratesExitLane(camera, turned)
            && StrayLowObstacleBenchmark.HeadingComparison.fittedLaneDisagrees(camera, fitted);
    }

    private static void checkOrdinaryExitConfirmation() {
        var confirmation = new StrayLowObstacleBenchmark.OrdinaryExitConfirmation();
        var near = new LaneObservation(LaneState.OBSTACLE, "positive_depth_returns",
            1.2f, 0.9f, 20, 1.4f, false, null);
        var farther = new LaneObservation(LaneState.OBSTACLE, "positive_depth_returns",
            1.2f, 0.9f, 20, 1.8f, false, null);
        var clear = new LaneObservation(LaneState.NO_OBSERVATION, "no_supported_return",
            1.2f, 0.9f, 0, null, false, null);

        require(!confirmation.observe(1, near), "One positive camera frame cannot issue a warning");
        require(confirmation.observe(100_000_001L, near), "Two recent, consistent positive frames can confirm");
        require(!confirmation.observe(200_000_001L, farther), "Inconsistent ranges must restart confirmation");
        require(confirmation.observe(300_000_001L, farther), "The new range must be confirmed by a fresh frame");
        require(!confirmation.observe(400_000_001L, clear), "A non-positive frame cancels confirmation");
        require(!confirmation.observe(500_000_001L, farther), "An earlier obstacle cannot bridge a non-positive frame");
        require(!confirmation.observe(800_000_001L, farther), "An old positive frame cannot bridge a time gap");
        require(!confirmation.observe(900_000_001L, null), "An ineligible frame discards the camera history");
        require(!confirmation.observe(1_000_000_001L, farther), "Re-entry requires two new observations");

        var pending = new StrayLowObstacleBenchmark.WarningDecision(LaneState.UNAVAILABLE, null, null);
        require(pending.withConfirmedExitObstacle(false) == pending, "Unconfirmed observations leave the prior state intact");
        require(pending.withConfirmedExitObstacle(true).state() == LaneState.OBSTACLE,
            "A confirmed ordinary camera observation can warn while motion is unresolved");
        var low = new StrayLowObstacleBenchmark.WarningDecision(LaneState.OBSTACLE,
            new LowObstacleEvidence(0f, -1f, 1f, 12), 1.2f);
        require(low.withConfirmedExitObstacle(true) == low, "An ordinary camera warning must preserve low target evidence");
    }

    private static void checkOrdinaryTurnRecheck() {
        var heading = new StrayLowObstacleBenchmark.HeadingComparison(true);
        float[] approachCamera = {0f, -1f};
        float[] exitCamera = {1f, 0f};
        float[] staleHeading = {0.87f, -0.5f};
        boolean eligibleAfterTurn = false;
        float stoppedX = 0f;
        for (int frame = 0; frame <= 160; frame++) {
            float time = frame * 0.02f;
            long stamp = 1 + frame * 20_000_000L;
            stoppedX = 0.5f * Math.max(0, time - 2);
            float z = -0.5f * Math.min(2, time);
            var fitted = heading.observePosition(stamp, stoppedX, z);
            var turned = heading.directionAfterTurn(fitted);
            var camera = time <= 2 ? approachCamera : exitCamera;
            boolean eligible = recheckEligible(heading, camera, turned, staleHeading);
            if (time <= 2) require(!eligible, "Straight travel must not arm the ordinary recheck");
            if (eligible) eligibleAfterTurn = true;
        }
        require(eligibleAfterTurn, "A verified exit must be able to recheck a stale ordinary direction");
        require(recheckEligible(heading, exitCamera, null, staleHeading),
            "The exit reference must bridge the period after the short turn direction is released");
        require(!recheckEligible(heading, approachCamera, null, staleHeading),
            "Turning the phone away must withhold the recheck");
        require(!recheckEligible(heading, exitCamera, null, exitCamera),
            "The agreed long and exit directions need no recheck");

        for (int frame = 161; frame <= 190; frame++) {
            long stamp = 1 + frame * 20_000_000L;
            heading.observePosition(stamp, stoppedX, -1f);
        }
        require(!recheckEligible(heading, exitCamera, null, staleHeading),
            "The recheck must stop when recent forward progress stops");
        heading.observePosition(5 * SECOND_NS, stoppedX, -1f);
        require(!recheckEligible(heading, exitCamera, null, staleHeading),
            "A gap must invalidate the verified exit");
    }

    public static void main(String[] args) {
        var straight = new StrayLowObstacleBenchmark.HeadingComparison(true);
        float[] direction = null;
        // Uneven capture spacing and a large timestamp origin must preserve the fitted direction.
        for (int frame = 0; frame <= 100; frame++) {
            double time = frame * 0.02 + (frame % 2) * 0.003;
            direction = straight.observePosition(900_000 * SECOND_NS + (long) (time * SECOND_NS),
                (float) (10 + time * 0.3), (float) (20 - time * 0.4));
        }
        require(Math.abs(angle(direction) - Math.toDegrees(Math.atan2(0.3, 0.4))) < 0.01,
            "Straight motion must preserve its direction");

        var swaying = new StrayLowObstacleBenchmark.HeadingComparison(true);
        for (int frame = 0; frame <= 100; frame++) {
            double time = frame * 0.02;
            direction = swaying.observePosition(1 + (long) (time * SECOND_NS),
                (float) (0.04 * Math.cos(2 * Math.PI * time)), (float) (-0.5 * time));
        }
        require(Math.abs(angle(direction)) < 0.1, "Repeated hand sway must average out");

        var stationary = new StrayLowObstacleBenchmark.HeadingComparison(true);
        for (int frame = 0; frame <= 150; frame++) {
            require(stationary.observePosition(1 + frame * 20_000_000L, 0f, 0f) == null,
                "Stationary phone must not acquire a direction");
        }

        var starting = new StrayLowObstacleBenchmark.HeadingComparison(true);
        for (int frame = 0; frame <= 100; frame++) {
            double time = frame * 0.02;
            float forward = (float) (-0.3 * Math.max(0, time - 1));
            float lateral = (float) (0.06 * Math.sin(Math.PI * time));
            require(starting.observePosition(1 + frame * 20_000_000L, lateral, forward) == null,
                "Short startup movement must not acquire a fitted direction");
        }

        require(straight.observePosition(900_004 * SECOND_NS, 11f, 19f) == null,
            "A capture gap must reset history");
        require(straight.observePosition(900_004 * SECOND_NS, 11f, 19f) == null,
            "Duplicate timestamps must reset history");
        require(straight.observePosition(900_003 * SECOND_NS, 11f, 19f) == null,
            "Out-of-order timestamps must reset history");
        require(straight.observePosition(900_005 * SECOND_NS, Float.NaN, 19f) == null,
            "Invalid positions must reset history");

        var turning = new StrayLowObstacleBenchmark.HeadingComparison(true);
        for (int frame = 0; frame <= 200; frame++) {
            double time = frame * 0.02;
            direction = turning.observePosition(1 + (long) (time * SECOND_NS),
                (float) (0.5 * Math.max(0, time - 2)), (float) (-0.5 * Math.min(time, 2)));
            if (frame == 100) require(Math.abs(angle(direction)) < 0.1, "Initial direction");
        }
        require(Math.abs(angle(direction) - 90) < 0.1,
            "A sustained real turn must replace the old direction within two seconds");

        // After stopping, old movement must expire from the history.
        for (int frame = 201; frame <= 310; frame++) {
            direction = turning.observePosition(1 + frame * 20_000_000L, 1f, -1f);
        }
        require(direction == null, "Stopping must eventually make direction unavailable");
        checkShortHeading();
        checkLowWarningPolicy();
        checkLowWarningContinuity();
        checkIndependentFits();
        checkDirectionAfterTurn();
        checkOrdinaryTurnRecheck();
        checkOrdinaryExitConfirmation();
        System.out.println("Motion heading checks passed");
    }
}
