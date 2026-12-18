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
    private static final boolean renewal = Boolean.getBoolean("bagdar.renewal");
    private static final String approach = System.getProperty("bagdar.approach", "");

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
        final long warningNs, followupNs;
        final boolean traceEvidence;
        long done;

        Stream() { this(false); }

        Stream(boolean holdUnknown) { this(holdUnknown, false, false, 1500, 1500); }

        Stream(boolean holdUnknown, boolean forecast, boolean finish, int warningMs, int followupMs) {
            this(holdUnknown, forecast, finish, warningMs, followupMs, false);
        }

        Stream(boolean holdUnknown, boolean forecast, boolean finish, int warningMs, int followupMs,
               boolean waitForSupport) {
            warningNs = warningMs * 1_000_000L;
            followupNs = followupMs * 1_000_000L;
            sequence = new SideCheckSequence(holdUnknown, forecast ? followupNs : null, finish, waitForSupport);
            traceEvidence = renewal && finish && !waitForSupport;
        }

        String advance(long ns, LaneObservation lane, SideInspection inspection) {
            if (sequence.getCue() != null && ns >= done) sequence.finished();
            var previous = sequence.getCue();
            var cue = sequence.update(new LiveDepthReading(lane, ns, ns, ns, inspection), ns);
            if (cue == null || cue == previous) return "-";
            done = ns + (cue == InspectionCue.WARNING ? warningNs : followupNs);
            return cue.toString();
        }

        String timed(long ns, LaneObservation lane, SideInspection inspection, boolean sustained, boolean start) {
            boolean speaking = sequence.getCue() != null && ns < done;
            boolean first = sequence.getAwaitingFirstWarning();
            boolean allowed = sustained || (start && first);
            String request = advance(ns, lane, allowed ? inspection : null);
            String event = speaking && sequence.getCue() == null ? "CANCEL" : request;
            if (!traceEvidence) return event;
            // Trace the control's actual input. A visible lane range alone does not
            // reset the renewal clock. A start-only cue cannot sustain an episode.
            String evidence = inspection == null ? "-" :
                allowed ? (first ? "first" : "accepted") : (start ? "start_only" : "-");
            return event + "," + evidence;
        }
    }

    // Reuse each measurement across independent timing trials. Output order
    // for each pair is immediate, original hold, selective hold, finish on rearm.
    record Timing(int warning, int followup) {}
    static java.util.List<Timing> speechTimings() {
        var result = new java.util.ArrayList<Timing>();
        String timings = System.getProperty("bagdar.speech", "");
        if (timings.isEmpty()) return result;
        for (String pair : timings.split(",")) {
            String[] parts = pair.split(":");
            result.add(new Timing(Integer.parseInt(parts[0]), Integer.parseInt(parts[1])));
        }
        return result;
    }

    static java.util.List<Stream> speechTrials() {
        var trials = new java.util.ArrayList<Stream>();
        for (var timing : speechTimings()) {
            int warning = timing.warning(), followup = timing.followup();
            trials.add(new Stream(false, false, false, warning, followup));
            trials.add(new Stream(true, false, false, warning, followup));
            trials.add(new Stream(true, true, false, warning, followup));
            trials.add(new Stream(true, true, true, warning, followup));
            if (renewal) trials.add(new Stream(true, true, true, warning, followup, true));
        }
        return trials;
    }

    static String counts(PatchCounts patch) {
        return patch == null ? "-,-,-" :
            patch.getObstacles() + "," + patch.getFloorCells() + "," + patch.getRayMask();
    }

    // Extra geometry can only start an episode. Each policy keeps its own
    // warning state and follows the same speech schedules as the control.
    private static class ApproachStreams {
        final ApproachSpeedTrial estimator = new ApproachSpeedTrial();
        final LowObstacleConfirmation low = new LowObstacleConfirmation();
        final SideInspectionTracker tracker = new SideInspectionTracker();
        record Rule(int horizonMs, double remainingM) {}
        final Rule[] rules = java.util.Arrays.stream(approach.split(",")).map(item -> {
            String[] pair = item.split(":");
            return new Rule(Integer.parseInt(pair[0]), Double.parseDouble(pair[1]));
        }).toArray(Rule[]::new);
        final Stream[] streams = speechTimings().stream().flatMap(t -> java.util.Arrays.stream(rules)
            .map(rule -> new Stream(true, true, true, t.warning(), t.followup(), true))).toArray(Stream[]::new);

        String advance(long ns, float[] pose, String[] input, LaneObservation normal, LaneObservation longer,
                       SideInspection inspection, boolean sustained, boolean starts) {
            var estimate = estimator.observe(ns, pose, input[2].equals("1"), normal, longer,
                input[3].equals("-") ? null : Float.valueOf(input[3]),
                input[4].equals("-") ? null : Float.valueOf(input[4]));
            var extra = tracker.observe(ns, ns, longer, low.observe(ns, longer.getLowObstacle()), pose, null);
            // A separate replay compares moving only the first low-obstacle
            // speech request. Export the observed patch, including between gates.
            var patch = normal.getLowObstacle() != null ? normal.getLowObstacle() : longer.getLowObstacle();
            var fields = new StringBuilder().append(',').append(estimate.getReason())
                .append(',').append(estimate.getSpeedMps()).append(',').append(estimate.getKind())
                .append(',').append(estimate.getX()).append(',').append(estimate.getZ())
                .append(',').append(estimate.getSeconds())
                .append(',').append(patch == null ? null : patch.getWorldX())
                .append(',').append(patch == null ? null : patch.getWorldZ())
                .append(',').append(normal.getLowObstacle() != null)
                .append(',').append(extra != null && "low".equals(estimate.getKind()) && estimate.admits(0, 0))
                .append(',').append(extra != null && "low".equals(estimate.getKind()) && estimate.admits(2000, 1.5));
            for (int i = 0; i < streams.length; i++) {
                var stream = streams[i];
                var rule = rules[i % rules.length];
                boolean early = extra != null && stream.sequence.getAwaitingFirstWarning() &&
                    estimate.admits(rule.horizonMs(), rule.remainingM());
                String request = early ? stream.timed(ns, longer, extra, false, true) :
                    stream.timed(ns, normal, inspection, sustained, starts);
                if (early && !request.equals("WARNING")) throw new IllegalStateException("Unpaired preview");
                fields.append(',').append(request).append(',').append(early);
            }
            return fields.toString();
        }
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
        var timings = speechTrials();
        var speeds = approach.isEmpty() ? null : new ApproachStreams();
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
                if (input.length != (speeds == null ? 2 : 5) || Long.parseLong(input[0]) != ns / 1000L)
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
                var timingColumns = new StringBuilder();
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
                    for (var stream : timings) {
                        timingColumns.append(',').append(stream.timed(ns, lane, inspection, corroborated || bridge, starts));
                    }
                    if (speeds != null) {
                        var longer = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, pixels, focal, centre,
                            pose, null, null, false, 2.5f);
                        timingColumns.append(speeds.advance(ns, pose, input, lane, longer, inspection,
                            corroborated || bridge, starts));
                    }
                    row += "," + matched.advance(ns, lane, corroborated ? inspection : null) + "," +
                        protectedMatch.advance(ns, lane, corroborated || decision.getClose() ? inspection : null) + "," +
                        recentMatch.advance(ns, lane, corroborated || bridge ? inspection : null) + "," +
                        withPatch.advance(ns, lane, corroborated || bridge || decision.getRaisedPatch() ?
                            inspection : null) + "," +
                        earlyPatch.advance(ns, lane, corroborated || bridge || early ? inspection : null) + "," + bridge;
                }
                row += "," + decision.getRaisedPatch();
                if (held != null) row += "," + held;
                if (!timings.isEmpty()) row += timingColumns.toString();
            }
            System.out.println(row);
        }
        if (in.read() != -1) throw new IllegalArgumentException("Trailing samples");
    }
}
