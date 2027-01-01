"""Decoding what the phone recorded. Skipped where the models are not installed."""

import pytest
from conftest import Tone

from mic_server import segments

np = pytest.importorskip("numpy")
pytest.importorskip("av")


def test_a_recording_from_the_phone_sounds_like_what_was_recorded(tone: Tone) -> None:
    from mic_server.audio import SAMPLE_RATE, decode

    segment = segments.parse(tone.data, tone.key)
    sound = decode(segment)
    assert abs(len(sound) / SAMPLE_RATE - segment.seconds) < 0.05
    # Its pitch changes every second. The middle is mostly the second one, at 300 Hz.
    middle = sound[len(sound) // 4 : 3 * len(sound) // 4]
    spectrum = np.abs(np.fft.rfft(middle))
    assert abs(np.argmax(spectrum) * SAMPLE_RATE / len(middle) - 300) < 5
    broken = segments.Segment(
        segment.id, segment.started_at, segment.listening_since, 16_000, 320, [b"\xff" * 9] * 50, True
    )
    assert abs(len(decode(broken)) / SAMPLE_RATE - 1) < 0.05
