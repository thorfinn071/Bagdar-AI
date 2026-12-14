import com.example.bagdar.capture.*;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.nio.file.Files;
import java.nio.file.Path;

/** Development only. Feed the Research worker and speech policy indexed depth samples. */
class SideCheckReplay {
    private static final boolean audit = Boolean.getBoolean("bagdar.audit");
    // Appends one column after the existing ones. Off by default to keep frozen traces.
    private static final boolean hold = Boolean.getBoolean("bagdar.hold");

    public static void main(String[] files) throws Exception {
        for (String file : files) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(file))))) {
                replay(in, audit ? Files.readAllLines(Path.of(file + ".support")) : null);
            }
        }
    }

    // Same simulated speech duration and sequence for each hypothesis. A withheld
    // positive retains its lane state, so it never counts as observed absence.
    private static class Stream {
        final SideCheckSequence sequence;
        long done;

        Stream() { this(false); }

        Stream(boolean holdUnknown) { sequence = new SideCheckSequence(holdUnknown); }

        String advance(long ns, LaneObservation lane, SideInspection inspection) {
            if (sequence.getCue() != null && ns >= done) sequence.finished();
            var previous = sequence.getCue();
            var cue = sequence.update(new LiveDepthReading(lane, ns, ns, ns, inspection), ns);
            if (cue == null || cue == previous) return "-";
            done = ns + 1_500_000_000L;
            return cue.toString();
        }
    }

    static String counts(PatchCounts patch) {
        return patch == null ? "-,-,-" :
            patch.getObstacles() + "," + patch.getFloorCells() + "," + patch.getRayMask();
    }

    static void replay(DataInputStream in, java.util.List<String> support) throws Exception {
        int w = in.readInt(), h = in.readInt(), rgbW = in.readInt(), rgbH = in.readInt();
        int count = in.readInt();
        if (w != 128 || h != 96 || rgbW * h != rgbH * w || count <= 0) {
            throw new IllegalArgumentException("Unexpected input layout");
        }
        var low = new LowObstacleConfirmation();
        var tracker = new SideInspectionTracker();
        if (audit && support.size() != count) throw new IllegalArgumentException("Missing support");
        var control = new Stream();
        var trial = new ForwardWarningTrial();
        var paired = new Stream();
        var centred = new Stream();
        var protectedDepth = new Stream();
        var profileDepth = new Stream();
        var matched = new Stream();
        var protectedMatch = new Stream();
        var recent = new RecentCentreStop();
        var recentMatch = new Stream();
        var withPatch = new Stream();
        var earlyPatch = new Stream();
        var earlyHold = new Stream(true);
        int[] depth = new int[w * h], confidence = new int[w * h];
        float[] pixels = new float[2 * w * h], pose = new float[16];
        for (int i = 0; i < depth.length; i++) {
            pixels[2 * i] = (2 * (i % w) + 0.5f) * rgbW / (2 * w) - 0.5f;
            pixels[2 * i + 1] = (2 * (i / w) + 0.5f) * rgbH / (2 * h) - 0.5f;
        }
        long last = 0;
        for (int j = 0; j < count; j++) {
            long ns = in.readLong() * 1000L + 1;
            if (ns <= last) throw new IllegalArgumentException("Frame order changed");
            last = ns;
            float[] focal = {in.readFloat(), in.readFloat()};
            float[] centre = {in.readFloat(), in.readFloat()};
            for (int i = 0; i < pose.length; i++) pose[i] = in.readFloat();
            for (int i = 0; i < depth.length; i++) depth[i] = in.readUnsignedShort();
            for (int i = 0; i < depth.length; i++) confidence[i] = in.readUnsignedByte();
            var lane = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, pixels, focal, centre, pose);
            boolean confirmed = low.observe(ns, lane.getLowObstacle());
            Float range = lane.getNearRangeM();
            if (range == null && lane.getLowObstacle() != null) range = lane.getLowObstacle().getNearRangeM();
            var trace = audit ? new PatchTrace() : null;
            var patch = range == null || lane.getFloorBelowCameraM() == null ? null :
                FloorSideCheck.INSTANCE.compare(range, lane.getFloorBelowCameraM(), depth, confidence,
                    pixels, focal, centre, pose, trace);
            var inspection = tracker.observe(ns, ns, lane, confirmed, pose, patch);
            String cue = control.advance(ns, lane, inspection);
            String row = (ns / 1000L) + "," + lane.getState() + "," +
                (inspection != null ? "ahead" : "-") + "," +
                (patch == null ? "-" : patch.getLeft() + "/" + patch.getRight()) + "," +
                (inspection == null ? "-" : inspection.getSide()) + "," + cue;
            if (audit) {
                String[] input = support.get(j).split(",");
                if (input.length != 2 || Long.parseLong(input[0]) != ns / 1000L)
                    throw new IllegalArgumentException("Misaligned support");
                var decision = trial.observe(ns, lane, confirmed, pose, w, depth, confidence, pixels, focal, centre);
                boolean corroborated = switch (input[1]) {
                    case "chair" -> lane.getState() == LaneState.OBSTACLE;
                    case "low" -> confirmed;
                    case "core", "centre_stop" -> inspection != null;
                    case "-", "unsampled", "first_low", "first_chair" -> false;
                    default -> throw new IllegalArgumentException("Invalid evidence");
                };
                row += "," + lane.getReason() + "," + range + "," + trace.getResult() + "," +
                    counts(trace.getLeft()) + "," + counts(trace.getRight()) + "," +
                    (inspection == null ? "-" : inspection.getEpisodeNs()) + "," +
                    decision.getHeading() + "," + decision.getReason() + "," + input[1] + "," +
                    paired.advance(ns, lane, decision.getPaired() ? inspection : null) + "," +
                    centred.advance(ns, lane, decision.getCentred() ? inspection : null) + "," +
                    protectedDepth.advance(ns, lane, decision.getCentred() || decision.getClose() ? inspection : null) + "," +
                    profileDepth.advance(ns, lane, decision.getClose() || decision.getRaisedPatch() ||
                        (confirmed && decision.getCentred()) ? inspection : null);
                String held = null;
                if (!input[1].equals("unsampled")) {
                    boolean bridge = recent.observe(ns, pose, j % 2 == 0, input[1].equals("centre_stop"),
                        inspection != null);
                    // Additional evidence can start an episode but cannot
                    // keep an earlier warning alive and postpone a reminder.
                    boolean extraLow = input[1].equals("first_low") && confirmed;
                    boolean extraChair = input[1].equals("first_chair") && lane.getState() == LaneState.OBSTACLE;
                    boolean starts = decision.getRaisedPatch() || extraLow || extraChair;
                    boolean early = starts && earlyPatch.sequence.getAwaitingFirstWarning();
                    // Same evidence as early_patch. Only the side-unknown follow-up may wait.
                    if (hold) held = earlyHold.advance(ns, lane, corroborated || bridge ||
                        (starts && earlyHold.sequence.getAwaitingFirstWarning()) ? inspection : null);
                    row += "," + matched.advance(ns, lane, corroborated ? inspection : null) + "," +
                        protectedMatch.advance(ns, lane, corroborated || decision.getClose() ? inspection : null) + "," +
                        recentMatch.advance(ns, lane, corroborated || bridge ? inspection : null) + "," +
                        withPatch.advance(ns, lane, corroborated || bridge || decision.getRaisedPatch() ?
                            inspection : null) + "," +
                        earlyPatch.advance(ns, lane, corroborated || bridge || early ? inspection : null) + "," + bridge;
                }
                row += "," + decision.getRaisedPatch();
                if (held != null) row += "," + held;
            }
            System.out.println(row);
        }
        if (in.read() != -1) throw new IllegalArgumentException("Trailing samples");
    }
}
