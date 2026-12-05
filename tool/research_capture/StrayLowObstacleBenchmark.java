import com.example.bagdar.capture.LaneObservation;
import com.example.bagdar.capture.LaneState;
import com.example.bagdar.capture.LiveDepthLane;
import com.example.bagdar.capture.LowObstacleConfirmation;
import com.example.bagdar.capture.LowObstacleEvidence;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Random;

/** Desktop driver for the same Kotlin detector used by the Android research session. */
class StrayLowObstacleBenchmark {
    private static final long SECOND_NS = 1_000_000_000L;
    private static final long FIT_WINDOW_NS = 2 * SECOND_NS;
    private static final long MIN_SHORT_WINDOW_NS = 1_500_000_000L;
    private static final float FITTED_DISPLACEMENT_M = 0.50f;
    private static final float MIN_SHORT_DISPLACEMENT_M = 0.35f;
    private static final double MIN_HEADING_COSINE = Math.cos(Math.toRadians(10));
    private static final long TURN_WINDOW_NS = 800_000_000L;
    private static final long TURN_REFERENCE_OFFSET_NS = 1_200_000_000L;
    private static final long TURN_MIN_SPAN_NS = 600_000_000L;
    private static final float TURN_MIN_DISPLACEMENT_M = 0.20f;
    private static final float TURN_MIN_HALF_PROGRESS_M = 0.07f;
    private static final double TURN_START_COSINE = Math.cos(Math.toRadians(45));
    private static final double TURN_CONTINUE_COSINE = Math.cos(Math.toRadians(20));
    private static final double TURN_HANDOVER_COSINE = Math.cos(Math.toRadians(15));
    private static final double TURN_MAX_CAMERA_OFFSET_DEG = 30;
    private static final String TURN_HEADING_MODE = "heading_fitted_low_warnings_independent_fits_turn";
    private static final String TURN_RECHECK_MODE = TURN_HEADING_MODE + "_recheck";
    private static final String EXIT_ORDINARY_MODE = TURN_RECHECK_MODE + "_exit_ordinary";
    private static final long TURN_RECHECK_PROGRESS_NS = 400_000_000L;
    private static final double TURN_RECHECK_MIN_FORWARD_M = 0.10;
    private static final double TURN_RECHECK_MAX_LATERAL_M = 0.12;

    private enum Fault { NONE, MISSING_EVERY_FOURTH, MASK_CONFIDENCE }
    enum ShortHeading { DISABLED, HALVES, INDEPENDENT_FITS }

    private static final class Scenario {
        private final String name;
        private final long periodNs;
        private final long offsetNs;
        private final Fault fault;
        private final LowObstacleConfirmation confirmation = new LowObstacleConfirmation();
        private long nextNs;
        private int samples;
        private int unavailable;
        private int confirmed;
        private int run;
        private long runStartNs;
        private long longestRunNs;
        private Long firstNs;
        private Float firstRangeM;

        Scenario(String name, int hz, int phase, int phaseCount, Fault fault) {
            this.name = name;
            this.periodNs = hz == 0 ? 0 : SECOND_NS / hz;
            this.offsetNs = periodNs * phase / phaseCount;
            this.nextNs = offsetNs;
            this.fault = fault;
        }

        boolean due(long elapsedNs) {
            return elapsedNs >= nextNs;
        }

        void observe(long sourceNs, LaneObservation observation) {
            long elapsedNs = sourceNs - 1;
            if (periodNs > 0) nextNs += (1 + (elapsedNs - nextNs) / periodNs) * periodNs;
            samples++;
            if (fault == Fault.MISSING_EVERY_FOURTH && samples % 4 == 0) {
                observation = LiveDepthLane.INSTANCE.unavailable("simulated_missing_depth");
            }
            if (observation.getState() == LaneState.UNAVAILABLE) unavailable++;
            var evidence = observation.getLowObstacle();
            if (confirmation.observe(sourceNs, evidence)) {
                if (confirmed == 0) {
                    firstNs = elapsedNs;
                    firstRangeM = evidence.getNearRangeM();
                }
                if (run == 0) runStartNs = elapsedNs;
                run++;
                confirmed++;
                longestRunNs = Math.max(longestRunNs, elapsedNs - runStartNs);
            } else {
                run = 0;
            }
        }

        void report(String scene) {
            System.out.printf(Locale.ROOT, "%s,%s,%d,%d,%d,%d,%s,%s,%.9f%n",
                scene, name, offsetNs, samples, unavailable, confirmed,
                firstNs, firstRangeM, longestRunNs / (double) SECOND_NS);
        }
    }

