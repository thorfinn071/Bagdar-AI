import com.example.bagdar.capture.*;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;

/** Independent, causal low-patch trials. No camera events, scores or targets in this process. */
class DepthCadence {
    // Match stage3_features.extract's eight high-confidence 2x2 floor cells.
    static boolean supported(int w, int[] depth, int[] conf, float[] uv, float[] focal,
                             float[] centre, float[] pose, LaneObservation lane) {
        double axis = Math.hypot(pose[8], pose[10]);
        if (lane.getState() == LaneState.UNAVAILABLE || lane.getFloorBelowCameraM() == null ||
                !(axis >= .1)) return false;
        double fx = -pose[8] / axis, fz = -pose[10] / axis;
        boolean[] floor = new boolean[depth.length];
        int cells = 0;
        for (int i = 0; i < depth.length; i++) {
            if (depth[i] <= 0 || conf[i] != 255) continue;
            double x = (uv[2*i] - (double) centre[0]) / focal[0];
            double y = (centre[1] - (double) uv[2*i+1]) / focal[1];
            double metres = depth[i] / 1000.0;
            double dy = (pose[1]*x + pose[5]*y - pose[9]) * metres;
            if (Math.abs(dy + lane.getFloorBelowCameraM()) > .05) continue;
            double dx = (pose[0]*x + pose[4]*y - pose[8]) * metres;
            double dz = (pose[2]*x + pose[6]*y - pose[10]) * metres;
            double forward = dx * fx + dz * fz;
            if (forward < .45 || forward > 3.5 || Math.abs(dz * fx - dx * fz) > .75) continue;
            floor[i] = true;
            if (i > w && i % w != 0 && floor[i-1] && floor[i-w] && floor[i-w-1] && ++cells == 8)
                return true;
        }
        return false;
    }

    // A separate state for each possible starting offset at this stride.
    // Each frame is seen once per stride, by exactly one such state.
    private static class Phase {
        final LowObstacleConfirmation low = new LowObstacleConfirmation();
        final SideInspectionTracker tracker = new SideInspectionTracker();
        final ApproachSpeedTrial original = new ApproachSpeedTrial();
        final ApproachSpeedTrial scaled = new ApproachSpeedTrial(true);

        void advance(StringBuilder row, long ns, float[] pose, boolean valid,
                     LaneObservation normal, LaneObservation longer) {
            var seen = tracker.observe(ns, ns, longer, low.observe(ns, longer.getLowObstacle()), pose, null);
            for (var trial : new ApproachSpeedTrial[]{original, scaled}) {
                var e = trial.observe(ns, pose, valid, normal, longer, null, null);
                boolean lowPair = seen != null && "low".equals(e.getKind());
                row.append(',').append(e.getReason()).append(',').append(e.getSpeedMps())
                    .append(',').append(e.getSeconds()).append(',').append(lowPair && e.admits(0, 0))
                    .append(',').append(lowPair && e.admits(2000, 1.5));
            }
        }
    }

    public static void main(String[] args) throws Exception {
        int[] strides = java.util.Arrays.stream(args[0].split(",")).mapToInt(Integer::parseInt).toArray();
        for (int i = 1; i < args.length; i++) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(args[i]))))) {
                run(in, strides);
            }
        }
    }

    static void run(DataInputStream in, int[] strides) throws Exception {
        int w = in.readInt(), h = in.readInt(), rgbW = in.readInt(), rgbH = in.readInt(), n = in.readInt();
        if (w != 128 || h != 96 || rgbW * h != rgbH * w || n <= 0)
            throw new IllegalArgumentException("Invalid capture dimensions or frame count");
        var states = new ArrayList<Phase[]>();
        for (int stride : strides) {
            Phase[] offsets = new Phase[stride];
            java.util.Arrays.setAll(offsets, i -> new Phase());
            states.add(offsets);
        }
        int[] depth = new int[w*h], confidence = new int[w*h];
        float[] pixels = new float[2*w*h], pose = new float[16];
        for (int i = 0; i < depth.length; i++) {
            pixels[2*i] = (2 * (i % w) + .5f) * rgbW / (2 * w) - .5f;
            pixels[2*i+1] = (2 * (i / w) + .5f) * rgbH / (2 * h) - .5f;
        }
        long last = -1;
        for (int j = 0; j < n; j++) {
            long us = in.readLong();
            if (us <= last) throw new IllegalArgumentException("Out-of-order samples");
            last = us;
            float[] focal = {in.readFloat(), in.readFloat()}, centre = {in.readFloat(), in.readFloat()};
            for (int i = 0; i < pose.length; i++) pose[i] = in.readFloat();
            for (int i = 0; i < depth.length; i++) depth[i] = in.readUnsignedShort();
            for (int i = 0; i < depth.length; i++) confidence[i] = in.readUnsignedByte();
            var normal = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, pixels, focal, centre, pose);
            var longer = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, pixels, focal, centre,
                pose, null, null, false, 2.5f);
            boolean valid = supported(w, depth, confidence, pixels, focal, centre, pose, normal);
            var patch = normal.getLowObstacle() != null ? normal.getLowObstacle() : longer.getLowObstacle();
            Float range = normal.getNearRangeM();
            if (range == null && normal.getLowObstacle() != null) range = normal.getLowObstacle().getNearRangeM();
            var row = new StringBuilder().append(j).append(',').append(us).append(',').append(normal.getState())
                .append(',').append(range).append(',').append(valid)
                .append(',').append(patch == null ? null : patch.getWorldX())
                .append(',').append(patch == null ? null : patch.getWorldZ())
                .append(',').append(normal.getLowObstacle() != null);
            for (Phase[] offsets : states)
                offsets[j % offsets.length].advance(row, us * 1000L + 1, pose, valid, normal, longer);
            System.out.println(row);
        }
        if (in.read() != -1) throw new IllegalArgumentException("Trailing samples");
    }
}
