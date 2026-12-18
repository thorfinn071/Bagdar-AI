"""Render desktop warning samples with espeakng-loader. No playback or microphone."""

from array import array
import ctypes as c
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import wave

from export_lidar import digest
from replay_turns import arguments
import stress_depth as stress

OUT = stress.OUT.parent / "short-warning" / "audio"
VOICES = {"en": "en-us", "ru": "ru", "kk": "kk"}


def phrases(worker):
    text = subprocess.check_output([*worker, "--warning-phrases"]).decode("utf-8")
    result = {}
    for line in text.splitlines():
        lang, full, short = line.split("\t")
        if not full.startswith(short + " ") or lang in result:
            raise ValueError("Unexpected stop command")
        result[lang] = (full, short)
    if result.keys() != VOICES.keys():
        raise ValueError("Unexpected languages")
    return result


def render(texts):
    import espeakng_loader as loader

    engine = loader.load_library()
    if engine is None:
        raise RuntimeError("eSpeak NG library unavailable")
    # Synchronous synthesis returns signed mono PCM through the callback.
    data_dir = str(Path(loader.get_data_path()).parent).encode("utf-8")
    rate = engine.espeak_Initialize(2, 0, data_dir, 0x8000)
    if rate <= 0:
        raise RuntimeError("Cannot initialize eSpeak NG")
    engine.espeak_Info.restype = c.c_char_p
    report = dict(engine="eSpeak NG", version=engine.espeak_Info(None).decode(), rate_hz=rate,
                  words_per_minute=175, measurements={})
    chunks = []

    @c.CFUNCTYPE(c.c_int, c.c_void_p, c.c_int, c.c_void_p)
    def collect(samples, count, events):
        if samples and count:
            chunks.append(c.string_at(samples, count * 2))
        return 0

    engine.espeak_SetSynthCallback(collect)
    engine.espeak_Synth.argtypes = [c.c_char_p, c.c_size_t, c.c_uint, c.c_int, c.c_uint,
                                    c.c_uint, c.c_void_p, c.c_void_p]
    OUT.mkdir(parents=True, exist_ok=True)
    try:
        for lang, voice in VOICES.items():
            if engine.espeak_SetVoiceByName(voice.encode()) or engine.espeak_SetParameter(1, 175, 0):
                raise RuntimeError(f"Cannot set {voice} and speech rate")
            row = report["measurements"][lang] = dict(voice=voice)
            for name, phrase in zip(("full", "short"), texts[lang], strict=True):
                chunks.clear()
                raw = phrase.encode("utf-8")
                if engine.espeak_Synth(raw, len(raw)+1, 0, 1, 0, 1, None, None):
                    raise RuntimeError(f"Cannot synthesize {lang} {name}")
                pcm = b"".join(chunks)
                if not pcm or not any(pcm):
                    raise ValueError("Silent sample")
                path = OUT / f"{lang}-{name}.wav"
                with wave.open(str(path), "wb") as audio:
                    audio.setparams((1, 2, rate, 0, "NONE", ""))
                    audio.writeframes(pcm)
                samples = array("h", pcm)
                # Count the complete file in replay. Also expose the last sample above
                # 1% of peak so trailing silence is visible in the report.
                threshold = max(map(abs, samples)) * .01
                last = max(i for i, value in enumerate(samples) if abs(value) > threshold)
                row[name] = dict(phrase=phrase, samples=len(samples), duration_ms=(1000*len(samples)+rate-1)//rate,
                                 last_above_threshold_ms=round(1000*(last+1)/rate, 1), sha256=digest(path))
    finally:
        engine.espeak_Terminate()
    return report


def main():
    args = arguments(__doc__)
    with TemporaryDirectory() as tmp:
        report = render(phrases(stress.build(args, tmp)))
    (OUT / "durations.json").write_text(json.dumps(report, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    for lang, row in report["measurements"].items():
        print(lang, row["full"]["duration_ms"], "->", row["short"]["duration_ms"], "ms")


if __name__ == "__main__":
    main()
