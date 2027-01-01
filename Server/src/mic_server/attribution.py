"""Decides who said each word, from when each person was talking."""

from collections.abc import Sequence
from dataclasses import dataclass

from .contract import Turn, Word
from .timeline import Interval

# A second voice this present during a word makes its speaker a guess.
RIVAL_SHARE = 0.5
# A word this close to someone's speech is theirs even if the edges do not touch.
NEAR_SECONDS = 0.3
TURN_PAUSE_MS = 2000


@dataclass(frozen=True, slots=True)
class SpokenWord:
    text: str
    when: Interval
    # The time is a guess, so who said it is one too.
    is_approximate: bool = False


@dataclass(frozen=True, slots=True)
class Activity:
    """One stretch in which one person was talking. Two can overlap."""

    speaker: str
    when: Interval


def attribute(words: Sequence[SpokenWord], activity: Sequence[Activity]) -> list[Word]:
    ordered = sorted(activity, key=lambda item: item.when)
    result: list[Word] = []
    for word in sorted(words, key=lambda item: item.when):
        speaker, is_uncertain = _speaker(word.when, ordered)
        result.append(
            Word(
                text=word.text,
                start_ms=round(word.when.start * 1000),
                end_ms=round(word.when.end * 1000),
                speaker=speaker,
                is_uncertain=is_uncertain or word.is_approximate,
            )
        )
    return result


def _speaker(when: Interval, activity: Sequence[Activity]) -> tuple[str | None, bool]:
    shares: dict[str, float] = {}
    for item in activity:
        if item.when.start > when.end + NEAR_SECONDS:
            break
        shares[item.speaker] = shares.get(item.speaker, 0.0) + item.when.overlap(when)
    ranking = sorted(shares.items(), key=lambda item: -item[1])
    if ranking and ranking[0][1] > 0:
        rival = ranking[1][1] if len(ranking) > 1 else 0.0
        return ranking[0][0], rival >= RIVAL_SHARE * ranking[0][1]

    near = [
        (max(item.when.start - when.end, when.start - item.when.end), item.speaker)
        for item in activity
        if item.when.start <= when.end + NEAR_SECONDS and item.when.end >= when.start - NEAR_SECONDS
    ]
    return (min(near)[1], True) if near else (None, True)


def build_turns(words: Sequence[Word]) -> list[Turn]:
    groups: list[list[Word]] = []
    for word in words:
        last = groups[-1][-1] if groups else None
        if last and last.speaker == word.speaker and word.start_ms - last.end_ms < TURN_PAUSE_MS:
            groups[-1].append(word)
        else:
            groups.append([word])
    return [
        Turn(
            id=index,
            speaker=group[0].speaker,
            start_ms=group[0].start_ms,
            end_ms=max(word.end_ms for word in group),
            text=" ".join(word.text for word in group),
            is_uncertain=sum(word.is_uncertain for word in group) * 2 >= len(group),
        )
        for index, group in enumerate(groups)
    ]
