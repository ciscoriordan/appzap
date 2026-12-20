#!/usr/bin/env python3
"""Synthesize AppZap's original electric discharge as 48 kHz stereo PCM."""

import math
from pathlib import Path
import random
import struct
import wave

SAMPLE_RATE = 48_000
DURATION = 0.48
OUTPUT = Path(__file__).resolve().parents[1] / "AppZap" / "Resources" / "Zap.wav"


def synthesize():
    random_source = random.Random(47261)
    discharge = []
    reflections = []
    high_frequency = 0.0
    low_frequency = 0.0
    arc_phase = 0.0
    body_phase = 0.0

    for index in range(round(SAMPLE_RATE * DURATION)):
        time = index / SAMPLE_RATE
        noise = random_source.uniform(-1, 1)
        high_frequency += 0.32 * (noise - high_frequency)
        low_frequency += 0.035 * (noise - low_frequency)

        arc_phase += math.tau * (180 + 2_480 * math.exp(-time / 0.029)) / SAMPLE_RATE
        arc_envelope = (1 - math.exp(-time / 0.0008)) * math.exp(-time / 0.062)
        arc = arc_envelope * (0.58 * math.sin(arc_phase) + 0.15 * math.sin(2 * arc_phase + 0.36))
        snap = 0.72 * (high_frequency - low_frequency) * math.exp(-time / 0.010)
        sparks = 0.20 * (high_frequency - low_frequency) * math.exp(-time / 0.057)
        sparks *= (0.55 + 0.45 * math.cos(math.tau * 58 * time)) ** 2

        body_phase += math.tau * (58 + 124 * math.exp(-time / 0.038)) / SAMPLE_RATE
        body = 0.29 * math.sin(body_phase) * (1 - math.exp(-time / 0.002)) * math.exp(-time / 0.068)
        discharge.append(arc + body + snap + sparks)
        reflections.append(0.8 * arc + 0.35 * sparks)

    def reflection(index, time):
        offset = index - round(time * SAMPLE_RATE)
        return reflections[offset] if offset >= 0 else 0.0

    samples = []
    for index, source in enumerate(discharge):
        time = index / SAMPLE_RATE
        fade = min(1.0, time / 0.0006, (DURATION - time) / 0.09)
        left = source + 0.19 * reflection(index, 0.047) - 0.10 * reflection(index, 0.102)
        right = source + 0.17 * reflection(index, 0.062) - 0.08 * reflection(index, 0.119)
        samples.extend((fade * left, fade * right))

    gain = 10 ** (-2 / 20) / max(map(abs, samples))
    return [round(sample * gain * 32767) for sample in samples]


def main():
    samples = synthesize()
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(OUTPUT), "wb") as audio:
        audio.setparams((2, 2, SAMPLE_RATE, 0, "NONE", "not compressed"))
        audio.writeframes(struct.pack(f"<{len(samples)}h", *samples))


if __name__ == "__main__":
    main()
