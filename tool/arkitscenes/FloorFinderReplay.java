import com.example.bagdar.capture.FloorEstimate;
import com.example.bagdar.capture.LaneObservation;
import com.example.bagdar.capture.LaneState;
import com.example.bagdar.capture.LiveDepthLane;
import com.example.bagdar.capture.LiveFloorFinder;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * LidarSamples and TrajectoryLane in one pass over 10 Hz readings, with the floor chosen by
 * LiveFloorFinder. With "current" as the first argument the lane keeps its own floor, and the output
 * must equal the two original drivers. Each line is the LidarSamples JSON, a tab, then the
 * TrajectoryLane columns.
 */
class FloorFinderReplay {
    static final LiveDepthLane LANE = LiveDepthLane.INSTANCE;

    public static void main(String[] args) throws Exception {
        boolean current = args[0].equals("current");
        if (!current && !args[0].equals("finder")) throw new IllegalArgumentException("Expected current or finder");
        for (int file = 1; file < args.length; file++) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(args[file]))))) {
                replay(in, current);
            }
        }
    }

    static void replay(DataInputStream in, boolean current) throws Exception {
        int w = in.readInt(), h = in.readInt(), rgbW = in.readInt(), rgbH = in.readInt(), count = in.readInt();
        if (w != 128 || h != 96 || rgbW * h != rgbH * w || count < 1) {
            throw new IllegalArgumentException("Invalid dimensions or frame count");
        }
        int[] depth = new int[w * h], confidence = new int[w * h];
        float[] uv = new float[2 * w * h], pose = new float[16];
        for (int i = 0; i < depth.length; i++) {
            uv[2 * i] = (2 * (i % w) + 0.5f) * rgbW / (2 * w) - 0.5f;
            uv[2 * i + 1] = (2 * (i / w) + 0.5f) * rgbH / (2 * h) - 0.5f;
        }
        var heading = new StrayLowObstacleBenchmark.HeadingComparison(true,
            StrayLowObstacleBenchmark.ShortHeading.INDEPENDENT_FITS);
        var fit = new TrajectoryLane();
        var finder = new LiveFloorFinder();
        for (int j = 0; j < count; j++) {
            long us = in.readLong();
            float[] focal = {in.readFloat(), in.readFloat()}, centre = {in.readFloat(), in.readFloat()};
            for (int i = 0; i < pose.length; i++) pose[i] = in.readFloat();
            for (int i = 0; i < depth.length; i++) depth[i] = in.readUnsignedShort();
            for (int i = 0; i < depth.length; i++) confidence[i] = in.readUnsignedByte();

            var obs = LANE.observe(w, h, depth, confidence, uv, focal, centre, pose);
            FloorEstimate floor = null;
            boolean unresolved = false;
            if (!current) {
                floor = finder.choose(us * 1000L + 1, w, h, depth, confidence, uv, focal, centre, pose,
                    obs.getFloorBelowCameraM());
                if (floor != null) {
                    obs = LANE.observe(w, h, depth, confidence, uv, focal, centre, pose, null, null, false, 2f, null, floor);
                } else if (obs.getFloorBelowCameraM() != null) {
                    unresolved = true;
                    obs = LANE.unavailable("floor_unresolved");
                }
            }
            var low = obs.getLowObstacle();
            float[] direction = null;
            if (j % 2 == 0) {
                direction = heading.observePosition(us * 1000L + 1, pose[12], pose[14]);
                if (direction == null) direction = heading.shortDirectionFromIndependentFits();
            }
            boolean inTravel = low != null && direction != null &&
                LANE.containsLowSupport(low, pose[12], pose[14], direction);
            String patch = low == null ? "null" :
                "[" + low.getWorldX() + "," + low.getWorldZ() + "," + low.getNearRangeM() + "]";
            String sample = "{\"t_us\":" + us + ",\"state\":\"" + obs.getState() +
                "\",\"reason\":\"" + obs.getReason() + "\",\"coverage\":" + obs.getValidFraction() +
                ",\"floor_m\":" + obs.getFloorBelowCameraM() + ",\"cells\":" + obs.getSupportedCells() +
                ",\"range_m\":" + obs.getNearRangeM() + ",\"low_xzr\":" + patch +
                ",\"heading_known\":" + (direction != null) + ",\"low_in_travel\":" + inTravel;
            if (!current) sample += ",\"floor_seen\":" + (floor != null && floor.getSeenNow());

            String travel = "";
            float[] ahead = fit.direction(us, pose);
            if (ahead != null && !unresolved) {
                LaneObservation lane = LANE.observe(w, h, depth, confidence, uv, focal, centre, pose,
                    null, ahead, false, 2.5f, null, floor);
                var near = lane.getLowObstacle();
                if (lane.getState() == LaneState.NO_OBSERVATION && near != null &&
                        DepthCadence.supported(w, depth, confidence, uv, focal, centre, pose, lane)) {
                    double side = (near.getWorldX() - pose[12]) * ahead[1] - (near.getWorldZ() - pose[14]) * ahead[0];
                    double optical = ((near.getWorldX() - pose[12]) * pose[10] -
                        (near.getWorldZ() - pose[14]) * pose[8]) / Math.hypot(pose[8], pose[10]);
                    travel = near.getWorldX() + "," + near.getWorldZ() + "," + near.getNearRangeM() + "," + side +
                        "," + near.getSupportedCells() + "," + optical;
                }
            }
            System.out.println(sample + "}\t" + travel);
        }
        if (in.read() != -1) throw new IllegalArgumentException("Unexpected trailing frame");
    }
}
