"""Splits a day of speech into conversations, using only times and who spoke."""

from collections.abc import Callable, Iterable, Sequence
from dataclasses import dataclass

# Starting values, to be tuned with real days.
SAME_CONVERSATION_SECONDS = 45.0
NEW_CONVERSATION_SECONDS = 300.0


@dataclass(frozen=True, slots=True, order=True)
class Interval:
    """Seconds. Absolute (Unix time) for speech in a day, relative for speech in a conversation."""

    start: float
    end: float

    @property
    def seconds(self) -> float:
        return self.end - self.start

    def overlap(self, other: "Interval") -> float:
        return max(0.0, min(self.end, other.end) - max(self.start, other.start))


def split_at_silences(
    speech: Iterable[Interval], silence: float = NEW_CONVERSATION_SECONDS
) -> list[Interval]:
    """Joins speech separated by less than `silence` seconds."""
    groups: list[Interval] = []
    for part in sorted(speech):
        if groups and part.start - groups[-1].end < silence:
            groups[-1] = Interval(groups[-1].start, max(groups[-1].end, part.end))
        else:
            groups.append(part)
    return groups


def split_when_company_changes[T](
    turns: Sequence[T], when: Callable[[T], Interval], who: Callable[[T], str | None]
) -> list[list[T]]:
    """After a medium silence, a completely different group of people means a different conversation."""
    parts: list[list[T]] = []
    for turn in turns:
        if parts and when(turn).start - when(parts[-1][-1]).end < SAME_CONVERSATION_SECONDS:
            parts[-1].append(turn)
        else:
            parts.append([turn])

    def people(part: Sequence[T]) -> set[str]:
        return {name for turn in part if (name := who(turn)) is not None}

    merged: list[list[T]] = []
    for part in parts:
        # Unknown voices are no evidence of a change, so they never split.
        known = bool(merged) and bool(people(merged[-1])) and bool(people(part))
        if merged and (not known or people(merged[-1]) & people(part)):
            merged[-1].extend(part)
        else:
            merged.append(part)
    return merged