    private static List<Scenario> scenarios() {
        var result = new ArrayList<Scenario>();
        result.add(new Scenario("recorded", 0, 0, 1, Fault.NONE));
        for (int phase = 0; phase < 6; phase++) {
            result.add(new Scenario("10_hz", 10, phase, 6, Fault.NONE));
            result.add(new Scenario("10_hz_missing_every_fourth", 10, phase, 6, Fault.MISSING_EVERY_FOURTH));
            result.add(new Scenario("10_hz_mask_20_percent", 10, phase, 6, Fault.MASK_CONFIDENCE));
        }
        for (int phase = 0; phase < 12; phase++) {
            result.add(new Scenario("5_hz", 5, phase, 12, Fault.NONE));
        }
        for (int phase = 0; phase < 20; phase++) {
            result.add(new Scenario("3_hz", 3, phase, 20, Fault.NONE));
        }
        return result;
    }

    private static float[] coordinates(int width, int height, int rgbWidth, int rgbHeight) {
        float[] result = new float[2 * width * height];
        for (int index = 0; index < width * height; index++) {
            result[2 * index] = (2 * (index % width) + 0.5f) * rgbWidth / (2 * width) - 0.5f;
            result[2 * index + 1] = (2 * (index / width) + 0.5f) * rgbHeight / (2 * height) - 0.5f;
        }
        return result;
    }

    private record Position(long sourceNs, float x, float z) {
        float distanceTo(Position other) {
            return (float) Math.hypot(x - other.x, z - other.z);
        }
    }

    record WarningDecision(LaneState state, LowObstacleEvidence lowEvidence, Float lowFloorM) {
        static WarningDecision withLowEvidence(LaneObservation ordinary, LaneObservation lowObservation,
                                              boolean confirmed) {
            if (ordinary.getState() != LaneState.OBSTACLE && confirmed &&
                    lowObservation.getState() == LaneState.NO_OBSERVATION) {
                return new WarningDecision(LaneState.OBSTACLE, lowObservation.getLowObstacle(),
                    lowObservation.getFloorBelowCameraM());
            }
            return new WarningDecision(ordinary.getState(), null, null);
        }

        WarningDecision withAdditionalLowWarning(WarningDecision additional) {
            return state == LaneState.OBSTACLE || additional.lowEvidence() == null ? this : additional;
        }

        WarningDecision withOrdinaryTurnRecheck(LaneObservation newLane) {
            if (state == LaneState.OBSTACLE && lowEvidence == null && newLane.getState() == LaneState.NO_OBSERVATION) {
                return new WarningDecision(LaneState.UNAVAILABLE, null, null);
            }
            return this;
        }

        WarningDecision withConfirmedExitObstacle(boolean confirmed) {
            return confirmed && state != LaneState.OBSTACLE ? new WarningDecision(LaneState.OBSTACLE, null, null) : this;
        }

        String csvFields() {
            return lowEvidence == null ? "," + state + ",null,null,null,null"
                : String.format(Locale.ROOT, ",%s,%s,%s,%s,%s", state, lowEvidence.getNearRangeM(),
                    lowEvidence.getWorldX(), lowEvidence.getWorldZ(), lowFloorM);
        }
    }

    static final class LowWarningStudy {
        private final LowObstacleConfirmation confirmation = new LowObstacleConfirmation();

        WarningDecision observe(long sourceNs, LaneObservation ordinary, LaneObservation shortMotion) {
            var lowObservation = shortMotion == null ? ordinary : shortMotion;
            var evidence = lowObservation.getState() == LaneState.NO_OBSERVATION
                ? lowObservation.getLowObstacle() : null;
            return WarningDecision.withLowEvidence(ordinary, lowObservation, confirmation.observe(sourceNs, evidence));
        }
    }

    static final class LowWarningContinuity {
        private long lastNs;
        private LowObstacleEvidence anchor;

        WarningDecision observe(long sourceNs, WarningDecision original, LaneObservation current,
                                LaneObservation confirmedCameraInLane) {
            if (sourceNs <= lastNs) {
                anchor = null;
                return original;
            }
            long elapsedNs = sourceNs - lastNs;
            lastNs = sourceNs;
            if (original.lowEvidence() != null) {
                anchor = original.lowEvidence();
                return original;
            }
            var support = matches(elapsedNs, current) ? current : null;
            if (support == null && matches(elapsedNs, confirmedCameraInLane)) support = confirmedCameraInLane;
            if (support != null) {
                // Only a newly confirmed warning may move the anchor. Chained
                // small shifts must not move an existing warning to a different object.
                return new WarningDecision(LaneState.OBSTACLE, support.getLowObstacle(), support.getFloorBelowCameraM());
            }
            anchor = null;
            return original;
        }

