"""From the phone's Opus packets to the samples the models listen to."""

from collections.abc import Sequence

import av
import numpy as np
from numpy.typing import NDArray

from .segments import Segment

SAMPLE_RATE = 16_000
Samples = NDArray[np.float32]


def decode(segment: Segment) -> Samples:
    """16 kHz mono. A damaged packet becomes silence of the same length, so later times stay right."""
    decoder = av.CodecContext.create("opus", "r")
    decoder.sample_rate = 48_000
    decoder.layout = "mono"
    resampler = av.AudioResampler("flt", "mono", SAMPLE_RATE)
    parts: list[Samples] = []

    def collect(frames: Sequence[av.AudioFrame]) -> None:
        parts.extend(frame.to_ndarray().reshape(-1).astype(np.float32) for frame in frames)

    for packet in segment.packets:
        try:
            frames = decoder.decode(av.Packet(packet))
        except av.FFmpegError:
            silence = np.zeros((1, segment.frames_per_packet * 48_000 // segment.sample_rate), np.float32)
            frame = av.AudioFrame.from_ndarray(silence, format="flt", layout="mono")
            frame.sample_rate = 48_000
            frames = [frame]
        for frame in frames:
            frame.pts = None
            collect(resampler.resample(frame))
    collect(resampler.resample(None))
    return np.concatenate(parts) if parts else np.zeros(0, np.float32)
