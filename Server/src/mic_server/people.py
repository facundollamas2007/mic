"""Matches voices to known people. When in doubt it answers nobody: a wrong name is worse than none."""

import math
from collections.abc import Collection, Mapping, Sequence

type Voiceprint = Sequence[float]

# Measured on the first real days, with 59 voices: two people in the same talk never passed 0.42, and the same
# person in two talks was rarely under 0.55.
MINIMUM_SIMILARITY = 0.5
MINIMUM_MARGIN = 0.08


def similarity(one: Voiceprint, other: Voiceprint) -> float:
    if len(one) != len(other):
        return -1.0
    scale = math.hypot(*one) * math.hypot(*other)
    return math.sumprod(one, other) / scale if scale > 0 else -1.0


def match(
    voices: Mapping[str, Voiceprint], known: Mapping[str, Sequence[Voiceprint]], taken: Collection[str] = ()
) -> dict[str, str]:
    """Speaker label to person ID. Two speakers of a conversation are never the same person.

    `taken` are people already placed in the conversation. They still compete: a voice that sounds most like
    one of them gets no name, instead of the name of whoever comes second.
    """
    candidates: list[tuple[float, str, str]] = []
    for label, voice in voices.items():
        scores = sorted(
            (
                (max(similarity(voice, print_) for print_ in prints), person)
                for person, prints in known.items()
                if prints
            ),
            reverse=True,
        )
        if not scores or scores[0][0] < MINIMUM_SIMILARITY:
            continue
        if len(scores) > 1 and scores[0][0] - scores[1][0] < MINIMUM_MARGIN:
            continue
        candidates.append((scores[0][0], label, scores[0][1]))

    result: dict[str, str] = {}
    for _, label, person in sorted(candidates, reverse=True):
        if person not in taken and person not in result.values():
            result[label] = person
    return result