        private boolean matches(long elapsedNs, LaneObservation observation) {
            return observation != null && observation.getState() != LaneState.UNAVAILABLE
                && LowObstacleConfirmation.agrees(elapsedNs, anchor, observation.getLowObstacle());
        }
    }

    static final class OrdinaryExitConfirmation {
        private static final long MAX_GAP_NS = 250_000_000L;
        private static final float MAX_RANGE_CHANGE_M = 0.20f;
        private long lastNs;
        private Float lastRangeM;

        boolean observe(long sourceNs, LaneObservation observation) {
            Float range = observation != null && observation.getState() == LaneState.OBSTACLE
                ? observation.getNearRangeM() : null;
            if (sourceNs <= lastNs || range != null && !Float.isFinite(range)) range = null;
            long gapNs = sourceNs - lastNs;
            boolean confirmed = range != null && lastRangeM != null && gapNs > 0 && gapNs <= MAX_GAP_NS
                && Math.abs(range - lastRangeM) <= MAX_RANGE_CHANGE_M;
            lastNs = sourceNs;
            lastRangeM = range;
            return confirmed;
        }
    }

    private record ExitEvaluation(boolean recheckEligible, boolean compareOrdinary, boolean ordinaryConfirmed) {}

    static final class HeadingComparison {
        private final ArrayDeque<Position> recent = new ArrayDeque<>();
        private final ArrayDeque<Position> earlier = new ArrayDeque<>();
        private final ShortHeading shortHeading;
        private final boolean fittedHeading;
        private final LowObstacleConfirmation cameraLow = new LowObstacleConfirmation();
        private final LowObstacleConfirmation motionLow = new LowObstacleConfirmation();
        private final LowWarningStudy lowWarningStudy;
        private final LowWarningContinuity lowContinuity;
        private float[] activeTurnDirection;
        private float[] confirmedExitDirection;
        private long lastExitConfirmationNs;

        HeadingComparison(boolean fittedHeading) {
            this(fittedHeading, ShortHeading.DISABLED);
        }

        HeadingComparison(boolean fittedHeading, ShortHeading shortHeading) {
            this(fittedHeading, shortHeading, false);
        }

        HeadingComparison(boolean fittedHeading, ShortHeading shortHeading, boolean compareLowContinuity) {
            this.shortHeading = shortHeading;
            this.fittedHeading = fittedHeading;
            this.lowWarningStudy = shortHeading == ShortHeading.DISABLED ? null : new LowWarningStudy();
            this.lowContinuity = compareLowContinuity ? new LowWarningContinuity() : null;
        }

        float[] observePosition(long sourceNs, float x, float z) {
            if (!Float.isFinite(x) || !Float.isFinite(z)) {
                clearHistory();
                return null;
            }
            if (!recent.isEmpty() && sourceNs <= recent.getLast().sourceNs()) {
                clearHistory();
                return null;
            }
            if (!recent.isEmpty() && sourceNs - recent.getLast().sourceNs() > 250_000_000L) clearHistory();
            var position = new Position(sourceNs, x, z);
            recent.addLast(position);
            long windowNs = fittedHeading ? FIT_WINDOW_NS : SECOND_NS;
            while (sourceNs - recent.getFirst().sourceNs() > windowNs) {
                var expired = recent.removeFirst();
                if (shortHeading == ShortHeading.INDEPENDENT_FITS) earlier.addLast(expired);
            }
            while (!earlier.isEmpty() && sourceNs - earlier.getFirst().sourceNs() > 2 * FIT_WINDOW_NS) {
                earlier.removeFirst();
            }
            var first = recent.getFirst();
            float displacement = first.distanceTo(position);
            // Require a longer translation for the fitted candidate so that startup sway
            // is not treated as a stable course. Insufficient motion remains unavailable.
            float minimumDisplacementM = fittedHeading ? FITTED_DISPLACEMENT_M : 0.20f;
            if (sourceNs - first.sourceNs() < 900_000_000L || displacement < minimumDisplacementM) return null;
            if (!isStraight(recent, displacement)) return null;
            if (fittedHeading) return fitDirection(recent);
            return new float[] {x - first.x(), z - first.z()};
        }

        private void clearHistory() {
            recent.clear();
            earlier.clear();
            activeTurnDirection = null;
            confirmedExitDirection = null;
        }

