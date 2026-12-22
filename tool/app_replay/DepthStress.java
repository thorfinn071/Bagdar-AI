import com.example.bagdar.capture.*;
import java.io.*;
import java.nio.file.Files;
import java.nio.file.Path;

/** Desktop only. Recompute confirmation and speech separately for each input schedule. */
class DepthStress {
    static final boolean PRIORITY = Boolean.getBoolean("bagdar.priority");
    static final boolean SPEECH = Boolean.getBoolean("bagdar.trackedSpeech");
    static final boolean TRACKING = SPEECH || Boolean.getBoolean("bagdar.tracking");
    static final long PHRASE_NS = 1_500_000_000L;
    static final long WARNING_NS = SPEECH ? Long.getLong("bagdar.warningMs", 1500L) * 1_000_000L : PHRASE_NS;
    static final long SECOND_NS = Long.getLong("bagdar.secondMs", WARNING_NS / 1_000_000L) * 1_000_000L;
    static final boolean KEEP_FOLLOW_UP = Boolean.getBoolean("bagdar.keepFollowUp");
    static final LaneObservation MISSING = LiveDepthLane.INSTANCE.unavailable("injected_gap");
    // Replay only. An injected depth fault leaves the separate pose stream intact.
    // With this flag the forward trial keeps its heading history through the gap.
    // The pose-only lane carries no range, patch or support and cannot warn.
    static final boolean POSE_ACROSS_GAPS = Boolean.getBoolean("bagdar.poseAcrossGaps");
    static final LaneObservation POSE_ONLY =
        new LaneObservation(LaneState.NO_OBSERVATION, "pose_only_depth_gap", null, null, 0, null, false, null);
    // Replay only. Each schedule gets support labels rebuilt from the depth it admitted,
    // read from <capture>.fault.plan: one label per schedule after the trial costs.
    static final boolean FAULT_LABELS = Boolean.getBoolean("bagdar.faultLabels");

    record Sample(float[] pose, LaneObservation normal, LaneObservation longer, boolean floor,
                  FloorComparison comparison, int[] depth, int[] confidence, float[] uv,
                  float[] focal, float[] centre) {}

    static class Trial {
        final ApproachSpeedTrial motion = new ApproachSpeedTrial(true);
        final LowObstacleConfirmation far = new LowObstacleConfirmation(), near = new LowObstacleConfirmation();
        final SideInspectionTracker extended = new SideInspectionTracker(), ordinary = new SideInspectionTracker();
        final ForwardWarningTrial forward = new ForwardWarningTrial();
        final RecentCentreStop recent = new RecentCentreStop();
        final SideCheckSequence sequence = new SideCheckSequence(true, PHRASE_NS, true, true);
        long done;
        final ObstacleTracker tracker = TRACKING ? new ObstacleTracker() : null;
        boolean fresh, supportedLow;
        LiveDepthReading ordinaryInput;
        boolean ordinaryWarning;
        final ObstacleTracker speechTracker = SPEECH ? new ObstacleTracker() : null;
        final TrackedWarningTrial[] policies = SPEECH ? java.util.Arrays.stream(InterruptionPolicy.values())
            .map(p -> new TrackedWarningTrial(p, WARNING_NS, PHRASE_NS, SECOND_NS, KEEP_FOLLOW_UP))
            .toArray(TrackedWarningTrial[]::new) : null;

