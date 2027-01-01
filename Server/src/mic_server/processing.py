"""Turns received audio into conversations. The models live behind two protocols; this is the logic around."""

import logging
from collections.abc import Iterator, Mapping, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from itertools import pairwise
from sqlite3 import Connection
from typing import Protocol
from uuid import UUID, uuid5

from . import people
from .attribution import Activity, SpokenWord, attribute, build_turns
from .contract import Gap, Turn, Word
from .errors import InvalidSegment
from .library import Library
from .segments import Segment
from .storage import Storage, StoredSegment
from .timeline import (
    NEW_CONVERSATION_SECONDS,
    Interval,
    split_at_pauses,
    split_at_silences,
    split_long,
    split_when_company_changes,
)

log = logging.getLogger(__name__)

NAMESPACE = UUID("6f0e0a52-6f0b-4f0e-9d0c-2b8c1f1f7a11")
# Holes shorter than this are the seams between segments, not lost audio.
SEAM_SECONDS = 2.0


@dataclass(frozen=True, slots=True)
class Clip:
    """The audio of one candidate conversation: its segments and where each one starts, in seconds."""

    segments: Sequence[tuple[float, Segment]]


@dataclass(frozen=True, slots=True)
class Recognition:
    """What the models heard. Times are seconds from the start of the clip."""

    words: Sequence[SpokenWord]
    activity: Sequence[Activity]
    voices: Mapping[str, people.Voiceprint] = field(default_factory=dict)


class ModelsUnavailable(Exception):
    """The card or the models failed, not the recording: it must not count against it."""


class SpeechDetector(Protocol):
    def detect(self, segment: Segment) -> Sequence[Interval]: ...


class Recognizer(Protocol):
    def recognize(self, clip: Clip) -> Recognition: ...