        // Two disjoint translation windows give evidence of a change in route. Camera
        // yaw is not an input, so looking sideways cannot itself trigger a new lane.
        float[] directionAfterTurn(float[] fittedDirection) {
            if (recent.isEmpty()) return null;
            var latest = recent.getLast();
            var approach = new ArrayDeque<Position>();
            var exit = new ArrayDeque<Position>();
            for (var point : recent) {
                long ageNs = latest.sourceNs() - point.sourceNs();
                if (ageNs >= TURN_REFERENCE_OFFSET_NS) approach.addLast(point);
                if (ageNs <= TURN_WINDOW_NS) exit.addLast(point);
            }
            var shortDirection = fitTurnWindow(exit);
            if (shortDirection == null ||
                    projection(positionAtOrBefore(exit, latest.sourceNs() - 250_000_000L),
                               latest, shortDirection) < 0.04) {
                activeTurnDirection = null;
                return null;
            }
            if (fittedDirection != null) {
                double length = Math.hypot(fittedDirection[0], fittedDirection[1]);
                if (dot(fittedDirection, shortDirection) >= length * TURN_HANDOVER_COSINE) {
                    activeTurnDirection = null;
                    return null;
                }
            }
            if (activeTurnDirection != null && dot(activeTurnDirection, shortDirection) >= TURN_CONTINUE_COSINE) {
                activeTurnDirection = shortDirection;
                return shortDirection;
            }
            var previousDirection = fitTurnWindow(approach);
            activeTurnDirection = previousDirection != null && dot(previousDirection, shortDirection) <= TURN_START_COSINE
                ? shortDirection : null;
            return activeTurnDirection;
        }

        boolean corroboratesExitLane(float[] cameraDirection, float[] turnedDirection) {
            if (cameraDirection == null || recent.isEmpty()) return false;
            var latest = recent.getLast();
            if (confirmedExitDirection != null && latest.sourceNs() - lastExitConfirmationNs > FIT_WINDOW_NS) {
                confirmedExitDirection = null;
            }
            // Keep the confirmed exit axis while the two-second fit still includes the old leg.
            if (turnedDirection != null && dot(cameraDirection, turnedDirection) >= TURN_HANDOVER_COSINE) {
                if (confirmedExitDirection == null) confirmedExitDirection = cameraDirection;
                if (dot(cameraDirection, confirmedExitDirection) >= TURN_HANDOVER_COSINE) {
                    lastExitConfirmationNs = latest.sourceNs();
                }
            }
            if (confirmedExitDirection == null ||
                    dot(cameraDirection, confirmedExitDirection) < TURN_HANDOVER_COSINE) return false;

            var previous = positionAtOrBefore(recent, latest.sourceNs() - TURN_RECHECK_PROGRESS_NS);
            if (latest.sourceNs() - previous.sourceNs() < TURN_RECHECK_PROGRESS_NS) return false;
            double lateral = (latest.z() - previous.z()) * cameraDirection[0]
                - (latest.x() - previous.x()) * cameraDirection[1];
            return projection(previous, latest, cameraDirection) >= TURN_RECHECK_MIN_FORWARD_M &&
                Math.abs(lateral) <= TURN_RECHECK_MAX_LATERAL_M;
        }

        static boolean fittedLaneDisagrees(float[] cameraDirection, float[] fittedDirection) {
            if (fittedDirection == null) return false;
            double fittedLength = Math.hypot(fittedDirection[0], fittedDirection[1]);
            return dot(cameraDirection, fittedDirection) < fittedLength * MIN_HEADING_COSINE;
        }

        private static double dot(float[] a, float[] b) {
            return a[0] * b[0] + a[1] * b[1];
        }

        private static float[] fitTurnWindow(ArrayDeque<Position> window) {
            return fitStableWindow(window, TURN_MIN_SPAN_NS, TURN_MIN_DISPLACEMENT_M, TURN_MIN_HALF_PROGRESS_M);
        }

        // Only the low-obstacle experiment can use a shorter displacement. Require
        // progress in both halves of the existing time window and agreement between them.
        float[] shortStraightDirection() {
            if (recent.isEmpty()) return null;
            var first = recent.getFirst();
            var last = recent.getLast();
            long spanNs = last.sourceNs() - first.sourceNs();
            float displacement = first.distanceTo(last);
            if (spanNs < MIN_SHORT_WINDOW_NS || displacement < MIN_SHORT_DISPLACEMENT_M ||
                    displacement >= FITTED_DISPLACEMENT_M || !isStraight(recent, displacement)) return null;
            long middleNs = first.sourceNs() + spanNs / 2;
            var middle = positionAtOrBefore(recent, middleNs);
            float before = first.distanceTo(middle);
            float after = middle.distanceTo(last);
            if (before < 0.12f || after < 0.12f) return null;
            double dot = (middle.x() - first.x()) * (last.x() - middle.x()) +
                (middle.z() - first.z()) * (last.z() - middle.z());
            if (dot < before * after * MIN_HEADING_COSINE) return null;
            return fitDirection(recent);
        }