        String track(long us, LowFootprint patch) {
            var result = tracker.observe(us * 1000L + 1, patch);
            String trace = result.getAssociation() + "," + result.getId() + "," + supportedLow;
            if (!SPEECH || ordinaryInput == null) return trace;
            // This second tracker sees only the ordinary worker's selected low face.
            var ordinaryPatch = ordinaryInput.getObservation().getLowObstacle() == null ? null : patch;
            var id = speechTracker.observe(ordinaryInput.getSourceNs(), ordinaryPatch);
            var out = new StringBuilder(trace).append('~').append(id.getAssociation()).append(',').append(id.getId());
            for (var policy : policies) {
                var change = policy.update(ordinaryInput, id, ordinaryInput.getDecidedNs(), ordinaryWarning);
                out.append(';');
                if (change == null) out.append('-');
                else out.append(change.getShortWarning() ? "SHORT" :
                        change.getStarted() == null ? "CANCEL" : change.getStarted().toString())
                    .append(',').append(change.getInterrupted() == null ? "-" : change.getInterrupted().toString())
                    .append(',').append(change.getSeparateObstacle());
            }
            return out.toString();
        }

        String update(Sample s, int frame, long us, String support, int delayUs, boolean previewOnly) {
            // -2 is a skipped input. -1 publishes explicit unavailability.
            fresh = supportedLow = false;
            ordinaryInput = null;
            if (delayUs == -2) return "";
            long ns = us * 1000L + 1, now = ns + Math.max(0, delayUs) * 1000L;
            boolean valid = delayUs >= 0 &&
                new LiveDepthReading(s.normal, ns, ns, now, null).currentAt(now) != null;
            var lane = valid ? s.normal : MISSING;
            fresh = valid;
            var longer = valid ? s.longer : MISSING;
            String reason = "ordinary";
            boolean preview = false;
            if (s.longer != null) {
                var estimate = motion.observe(ns, s.pose, valid && s.floor, lane, longer, null, null);
                var extra = extended.observe(ns, ns, longer, far.observe(ns, longer.getLowObstacle()), s.pose, null);
                reason = estimate.getReason();
                preview = extra != null && "low".equals(estimate.getKind()) && estimate.admits(0, 0);
            }
            String event = "-";
            if (!previewOnly && frame % 6 == 0) {
                boolean confirmed = near.observe(ns, lane.getLowObstacle());
                var inspection = ordinary.observe(ns, ns, lane, confirmed, s.pose, valid ? s.comparison : null);
                var heading = valid || !POSE_ACROSS_GAPS ? lane : POSE_ONLY;
                boolean raised = s.depth != null && forward.observe(ns, heading, confirmed, s.pose, 128,
                    s.depth, s.confidence, s.uv, s.focal, s.centre).getRaisedPatch();
                if (!valid && raised) throw new IllegalStateException("Pose-only tick raised a patch");
                boolean steady = switch (support) {
                    case "chair" -> lane.getState() == LaneState.OBSTACLE;
                    case "low" -> confirmed;
                    case "core", "centre_stop" -> inspection != null;
                    case "-", "first_low", "first_chair" -> false;
                    default -> throw new IllegalArgumentException("Unexpected support " + support);
                };
                boolean bridge = recent.observe(ns, s.pose, frame % 12 == 0,
                    valid && support.equals("centre_stop"), inspection != null);
                boolean start = raised || (support.equals("first_low") && confirmed) ||
                    (support.equals("first_chair") && lane.getState() == LaneState.OBSTACLE);
                if (sequence.getCue() != null && now >= done) sequence.finished();
                var prior = sequence.getCue();
                boolean allow = steady || bridge || (start && sequence.getAwaitingFirstWarning());
                supportedLow = allow && inspection != null && confirmed && valid;
                var reading = new LiveDepthReading(lane, ns, ns, now, allow ? inspection : null);
                if (SPEECH) ordinaryInput = reading;
                var cue = sequence.update(reading, now);
                if (prior != null && cue == null) event = "CANCEL";
                if (cue != null && prior != cue) {
                    event = cue.toString();
                    done = now + (cue == InspectionCue.WARNING ? WARNING_NS : PHRASE_NS);
                }
                ordinaryWarning = event.equals("WARNING");
            }
            var patch = lane.getLowObstacle();
            if (patch == null && longer != null) patch = longer.getLowObstacle();
            Float range = lane.getNearRangeM();
            if (range == null && lane.getLowObstacle() != null) range = lane.getLowObstacle().getNearRangeM();
            if (!valid && (event.equals("WARNING") || preview))
                throw new IllegalStateException("Invalid sample supplied a warning");
            return lane.getState() + "," + range + "," + (patch == null ? null : patch.getWorldX()) +
                "," + (patch == null ? null : patch.getWorldZ()) + "," + (lane.getLowObstacle() != null) +
                "," + reason + "," + preview + "," + event;
        }
    }

