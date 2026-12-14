import com.example.bagdar.capture.LiveDepthLane;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.nio.file.Files;
import java.nio.file.Path;

/** One stateless Kotlin measurement per selected frame. Confirmation runs after Dart admission. */
class LidarSamples {
    public static void main(String[] files) throws Exception {
        for (String name : files) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(name))))) {
                int w = in.readInt(), h = in.readInt(), rgbW = in.readInt(), rgbH = in.readInt();
                int count = in.readInt();
                if (w != 128 || h != 96 || rgbW * h != rgbH * w || count < 1) {
                    throw new IllegalArgumentException("Invalid Stray Scanner dimensions or frame count");
                }
                int[] depth = new int[w * h], confidence = new int[w * h];
                float[] uv = new float[2 * w * h], pose = new float[16];
                var heading = new StrayLowObstacleBenchmark.HeadingComparison(true,
                    StrayLowObstacleBenchmark.ShortHeading.INDEPENDENT_FITS);
                // Centres of the original even-numbered depth pixels, in native RGB axes.
                for (int i = 0; i < depth.length; i++) {
                    uv[2 * i] = (2 * (i % w) + 0.5f) * rgbW / (2 * w) - 0.5f;
                    uv[2 * i + 1] = (2 * (i / w) + 0.5f) * rgbH / (2 * h) - 0.5f;
                }
                for (int j = 0; j < count; j++) {
                    long us = in.readLong();
                    float[] focal = {in.readFloat(), in.readFloat()};
                    float[] centre = {in.readFloat(), in.readFloat()};
                    for (int i = 0; i < pose.length; i++) pose[i] = in.readFloat();
                    for (int i = 0; i < depth.length; i++) depth[i] = in.readUnsignedShort();
                    for (int i = 0; i < depth.length; i++) confidence[i] = in.readUnsignedByte();
                    var obs = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, uv, focal, centre, pose);
                    var low = obs.getLowObstacle();
                    // Estimate travel on Core depth ticks only. Intermediate measurements
                    // are reserved for the separate camera-rate diagnostic.
                    float[] direction = null;
                    if (j % 2 == 0) {
                        direction = heading.observePosition(us * 1000L + 1, pose[12], pose[14]);
                        if (direction == null) direction = heading.shortDirectionFromIndependentFits();
                    }
                    boolean inTravel = low != null && direction != null &&
                        LiveDepthLane.INSTANCE.containsLowSupport(low, pose[12], pose[14], direction);
                    String patch = low == null ? "null" :
                        "[" + low.getWorldX() + "," + low.getWorldZ() + "," + low.getNearRangeM() + "]";
                    System.out.println("{\"t_us\":" + us + ",\"state\":\"" + obs.getState() +
                        "\",\"reason\":\"" + obs.getReason() + "\",\"coverage\":" + obs.getValidFraction() +
                        ",\"floor_m\":" + obs.getFloorBelowCameraM() + ",\"cells\":" + obs.getSupportedCells() +
                        ",\"range_m\":" + obs.getNearRangeM() + ",\"low_xzr\":" + patch +
                        ",\"heading_known\":" + (direction != null) + ",\"low_in_travel\":" + inTravel + "}");
                }
                if (in.read() != -1) throw new IllegalArgumentException("Unexpected trailing frame");
            }
        }
    }
}