        // Fit two disjoint windows. Full-window fits smooth sway without holding an old
        // warning or treating the older estimate as sufficient on its own.
        float[] shortDirectionFromIndependentFits() {
            if (recent.isEmpty() || earlier.isEmpty()) return null;
            var first = recent.getFirst();
            var last = recent.getLast();
            if (first.distanceTo(last) >= FITTED_DISPLACEMENT_M) return null;
            var direction = fitShortWindow(recent);
            var reference = fitShortWindow(earlier);
            if (direction == null || reference == null) return null;
            if (direction[0] * reference[0] + direction[1] * reference[1] < MIN_HEADING_COSINE) return null;
            var beforeLatest = positionAtOrBefore(recent, last.sourceNs() - 400_000_000L);
            if (projection(beforeLatest, last, direction) < 0.04) return null;
            return direction;
        }

        private static float[] fitShortWindow(ArrayDeque<Position> window) {
            return fitStableWindow(window, MIN_SHORT_WINDOW_NS, MIN_SHORT_DISPLACEMENT_M, 0.12);
        }

        private static float[] fitStableWindow(ArrayDeque<Position> window, long minSpanNs,
                                               float minDisplacementM, double minHalfProgressM) {
            if (window.isEmpty()) return null;
            var first = window.getFirst();
            var last = window.getLast();
            long spanNs = last.sourceNs() - first.sourceNs();
            float displacement = first.distanceTo(last);
            if (spanNs < minSpanNs || displacement < minDisplacementM) return null;
            var direction = fitDirection(window);
            double length = Math.hypot(direction[0], direction[1]);
            if (!(length > 0) || !Double.isFinite(length)) return null;
            direction[0] /= length;
            direction[1] /= length;
            var middle = positionAtOrBefore(window, first.sourceNs() + spanNs / 2);
            if (projection(first, middle, direction) < minHalfProgressM ||
                    projection(middle, last, direction) < minHalfProgressM ||
                    !fitsStraightPath(window, direction)) return null;
            return direction;
        }

        private static boolean fitsStraightPath(ArrayDeque<Position> window, float[] direction) {
            var first = window.getFirst();
            double minimum = 0;
            double maximum = 0;
            double sum = 0;
            double forward = 0;
            double alongPathLength = 0;
            for (var point : window) {
                double lateral = (point.z() - first.z()) * direction[0] - (point.x() - first.x()) * direction[1];
                minimum = Math.min(minimum, lateral);
                maximum = Math.max(maximum, lateral);
                sum += lateral;
                double next = projection(first, point, direction);
                alongPathLength += Math.abs(next - forward);
                forward = next;
            }
            double mean = sum / window.size();
            return Math.max(maximum - mean, mean - minimum) <= 0.06 && forward >= 0.80 * alongPathLength;
        }

        private static double projection(Position from, Position to, float[] direction) {
            return (to.x() - from.x()) * direction[0] + (to.z() - from.z()) * direction[1];
        }

        private static Position positionAtOrBefore(ArrayDeque<Position> window, long sourceNs) {
            var position = window.getFirst();
            for (var point : window) {
                if (point.sourceNs() > sourceNs) break;
                position = point;
            }
            return position;
        }

        private static boolean isStraight(ArrayDeque<Position> window, float displacement) {
            float length = 0f;
            var last = window.getFirst();
            for (var point : window) {
                length += point.distanceTo(last);
                last = point;
            }
            return displacement >= 0.80f * length;
        }

        // Fit position against capture time. The longer history averages short hand sway.
        // Only already observed positions enter the fit, including during a real turn.
        private static float[] fitDirection(ArrayDeque<Position> window) {
            var first = window.getFirst();
            double meanTime = 0;
            double meanX = 0;
            double meanZ = 0;
            for (var point : window) {
                meanTime += (point.sourceNs() - first.sourceNs()) / (double) SECOND_NS;
                meanX += point.x();
                meanZ += point.z();
            }
            meanTime /= window.size();
            meanX /= window.size();
            meanZ /= window.size();
            double sumTimeSquared = 0;
            double sumTimeX = 0;
            double sumTimeZ = 0;
            for (var point : window) {
                double time = (point.sourceNs() - first.sourceNs()) / (double) SECOND_NS - meanTime;
                sumTimeSquared += time * time;
                sumTimeX += time * (point.x() - meanX);
                sumTimeZ += time * (point.z() - meanZ);
            }
            return new float[] {(float) (sumTimeX / sumTimeSquared), (float) (sumTimeZ / sumTimeSquared)};
        }