    static void recorded(DataInputStream in, BufferedReader plan) throws Exception {
        int w = in.readInt(), h = in.readInt(), rw = in.readInt(), rh = in.readInt(), count = in.readInt();
        if (w != 128 || h != 96 || rw * h != rh * w || count <= 0)
            throw new IllegalArgumentException("Unsupported capture layout");
        Trial[] trials = new Trial[Integer.parseInt(plan.readLine())];
        if (TRACKING && !PRIORITY) throw new IllegalArgumentException("Tracking requires priority admission");
        if (PRIORITY && trials.length % 3 != 0) throw new IllegalArgumentException("Expected trial triples");
        if (FAULT_LABELS && !PRIORITY) throw new IllegalArgumentException("Schedule labels require priority admission");
        int labels = FAULT_LABELS ? trials.length / 3 : 0;
        java.util.Arrays.setAll(trials, i -> new Trial());
        float[] uv = new float[2*w*h], pose = new float[16];
        for (int i = 0; i < w*h; i++) {
            uv[2*i] = (2 * (i % w) + .5f) * rw / (2 * w) - .5f;
            uv[2*i+1] = (2 * (i / w) + .5f) * rh / (2 * h) - .5f;
        }
        int[] depth = new int[w*h], confidence = new int[w*h];
        for (int j = 0; j < count; j++) {
            if (j % 2 != 0 || j > (count - 1) / 6 * 6) {
                in.skipNBytes(88L + 3L * w * h);
                continue;
            }
            long us = in.readLong();
            String[] input = plan.readLine().split(",");
            if (input.length != trials.length + 3 + labels || j != Integer.parseInt(input[0]) || us != Long.parseLong(input[1]))
                throw new IllegalArgumentException("Unpaired stress plan");
            float[] focal = {in.readFloat(), in.readFloat()}, centre = {in.readFloat(), in.readFloat()};
            for (int i = 0; i < 16; i++) pose[i] = in.readFloat();
            for (int i = 0; i < depth.length; i++) depth[i] = in.readUnsignedShort();
            for (int i = 0; i < depth.length; i++) confidence[i] = in.readUnsignedByte();
            var lane = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, uv, focal, centre, pose);
            Float range = lane.getNearRangeM();
            if (range == null && lane.getLowObstacle() != null) range = lane.getLowObstacle().getNearRangeM();
            var comparison = j % 6 != 0 || range == null || lane.getFloorBelowCameraM() == null ? null :
                FloorSideCheck.INSTANCE.compare(range, lane.getFloorBelowCameraM(), depth, confidence,
                    uv, focal, centre, pose, null);
            String[] results = new String[trials.length];
            if (PRIORITY) {
                // Resolve both ordinary streams before constructing any extended geometry.
                var primary = new Sample(pose, lane, null, false, comparison, depth, confidence, uv, focal, centre);
                for (int i = 0; i < trials.length; i++) {
                    if (i % 3 == 2) continue;
                    String support = FAULT_LABELS ? input[3 + trials.length + i / 3] : input[2];
                    results[i] = trials[i].update(primary, j, us, support, Integer.parseInt(input[3+i]), false);
                }
            }
            // Trace only after the ordinary workers have returned. Re-extract the selected
            // ordinary component when needed, keeping all trace work off their path.
            var normalTrace = TRACKING ? new LowFootprintTrace() : null;
            if (TRACKING && lane.getLowObstacle() != null && j % 6 == 0)
                LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, uv, focal, centre,
                    pose, null, null, false, 2f, normalTrace);
            var extraTrace = TRACKING ? new LowFootprintTrace() : null;
            var longer = LiveDepthLane.INSTANCE.observe(w, h, depth, confidence, uv, focal, centre,
                pose, null, null, false, 2.5f, extraTrace);
            boolean floor = DepthCadence.supported(w, depth, confidence, uv, focal, centre, pose, lane);
            var sample = new Sample(pose, lane, longer, floor, comparison, depth, confidence, uv, focal, centre);
            for (int i = PRIORITY ? 2 : 0; i < trials.length; i += PRIORITY ? 3 : 1)
                results[i] = trials[i].update(sample, j, us, input[2], Integer.parseInt(input[3+i]), PRIORITY);
            var line = new StringBuilder().append(j).append(',').append(us);
            for (String result : results) line.append('|').append(result);
            if (TRACKING) for (int i = 1; i < trials.length; i += 3) {
                line.append('\t');
                if (results[i].isEmpty() && results[i+1].isEmpty()) continue;
                // At most one observation per source. A skipped preview contributes nothing.
                var patch = trials[i].fresh ? normalTrace.getBounds() : null;
                if (patch == null && trials[i+1].fresh && lane.getState() == LaneState.NO_OBSERVATION)
                    patch = extraTrace.getBounds();
                line.append(trials[i].track(us, patch));
            }
            System.out.println(line);
        }
        if (plan.readLine() != null || in.read() != -1) throw new IllegalArgumentException("Trailing input");
    }

    // Scripted lane observations bypass pixel extraction only. No identity is supplied.
    static LaneObservation lane(LowObstacleEvidence patch) {
        return new LaneObservation(LaneState.NO_OBSERVATION, "script", 1.2f, .95f, 0, null, false, patch);
    }

    static void synthetic() throws IOException {
        var reader = new BufferedReader(new InputStreamReader(System.in));
        Trial trial = null;
        for (String line; (line = reader.readLine()) != null;) {
            String[] f = line.split(",");
            int frame = Integer.parseInt(f[0]);
            if (frame == 0) trial = new Trial();
            float[] pose = new float[16];
            pose[0] = pose[5] = pose[10] = pose[15] = 1;
            pose[14] = Float.parseFloat(f[2]);
            float z = Float.parseFloat(f[4]), range = pose[14] - z;
            var low = range >= .75f && range <= 2.5f ?
                new LowObstacleEvidence(Float.parseFloat(f[3]), z, range, 12) : null;
            var s = new Sample(pose, lane(range <= 2 ? low : null), lane(low), true,
                               null, null, null, null, null, null);
            long us = Long.parseLong(f[1]);
            String result = trial.update(s, frame, us, "low", Integer.parseInt(f[5]), false);
            if (TRACKING) {
                // Scripts supply a measured centre only. Do not invent physical dimensions.
                var patch = trial.fresh && low != null ?
                    new LowFootprint(low.getWorldX(), low.getWorldX(), z, z) : null;
                result += "\t" + (result.isEmpty() ? "" : trial.track(us, patch));
            }
            System.out.println(result);
        }
    }

    public static void main(String[] files) throws Exception {
        if (files.length == 1 && files[0].equals("--warning-phrases")) {
            var writer = new PrintWriter(System.out, true, java.nio.charset.StandardCharsets.UTF_8);
            for (String lang : new String[]{"en", "ru", "kk"})
                writer.println(lang + "\t" + InspectionSpeech.INSTANCE.phrase(InspectionCue.WARNING, lang)
                    + "\t" + TrackedWarningTrial.shortPhrase(lang));
            return;
        }
        if (files.length == 0) { synthetic(); return; }
        for (String file : files) {
            try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(file))));
                 var plan = Files.newBufferedReader(Path.of(file + (FAULT_LABELS ? ".fault.plan" : ".plan")))) {
                recorded(in, plan);
            }
        }
    }
}
