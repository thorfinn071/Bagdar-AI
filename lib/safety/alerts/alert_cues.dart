/// Bagdar's non-speech vocabulary: one meaning per cue, everywhere in the app.
///
/// Cues differ by rhythm, which people tell apart by touch far more reliably
/// than small changes of strength or length (Brown, Brewster and Purchase,
/// "Tactons", 2005–2006). The rule a user learns is one sentence:
///
/// > Count the pulses. Three means stop, two means careful, one long buzz
/// > means Bagdar has a problem.
///
/// | Cue       | Vibration                 | Sound                       |
/// | --------- | ------------------------- | --------------------------- |
/// | [stop]    | ▬ ▬ ▬ three long, strongest | three fast high beeps     |
/// | [caution] | ● ● two short             | two medium beeps            |
/// | [problem] | ▬▬▬▬ one long buzz        | one long falling tone       |
/// | [done]    | ● one short               | short rising tone           |
/// | [tick]    | · repeated, faster = closer | soft click, same rate     |
/// | [sos]     | ▬▬ ▬▬ two long            | (speech only)               |
///
/// Patterns are Android waveforms: alternating off/on milliseconds that start
/// with a delay. Intensities are 0–255 for phones with amplitude control.
enum AlertCue {
  /// Something is right in front of you. Stop walking.
  stop,

  /// An obstacle or vehicle is near, or you should steer around something.
  caution,

  /// Bagdar cannot do its job right now: it cannot see, cannot speak, or
  /// could not do what you asked. Speech says which.
  problem,

  /// Your command worked, or the system recovered.
  done,

  /// One beat of the distance beacon. Its rate, not the beat, is the message.
  tick,

  /// An SOS or fall emergency has started or needs your action.
  sos,
}

class AlertCueHaptic {
  final List<int> pattern;
  final List<int> intensities;

  /// Critical cues play at full strength even on the weak setting and are
  /// never cut short by a non-critical vibration.
  final bool critical;

  const AlertCueHaptic({
    required this.pattern,
    required this.intensities,
    this.critical = false,
  });

  int get activeDurationMs {
    var total = 0;
    for (var i = 1; i < pattern.length; i += 2) {
      total += pattern[i];
    }
    return total;
  }

  int get totalDurationMs => pattern.fold<int>(0, (sum, ms) => sum + ms);

  /// Number of separate pulses a user can count.
  int get pulseCount => pattern.length ~/ 2;
}

const List<int> kCueStopPattern = [0, 200, 80, 200, 80, 200];
const List<int> kCueStopIntensities = [0, 255, 0, 255, 0, 255];

/// Played when the vibration budget is nearly spent: still three pulses, so
/// it still reads as STOP, but less motor time.
const List<int> kCueStopShortPattern = [0, 90, 60, 90, 60, 90];
const List<int> kCueStopShortIntensities = [0, 255, 0, 255, 0, 255];

const List<int> kCueCautionPattern = [0, 70, 110, 70];
const List<int> kCueCautionIntensities = [0, 200, 0, 200];

const List<int> kCueProblemPattern = [0, 450];
const List<int> kCueProblemIntensities = [0, 170];

/// The problem cue when speech is unavailable and the vibration is the only
/// way to reach the user: same rhythm, full strength.
const List<int> kCueProblemUrgentIntensities = [0, 255];

const List<int> kCueDonePattern = [0, 50];
const List<int> kCueDoneIntensities = [0, 150];

const List<int> kCueTickPattern = [0, 40];
const List<int> kCueTickIntensities = [0, 150];

const List<int> kCueSosPattern = [0, 300, 100, 300];
const List<int> kCueSosIntensities = [0, 255, 0, 255];

extension AlertCueSpec on AlertCue {
  AlertCueHaptic get haptic => switch (this) {
    AlertCue.stop => const AlertCueHaptic(
      pattern: kCueStopPattern,
      intensities: kCueStopIntensities,
      critical: true,
    ),
    AlertCue.caution => const AlertCueHaptic(
      pattern: kCueCautionPattern,
      intensities: kCueCautionIntensities,
    ),
    AlertCue.problem => const AlertCueHaptic(
      pattern: kCueProblemPattern,
      intensities: kCueProblemIntensities,
    ),
    AlertCue.done => const AlertCueHaptic(
      pattern: kCueDonePattern,
      intensities: kCueDoneIntensities,
    ),
    AlertCue.tick => const AlertCueHaptic(
      pattern: kCueTickPattern,
      intensities: kCueTickIntensities,
    ),
    AlertCue.sos => const AlertCueHaptic(
      pattern: kCueSosPattern,
      intensities: kCueSosIntensities,
      critical: true,
    ),
  };

  /// Localized name and meaning for the "Learn the signals" list.
  String get nameKey => 'cue_${name}_name';
  String get meaningKey => 'cue_${name}_meaning';
}