        void report(String scene, int frame, long sourceNs, LaneObservation camera,
                    LaneObservation motion, Double angle, LaneObservation shortMotion, String turnFields,
                    WarningDecision additionalLowWarning, ExitEvaluation exitEvaluation,
                    float[] pose, float[] scanDirection) {
            boolean cameraConfirmed = cameraLow.observe(sourceNs, camera.getLowObstacle());
            boolean motionConfirmed = motionLow.observe(sourceNs,
                motion.getState() == LaneState.NO_OBSERVATION ? motion.getLowObstacle() : null);
            String studyFields = "";
            if (lowWarningStudy != null) {
                var fitted = WarningDecision.withLowEvidence(motion, motion, motionConfirmed);
                var corroborated = lowWarningStudy.observe(sourceNs, motion, shortMotion);
                studyFields = fitted.csvFields() + corroborated.csvFields() + "," + (shortMotion != null) + turnFields;
                if (additionalLowWarning != null) {
                    var supplemented = corroborated.withAdditionalLowWarning(additionalLowWarning);
                    studyFields += supplemented.csvFields();
                    if (exitEvaluation != null) {
                        boolean recheckEligible = exitEvaluation.recheckEligible();
                        var rechecked = recheckEligible ? supplemented.withOrdinaryTurnRecheck(camera) : supplemented;
                        studyFields += rechecked.csvFields() + "," + recheckEligible + "," + (rechecked != supplemented);
                        if (exitEvaluation.compareOrdinary()) {
                            boolean usesExitCamera = exitEvaluation.ordinaryConfirmed() && rechecked.lowEvidence() == null;
                            var exit = rechecked.withConfirmedExitObstacle(usesExitCamera);
                            studyFields += exit.csvFields() + "," + usesExitCamera + "," + camera.getFloorBelowCameraM();
                        }
                    }
                }
                if (lowContinuity != null) {
                    var cameraSupport = camera.getLowObstacle();
                    var cameraInLane = cameraConfirmed && cameraSupport != null && scanDirection != null
                        && LiveDepthLane.INSTANCE.containsLowSupport(cameraSupport, pose[12], pose[14], scanDirection)
                            ? camera : null;
                    var continued = lowContinuity.observe(sourceNs, corroborated,
                        shortMotion == null ? motion : shortMotion, cameraInLane);
                    boolean continuedLow = continued != corroborated;
                    boolean withCamera = continuedLow && continued.lowEvidence() == cameraSupport;
                    studyFields += continued.csvFields() + "," + continuedLow + "," + withCamera;
                }
            }
            System.out.printf(Locale.ROOT, "%s,%d,%d,%s,%s,%s,%d,%b,%s,%s,%s,%d,%b,%s%s%n",
                scene, frame, sourceNs - 1,
                camera.getState(), camera.getReason(), camera.getNearRangeM(),
                camera.getSupportedCells(), cameraConfirmed,
                motion.getState(), motion.getReason(), motion.getNearRangeM(),
                motion.getSupportedCells(), motionConfirmed, angle, studyFields);
        }
    }

