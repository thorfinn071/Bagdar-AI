import com.example.bagdar.capture.LaneObservation;
import com.example.bagdar.capture.LaneState;
import com.example.bagdar.capture.LiveDepthLane;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayDeque;

/** Development replay only. Fit translation before looking for patches, so
 * an off-axis phone does not crop the walking lane out of the depth search. */
class TrajectoryLane {
    record Pose(long us, double x, double z, double fx, double fz) {}
    final ArrayDeque<Pose> history = new ArrayDeque<>();

    float[] direction(long us, float[] m) {
        double axis = Math.hypot(m[8], m[10]);
        if (us < 0 || !(axis >= .1 && axis <= 1.001) ||
                !Float.isFinite(m[12]) || !Float.isFinite(m[14])) {
            history.clear();
            return null;
        }
        var now = new Pose(us, m[12], m[14], -m[8]/axis, -m[10]/axis);
        var last = history.peekLast();
        if (last != null && (us <= last.us || us - last.us >= 250_000 ||
                Math.hypot(now.x-last.x, now.z-last.z) > .50 ||
                now.fx*last.fx + now.fz*last.fz < Math.cos(Math.toRadians(20)))) {
            history.clear();
        }
        history.add(now);
        while (us - history.getFirst().us > 1_600_000) history.removeFirst();
        var start = history.getFirst();
        if (us - start.us < 800_000 || history.size() < 5) return null;

        // Fit x and z against actual pose times. Translation over a longer
        // window is less sensitive to the phone swinging through a step.
        double mean = 0, vx = 0, vz = 0;
        for (Pose p : history) mean += p.us - us;
        mean /= history.size();
        for (Pose p : history) {
            double t = (p.us - us) - mean;
            vx += (p.x - now.x) * t;
            vz += (p.z - now.z) * t;
        }
        double length = Math.hypot(vx, vz);
        if (!(length > 0)) return null;
        double x = vx/length, z = vz/length;
        if ((now.x-start.x)*x + (now.z-start.z)*z < .30 ||
                (now.x-last.x)*x + (now.z-last.z)*z < .01) return null;
        for (Pose p : history) {
            if (p.fx*x + p.fz*z < Math.cos(Math.toRadians(30)) ||
                    Math.abs((now.x-p.x)*z - (now.z-p.z)*x) > .12) return null;
        }
        return new float[]{(float)x, (float)z};
    }

    // Pose is a separate input on the camera clock. Only valid, admitted
    // depth ticks can contribute patch evidence in the policy replay.
    static void replay(DataInputStream in) throws Exception {
        int w = in.readInt(), h = in.readInt(), rw = in.readInt(), rh = in.readInt(), n = in.readInt();
        if (w != 128 || h != 96 || rw*h != rh*w || n <= 0)
            throw new IllegalArgumentException("Invalid capture layout");
        var fit = new TrajectoryLane();
        int[] depth = new int[w*h], confidence = new int[w*h];
        float[] uv = new float[2*w*h], pose = new float[16];
        for (int i = 0; i < depth.length; i++) {
            uv[2*i] = (2 * (i % w) + .5f) * rw / (2 * w) - .5f;
            uv[2*i+1] = (2 * (i / w) + .5f) * rh / (2 * h) - .5f;
        }
        for (int i = 0; i < n; i++) {
            if (i % 6 != 0) {
                in.skipNBytes(88L + 3L*w*h);
                continue;
            }
            long us = in.readLong();
            float[] focal = {in.readFloat(), in.readFloat()}, centre = {in.readFloat(), in.readFloat()};
            for (int j = 0; j < 16; j++) pose[j] = in.readFloat();
            for (int j = 0; j < depth.length; j++) depth[j] = in.readUnsignedShort();
            for (int j = 0; j < confidence.length; j++) confidence[j] = in.readUnsignedByte();
            float[] direction = fit.direction(us, pose);
            String result = i + "," + us;
            if (direction != null) {
                LaneObservation lane = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence,
                    uv, focal, centre, pose, null, direction, false, 2.5f);
                var low = lane.getLowObstacle();
                if (lane.getState() == LaneState.NO_OBSERVATION && low != null &&
                        DepthCadence.supported(w, depth, confidence, uv, focal, centre, pose, lane)) {
                    double side = (low.getWorldX()-pose[12])*direction[1] -
                                  (low.getWorldZ()-pose[14])*direction[0];
                    double optical = ((low.getWorldX()-pose[12])*pose[10] -
                                      (low.getWorldZ()-pose[14])*pose[8]) / Math.hypot(pose[8], pose[10]);
                    result += "," + low.getWorldX() + "," + low.getWorldZ() + "," +
                        low.getNearRangeM() + "," + side + "," + low.getSupportedCells() + "," + optical;
                }
            }
            System.out.println(result);
        }
        if (in.read() != -1) throw new IllegalArgumentException("Trailing capture data");
    }

    public static void main(String[] files) throws Exception {
        for (String name : files) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(name))))) {
                replay(in);
            }
        }
    }
}
