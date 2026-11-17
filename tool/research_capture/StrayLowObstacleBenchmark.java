import com.example.bagdar.capture.LaneObservation;
import com.example.bagdar.capture.LaneState;
import com.example.bagdar.capture.LiveDepthLane;
import com.example.bagdar.capture.LowObstacleConfirmation;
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

    private enum Fault { NONE, MISSING_EVERY_FOURTH, MASK_CONFIDENCE }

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

    private static final class HeadingComparison {
        private final ArrayDeque<Position> recent = new ArrayDeque<>();
        private final LowObstacleConfirmation cameraLow = new LowObstacleConfirmation();
        private final LowObstacleConfirmation motionLow = new LowObstacleConfirmation();

        float[] observePosition(long sourceNs, float x, float z) {
            if (!recent.isEmpty() && sourceNs - recent.getLast().sourceNs() > 250_000_000L) recent.clear();
            var position = new Position(sourceNs, x, z);
            recent.addLast(position);
            while (sourceNs - recent.getFirst().sourceNs() > SECOND_NS) recent.removeFirst();
            var first = recent.getFirst();
            float displacement = first.distanceTo(position);
            if (sourceNs - first.sourceNs() < 900_000_000L || displacement < 0.20f) return null;
            float length = 0f;
            var last = first;
            for (var point : recent) {
                length += point.distanceTo(last);
                last = point;
            }
            if (displacement < 0.80f * length) return null;
            return new float[] {x - first.x(), z - first.z()};
        }

        void report(String scene, int frame, long sourceNs, LaneObservation camera,
                    LaneObservation motion, Double angle) {
            boolean cameraConfirmed = cameraLow.observe(sourceNs, camera.getLowObstacle());
            boolean motionConfirmed = motionLow.observe(sourceNs, motion.getLowObstacle());
            System.out.printf(Locale.ROOT, "%s,%d,%d,%s,%s,%s,%d,%b,%s,%s,%s,%d,%b,%s%n",
                scene, frame, sourceNs - 1,
                camera.getState(), camera.getReason(), camera.getNearRangeM(),
                camera.getSupportedCells(), cameraConfirmed,
                motion.getState(), motion.getReason(), motion.getNearRangeM(),
                motion.getSupportedCells(), motionConfirmed, angle);
        }
    }

    private static void run(Path source, long maskSeed, boolean compareHeading) throws IOException {
        var scenarios = scenarios();
        var heading = compareHeading ? new HeadingComparison() : null;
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
                    var aligned = direction == null ? LiveDepthLane.INSTANCE.unavailable("recent_motion_unresolved")
                        : LiveDepthLane.INSTANCE.observe(
                            width, height, depth, confidence, image, focal, center, pose, null, direction);
                    Double angle = direction == null ? null : Math.toDegrees(Math.atan2(
                        pose[10] * direction[0] - pose[8] * direction[1],
                        -pose[8] * direction[0] - pose[10] * direction[1]));
                    heading.report(scene, frame, sourceNs, normal, aligned, angle);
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

    public static void main(String[] args) throws IOException {
        boolean compareHeading = args[0].equals("heading");
        long maskSeed = compareHeading ? 0L : Long.parseLong(args[0]);
        if (compareHeading) {
            System.out.println("scene,frame,elapsed_ns,camera_state,camera_reason,camera_range_m,camera_cells,"
                + "camera_low_confirmed,motion_state,motion_reason,motion_range_m,motion_cells,"
                + "motion_low_confirmed,motion_relative_to_camera_deg");
        } else {
            System.out.println("scene,scenario,offset_ns,samples,unavailable,confirmed,first_ns,"
                + "first_range_m,longest_run_s");
        }
        for (int index = 1; index < args.length; index++) run(Path.of(args[index]), maskSeed, compareHeading);
    }
}