    private static void run(Path source, long maskSeed, boolean compareHeading, boolean fittedHeading,
                            ShortHeading shortHeading, boolean compareTurns, boolean compareRecheck,
                            boolean compareExitOrdinary, boolean compareLowContinuity) throws IOException {
        var scenarios = scenarios();
        var heading = compareHeading ? new HeadingComparison(fittedHeading, shortHeading, compareLowContinuity) : null;
        var turnStudy = compareTurns ? new LowWarningStudy() : null;
        var turnCameraLow = compareTurns ? new LowObstacleConfirmation() : null;
        var exitOrdinary = compareExitOrdinary ? new OrdinaryExitConfirmation() : null;
        String scene = source.getFileName().toString().replaceFirst("[.]bin$", "");
        try (var stream = new DataInputStream(new BufferedInputStream(Files.newInputStream(source)))) {
            int width = stream.readInt();
            int height = stream.readInt();
            int rgbWidth = stream.readInt();
            int rgbHeight = stream.readInt();
            int count = stream.readInt();
            float[] image = coordinates(width, height, rgbWidth, rgbHeight);
            int[] depth = new int[width * height];
            int[] confidence = new int[depth.length];
            int[] maskedConfidence = new int[confidence.length];
            float[] pose = new float[16];
            long previousNs = 0;
            for (int frame = 0; frame < count; frame++) {
                long sourceNs = stream.readLong();
                if (sourceNs <= previousNs) throw new IOException("Nonmonotonic source time in " + source);
                previousNs = sourceNs;
                float[] focal = {stream.readFloat(), stream.readFloat()};
                float[] center = {stream.readFloat(), stream.readFloat()};
                for (int index = 0; index < pose.length; index++) pose[index] = stream.readFloat();
                for (int index = 0; index < depth.length; index++) depth[index] = stream.readUnsignedShort();
                for (int index = 0; index < confidence.length; index++) confidence[index] = stream.readUnsignedByte();
                LaneObservation normal = LiveDepthLane.INSTANCE.observe(
                    width, height, depth, confidence, image, focal, center, pose);
                if (heading != null) {
                    float[] direction = heading.observePosition(sourceNs, pose[12], pose[14]);
                    float[] scanDirection = direction != null ? direction : switch (shortHeading) {
                        case DISABLED -> null;
                        case HALVES -> heading.shortStraightDirection();
                        case INDEPENDENT_FITS -> heading.shortDirectionFromIndependentFits();
                    };
                    var aligned = scanDirection == null ? LiveDepthLane.INSTANCE.unavailable("recent_motion_unresolved")
                        : LiveDepthLane.INSTANCE.observe(
                            width, height, depth, confidence, image, focal, center, pose, null,
                            scanDirection, compareLowContinuity);
                    var shortMotion = direction == null && scanDirection != null ? aligned : null;
                    var motion = shortMotion == null ? aligned : LiveDepthLane.INSTANCE.unavailable("recent_motion_unresolved");
                    String turnFields = "";
                    ExitEvaluation exitEvaluation = null;
                    WarningDecision additionalLowWarning = null;
                    if (turnStudy != null) {
                        float[] turnedDirection = heading.directionAfterTurn(direction);
                        if (compareRecheck) {
                            var cameraDirection = horizontalCameraDirection(pose);
                            boolean exitCorroborated = heading.corroboratesExitLane(cameraDirection, turnedDirection);
                            boolean recheckEligible = exitCorroborated &&
                                HeadingComparison.fittedLaneDisagrees(cameraDirection, direction);
                            boolean transitioning = exitCorroborated && (direction == null || recheckEligible);
                            boolean cameraConfirmed = exitOrdinary != null &&
                                exitOrdinary.observe(sourceNs, transitioning ? normal : null);
                            exitEvaluation = new ExitEvaluation(recheckEligible, compareExitOrdinary, cameraConfirmed);
                        }
                        var turnMotion = turnedDirection == null ? motion : LiveDepthLane.INSTANCE.observe(
                            width, height, depth, confidence, image, focal, center, pose, null, turnedDirection);
                        var turn = turnStudy.observe(sourceNs, turnMotion, turnedDirection == null ? shortMotion : null);
                        Double turnAngle = relativeToCamera(pose, turnedDirection);
                        boolean cameraAgrees = turnAngle != null && Math.abs(turnAngle) <= TURN_MAX_CAMERA_OFFSET_DEG;
                        // Look along the camera only after position history confirms the turn.
                        // This second scan can add fresh low evidence, leaving the prior warning intact.
                        var cameraLowEvidence = cameraAgrees && normal.getState() == LaneState.NO_OBSERVATION
                            ? normal.getLowObstacle() : null;
                        boolean freshLow = turnCameraLow.observe(sourceNs, cameraLowEvidence);
                        additionalLowWarning = WarningDecision.withLowEvidence(motion, normal, freshLow);
                        turnFields = turn.csvFields() + "," + (turnedDirection != null)
                            + "," + turnAngle + "," + turnMotion.getReason()
                            + "," + turnMotion.getSupportedCells() + "," + turnMotion.getFloorBelowCameraM()
                            + "," + cameraAgrees;
                    }
                    heading.report(scene, frame, sourceNs, normal, motion, relativeToCamera(pose, direction),
                        shortMotion, turnFields, additionalLowWarning, exitEvaluation, pose, scanDirection);
                    continue;
                }
                LaneObservation masked = null;
                for (var scenario : scenarios) {
                    if (!scenario.due(sourceNs - 1)) continue;
                    if (scenario.fault == Fault.MASK_CONFIDENCE && masked == null) {
                        var random = new Random(maskSeed ^ sourceNs);
                        for (int index = 0; index < confidence.length; index++) {
                            maskedConfidence[index] = random.nextInt(5) == 0 ? 0 : confidence[index];
                        }
                        masked = LiveDepthLane.INSTANCE.observe(
                            width, height, depth, maskedConfidence, image, focal, center, pose);
                    }
                    scenario.observe(sourceNs, scenario.fault == Fault.MASK_CONFIDENCE ? masked : normal);
                }
            }
            if (stream.read() != -1) throw new IOException("Unexpected data after last frame in " + source);
        }
        if (!compareHeading) for (var scenario : scenarios) scenario.report(scene);
    }

