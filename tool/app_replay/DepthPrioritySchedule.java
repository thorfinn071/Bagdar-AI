import com.example.bagdar.capture.DepthWorkPriority;
import com.example.bagdar.capture.LiveDepthReading;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.util.Arrays;

/** Virtual clocks for the Research admission policy. No knowledge of future arrivals. */
class DepthPrioritySchedule {
    static final int SKIP = -2;
    record Running(DepthWorkPriority.Job job, long finish, int index, int cost) {}

    final DepthWorkPriority owner = new DepthWorkPriority();
    Running ordinary, preview;
    final int[] regular, extra;
    int superseded, expired, busy;

    DepthPrioritySchedule(int n) {
        regular = new int[n];
        extra = new int[n];
        Arrays.fill(regular, SKIP);
        Arrays.fill(extra, SKIP);
    }

    // Resolve completion before a simultaneous arrival. Never free a preview
    // slot on supersession alone. Model the entire cost of discarded work.
    void until(long now) {
        if (ordinary != null && ordinary.finish <= now) {
            boolean fresh = owner.finish(ordinary.job, ordinary.finish);
            if (fresh != (ordinary.cost * 1000L < LiveDepthReading.RESULT_TTL_NS))
                throw new IllegalStateException("Ordinary result was displaced");
            ordinary = null;
        }
        if (preview != null && preview.finish <= now) {
            if (owner.finish(preview.job, preview.finish)) {
                extra[preview.index] = preview.cost;
            } else if (preview.cost * 1000L >= LiveDepthReading.RESULT_TTL_NS) {
                expired++;
            } else {
                superseded++;
            }
            preview = null;
        }
    }

    void arrive(int i, long us, int cost) {
        long ns = us * 1000L + 1;
        until(ns);
        if (cost == SKIP) return;
        if (cost < -1) throw new IllegalArgumentException("Unknown delay");
        long finish = ns + Math.max(0, cost) * 1000L;
        if (i % 3 == 0) {
            var job = owner.beginOrdinary(ns, ns);
            if (job == null) { busy++; return; }
            ordinary = new Running(job, finish, i, cost);
            regular[i] = cost;
        }
        var other = owner.beginPreview(ns, ns);
        if (other == null) { busy++; return; }
        preview = new Running(other, finish, i, cost);
    }

    public static void main(String[] args) throws Exception {
        var in = new BufferedReader(new InputStreamReader(System.in));
        for (String line; (line = in.readLine()) != null;) {
            // Each recording has an independent clock and new admission state.
            String[] input = line.split(",");
            int length = Integer.parseInt(input[0]);
            DepthPrioritySchedule[] trials = new DepthPrioritySchedule[Integer.parseInt(input[1])];
            Arrays.setAll(trials, i -> new DepthPrioritySchedule(length));
            long last = -1;
            for (int i = 0; i < length; i++) {
                String[] row = in.readLine().split(",");
                long us = Long.parseLong(row[0]);
                if (us <= last || row.length != trials.length + 1)
                    throw new IllegalArgumentException("Mismatched source clock");
                last = us;
                for (int t = 0; t < trials.length; t++)
                    trials[t].arrive(i, us, Integer.parseInt(row[t+1]));
            }
            for (var trial : trials) {
                trial.until(Long.MAX_VALUE);
                var result = new StringBuilder().append(trial.superseded).append(',')
                    .append(trial.expired).append(',').append(trial.busy);
                for (int i = 0; i < length; i++)
                    result.append(',').append(trial.regular[i]).append(',').append(trial.extra[i]);
                System.out.println(result);
            }
        }
    }
}
