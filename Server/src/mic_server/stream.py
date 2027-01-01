"""Feeding the models one continuous sound, and turning their times back into times of the conversation.

Twin of `PieceClock`, `CleanSpeech` and `GuessedTimes` in `ProcessingCore/Recognition.swift`.
"""

from collections.abc import Mapping, Sequence
from dataclasses import dataclass

from .attribution import Activity, SpokenWord
from .timeline import Interval


@dataclass(frozen=True, slots=True)
class Piece:
    """A recording: where it starts in the stream without silences, and in the conversation."""

    stream: float
    clip: float
    seconds: float


class Clock:
    def __init__(self, pieces: Sequence[Piece]) -> None:
        self._pieces = pieces

    def at(self, stream: float) -> float:
        piece = next((p for p in reversed(self._pieces) if p.stream <= stream), self._pieces[0])
        return piece.clip + stream - piece.stream

    def parts(self, start: float, end: float) -> list[Interval]:
        """One part in each recording it crosses: the time between them is not part of it."""
        result = []
        for piece in self._pieces:
            low, high = max(start, piece.stream), min(end, piece.stream + piece.seconds)
            if low < high:
                result.append(Interval(piece.clip + low - piece.stream, piece.clip + high - piece.stream))
        return result


def spread(text: str, start: float, end: float) -> list[SpokenWord]:
    """Words that were understood but not located. A guessed time is better than losing them."""
    words = text.split()
    step = (end - start) / max(len(words), 1)
    return [
        SpokenWord(word, Interval(start + index * step, start + (index + 1) * step), is_approximate=True)
        for index, word in enumerate(words)
    ]


def clean_speech(
    activity: Sequence[Activity], minimum: float = 1.5, wanted: float = 20.0
) -> Mapping[str, list[Interval]]:
    """The best audio to recognize each voice: long stretches in which nobody else talks."""
    result: dict[str, list[Interval]] = {}
    for speaker in dict.fromkeys(item.speaker for item in activity):
        others = sorted(item.when for item in activity if item.speaker != speaker)
        alone = [
            part for item in activity if item.speaker == speaker for part in _subtract(item.when, others)
        ]
        chosen: list[Interval] = []
        for part in sorted((p for p in alone if p.seconds >= minimum), key=lambda p: -p.seconds):
            if sum(p.seconds for p in chosen) >= wanted:
                break
            # The edges of a stretch often hold a bit of someone else.
            chosen.append(Interval(part.start + 0.1, min(part.end - 0.1, part.start + 10)))
        if chosen:
            result[speaker] = sorted(chosen)
    return result


def _subtract(whole: Interval, others: Sequence[Interval]) -> list[Interval]:
    parts, start = [], whole.start
    for other in others:
        if other.end <= start or other.start >= whole.end:
            continue
        if other.start > start:
            parts.append(Interval(start, other.start))
        start = max(start, other.end)
    if start < whole.end:
        parts.append(Interval(start, whole.end))
    return parts