    private static float[] horizontalCameraDirection(float[] pose) {
        double length = Math.hypot(pose[8], pose[10]);
        if (!Double.isFinite(length) || length < 0.1) return null;
        return new float[] {(float) (-pose[8] / length), (float) (-pose[10] / length)};
    }

    private static Double relativeToCamera(float[] pose, float[] direction) {
        if (direction == null) return null;
        return Math.toDegrees(Math.atan2(pose[10] * direction[0] - pose[8] * direction[1],
            -pose[8] * direction[0] - pose[10] * direction[1]));
    }

    public static void main(String[] args) throws IOException {
        String mode = args[0];
        String continuitySuffix = "_continue_low";
        boolean compareLowContinuity = mode.endsWith(continuitySuffix);
        if (compareLowContinuity) mode = mode.substring(0, mode.length() - continuitySuffix.length());
        boolean compareExitOrdinary = mode.equals(EXIT_ORDINARY_MODE);
        boolean compareRecheck = compareExitOrdinary || mode.equals(TURN_RECHECK_MODE);
        boolean compareTurns = compareRecheck || mode.equals(TURN_HEADING_MODE);
        ShortHeading shortHeading = switch (mode) {
            case "heading_fitted_low_warnings" -> ShortHeading.HALVES;
            case "heading_fitted_low_warnings_independent_fits", TURN_HEADING_MODE, TURN_RECHECK_MODE,
                 EXIT_ORDINARY_MODE ->
                ShortHeading.INDEPENDENT_FITS;
            default -> ShortHeading.DISABLED;
        };
        boolean compareLowWarnings = shortHeading != ShortHeading.DISABLED;
        if (compareLowContinuity && !compareLowWarnings) {
            throw new IllegalArgumentException("Low continuation requires low warnings");
        }
        boolean fittedHeading = mode.equals("heading_fitted") || compareLowWarnings;
        boolean compareHeading = mode.equals("heading") || fittedHeading;
        long maskSeed = compareHeading ? 0L : Long.parseLong(mode);
        if (compareHeading) {
            String studyColumns = compareLowWarnings
                ? ",fitted_warning_state,fitted_low_range_m,fitted_low_x,fitted_low_z,fitted_low_floor_m"
                    + ",corroborated_warning_state,corroborated_low_range_m,corroborated_low_x,corroborated_low_z,"
                    + "corroborated_low_floor_m,short_heading"
                : "";
            if (compareTurns) {
                studyColumns += ",turn_warning_state,turn_low_range_m,turn_low_x,turn_low_z,turn_low_floor_m,"
                    + "turn_heading,turn_relative_to_camera_deg,turn_motion_reason,turn_motion_cells,turn_motion_floor,"
                    + "turn_camera_agrees,supplemented_warning_state,supplemented_low_range_m,supplemented_low_x,"
                    + "supplemented_low_z,supplemented_low_floor_m";
            }
            if (compareRecheck) {
                studyColumns += ",rechecked_warning_state,rechecked_low_range_m,rechecked_low_x,rechecked_low_z,"
                    + "rechecked_low_floor_m,turn_recheck_eligible,ordinary_warning_withheld";
            }
            if (compareExitOrdinary) {
                studyColumns += ",exit_warning_state,exit_low_range_m,exit_low_x,exit_low_z,exit_low_floor_m,"
                    + "exit_camera_used,exit_camera_floor_m";
            }
            if (compareLowContinuity) {
                studyColumns += ",continued_warning_state,continued_low_range_m,continued_low_x,"
                    + "continued_low_z,continued_low_floor_m,low_continuation_used,low_continuation_camera";
            }
            System.out.println("scene,frame,elapsed_ns,camera_state,camera_reason,camera_range_m,camera_cells,"
                + "camera_low_confirmed,motion_state,motion_reason,motion_range_m,motion_cells,"
                + "motion_low_confirmed,motion_relative_to_camera_deg" + studyColumns);
        } else {
            System.out.println("scene,scenario,offset_ns,samples,unavailable,confirmed,first_ns,"
                + "first_range_m,longest_run_s");
        }
        for (int index = 1; index < args.length; index++) {
            run(Path.of(args[index]), maskSeed, compareHeading, fittedHeading, shortHeading,
                compareTurns, compareRecheck, compareExitOrdinary, compareLowContinuity);
        }
    }
}