class Processor:
    def __init__(
        self, storage: Storage, library: Library, detector: SpeechDetector, recognizer: Recognizer
    ) -> None:
        self._storage = storage
        self._library = library
        self._detector = detector
        self._recognizer = recognizer

    def run(self, *, finish: bool = False) -> int:
        """Processes what is ready and returns how many conversations it stored.

        The last conversation may still be going on, so it waits for more audio unless `finish` is set.
        """
        pending = self._storage.unprocessed()
        if not pending:
            return 0
        # The phone skips silence, so the end of the last segment does not say how long ago
        # the talking stopped.
        known_until = max(self._storage.sent_until(), self._storage.heard_until())
        speech = {item.id: self._speech(item) for item in pending}
        candidates = split_at_silences(part for parts in speech.values() for part in parts)
        is_open = (
            bool(candidates) and not finish and known_until - candidates[-1].end < NEW_CONVERSATION_SECONDS
        )
        held = candidates.pop() if is_open else None

        # Silent minutes inside a conversation belong to it; leaving them out would look like lost audio.
        stored, failures_in_a_row = 0, 0
        failure: Exception | None = None
        tried: list[UUID] = []
        for members in self._pieces(candidates, pending):
            ids = [item.id for item in members]
            try:
                stored += self._store(members)
                failures_in_a_row = 0
            except ModelsUnavailable as error:
                self._storage.cancel_attempt(ids)
                failure = failure or error
                break
            except Exception as error:
                failure = failure or error
                failures_in_a_row += 1
                # One can be a strange recording. Two in a row mean the problem is not in them.
                if failures_in_a_row == 2:
                    self._storage.cancel_attempt(tried + ids)
                    break
                tried = ids
        silent = [
            item.id
            for item in pending
            if not speech[item.id] and (held is None or item.when.end <= held.start)
        ]
        with self._storage.database.connect() as db:
            self._storage.mark_processed(db, silent)
        if failure is not None:
            raise failure
        return stored

    @staticmethod
    def _pieces(
        candidates: Sequence[Interval], pending: Sequence[StoredSegment]
    ) -> Iterator[list[StoredSegment]]:
        for candidate in candidates:
            members = [item for item in pending if candidate.overlap(item.when) > 0]
            for piece in split_long([item.when for item in members]):
                yield members[: len(piece)]
                members = members[len(piece) :]

    def _speech(self, item: StoredSegment) -> list[Interval]:
        segment = self._read(item)
        found = self._detector.detect(segment) if segment else []
        return [Interval(item.when.start + part.start, item.when.start + part.end) for part in found]

    def _read(self, item: StoredSegment) -> Segment | None:
        """None if the file is damaged for good, so it does not hold back the rest of the day.

        Any other failure may pass, so it stops the run and leaves the audio pending.
        """
        try:
            return self._storage.read_segment(item.id)
        except (InvalidSegment, FileNotFoundError):
            log.error("Segment %s cannot be read", item.id)
            return None

    def _store(self, members: Sequence[StoredSegment]) -> int:
        self._storage.begin_attempt(item.id for item in members)
        origin = members[0].when.start
        readable = [(item, segment) for item in members if (segment := self._read(item)) is not None]
        kept = {item for item, _ in readable}
        clip = Clip([(item.when.start - origin, segment) for item, segment in readable])
        heard = self._recognizer.recognize(clip)
        words = attribute(heard.words, heard.activity)
        turns = build_turns(words)
        # The phone also keeps noises that sound like voices. Without words they are silence.
        parts = [
            part
            for together in split_at_pauses(turns, _when)
            for part in split_when_company_changes(together, _when, lambda turn: turn.speaker)
        ]
        # The phone sends only audio with voices. The time between two segments was silence if it kept
        # listening, and lost audio from the end of the first until it was listening again.
        holes = [
            Interval(before.when.end - origin, after.listening_since - origin)
            for before, after in pairwise(item for item, _ in readable)
            if after.listening_since - before.when.end > SEAM_SECONDS
        ]
        holes += [
            Interval(item.when.start - origin, item.when.end - origin) for item in members if item not in kept
        ]
        with self._storage.database.connect() as db:
            # Deleted by the person while the models were working. What is left is processed in the next run.
            if self._storage.is_any_erased(db, [item.id for item in members]):
                return 0
            for part in parts:
                self._save(db, origin, part, words, holes, heard.voices, members)
            self._storage.mark_processed(db, [item.id for item in members])
        return len(parts)

    def _save(
        self,
        db: Connection,
        origin: float,
        part: Sequence[Turn],
        words: Sequence[Word],
        holes: Sequence[Interval],
        voices: Mapping[str, people.Voiceprint],
        members: Sequence[StoredSegment],
    ) -> None:
        start, end = part[0].start_ms, max(turn.end_ms for turn in part)
        moved = [
            turn.model_copy(
                update={"id": index, "start_ms": turn.start_ms - start, "end_ms": turn.end_ms - start}
            )
            for index, turn in enumerate(part)
        ]
        inside = [
            word.model_copy(update={"start_ms": word.start_ms - start, "end_ms": word.end_ms - start})
            for word in words
            if start <= word.start_ms < end
        ]
        whole = Interval(start / 1000, end / 1000)
        gaps = [
            Gap(start_ms=round(hole.start * 1000) - start, end_ms=round(hole.end * 1000) - start)
            for hole in sorted(holes)
            if whole.start <= hole.start and hole.end <= whole.end
        ]
        started_at = datetime.fromtimestamp(0, UTC) + timedelta(seconds=origin, milliseconds=start)
        self._library.save(
            db,
            # The same audio always gives the same ID, so repeating a run replaces instead of duplicating.
            uuid5(NAMESPACE, started_at.isoformat()),
            started_at,
            whole.seconds,
            inside,
            moved,
            gaps,
            voices,
            [item.id for item in members if self._within(item, origin, whole)],
        )

    @staticmethod
    def _within(item: StoredSegment, origin: float, whole: Interval) -> bool:
        return whole.overlap(Interval(item.when.start - origin, item.when.end - origin)) > 0


def _when(turn: Turn) -> Interval:
    return Interval(turn.start_ms / 1000, turn.end_ms / 1000)
