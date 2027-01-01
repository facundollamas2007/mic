"""What the computer does with each delivery: first transcribe everything, then, once a day, read it."""

import logging
from collections.abc import Callable
from contextlib import AbstractContextManager
from datetime import UTC, date, datetime, timedelta
from uuid import UUID

import httpx

from .card import CardBusy
from .contract import Analysis, with_names
from .days import Calendar
from .errors import NotFound
from .folders import DayFolders
from .library import Library
from .reader import Reader, UnreadableAnswer
from .storage import Storage

log = logging.getLogger(__name__)

# A greeting or a loose phrase has nothing to summarize.
WORTH_READING_WORDS = 30


class Worker:
    """One run does whatever can be done now and ends. What cannot waits for the next run and piles up."""

    def __init__(
        self,
        storage: Storage,
        library: Library,
        folders: DayFolders,
        calendar: Calendar,
        reading_hour: int,
        transcribe: Callable[[], None],
        borrow_model: Callable[[], AbstractContextManager[Reader]] | None,
    ) -> None:
        self._storage, self._library, self._folders = storage, library, folders
        self.calendar, self._reading_hour = calendar, reading_hour
        self._transcribe, self._borrow_model = transcribe, borrow_model

    def run(self, now: datetime | None = None) -> None:
        now = now or datetime.now(UTC)
        try:
            # Always in this order: reading needs the whole card, and a day is read when all of it is written.
            self._write_down()
            self._read(now)
        except CardBusy as error:
            log.info("Waiting for a turn: %s", error)
            self._storage.set_state("waiting_since", self._storage.state("waiting_since") or now.isoformat())
        else:
            self._storage.set_state("waiting_since", None)

    def _write_down(self) -> None:
        delivery = self._storage.last_delivery()
        if not self._storage.unprocessed() or delivery == self._storage.state("transcribed_delivery"):
            return
        before = datetime.now(UTC)
        self._transcribe()
        self._storage.set_state("transcribed_delivery", delivery)
        self._storage.set_state("transcribed_at", datetime.now(UTC).isoformat())
        self.write_folders({self.calendar.day_of(moment) for moment in self._library.changed_since(before)})

    def _read(self, now: datetime) -> None:
        if self._borrow_model is None:
            return
        day = self.calendar.day_of(now)
        if self.calendar.starts_at <= now.astimezone(self.calendar.zone).hour < self._reading_hour:
            # The day just ended, and its last deliveries may still be arriving.
            day -= timedelta(days=1)
        # While the phone is still sending a day, reading it would be half the story, and would be done twice.
        delivered = datetime.fromtimestamp(self._storage.delivered_until(), UTC)
        limit, _ = self.calendar.bounds(min(day, self.calendar.day_of(delivered)))
        unread = self._library.unread(limit)
        days = {self.calendar.day_of(moment) for _, moment in unread}
        days |= self._library.days_without_report(limit, self.calendar)
        if not days:
            return
        # Only together with other reading, because it can wait.
        days |= self._library.stale_days()
        with self._borrow_model() as reader:
            # Each day is finished before the next one starts, so the first is not kept waiting for the last.
            for day in sorted(days):
                try:
                    for conversation_id, moment in unread:
                        if self.calendar.day_of(moment) == day:
                            self._read_one(reader, conversation_id)
                    self._report(reader, day)
                finally:
                    self.write_folders({day})
                self._storage.set_state("read_at", datetime.now(UTC).isoformat())

    def _read_one(self, reader: Reader, conversation_id: UUID) -> None:
        try:
            conversation = self._library.conversation(conversation_id)
        except NotFound:
            return
        if sum(len(turn.text.split()) for turn in conversation.turns) < WORTH_READING_WORDS:
            self._library.set_analysis(conversation_id, Analysis(title="Conversación breve"))
            return
        # Before asking, so that it also counts if the whole program dies.
        self._library.count_reading(conversation_id)
        try:
            self._library.set_analysis(conversation_id, reader.read(conversation, self.calendar.zone))
        except Exception as error:
            if _is_about_the_text(error):
                log.warning("One conversation could not be read: %s", type(error).__name__)
                return
            self._library.count_reading(conversation_id, -1)
            raise

    def _report(self, reader: Reader, day: date) -> None:
        conversations = [
            item for item in self._library.within(*self.calendar.bounds(day)) if item.analysis is not None
        ]
        if not conversations:
            return
        try:
            overview = reader.overview(conversations, self.calendar.zone)
        except Exception as error:
            if not _is_about_the_text(error):
                raise
            log.warning("One day could not be told: %s", type(error).__name__)
            # Better the plain list than trying the same every ten minutes.
            titles = [with_names(c.analysis.title, c.speakers) for c in conversations if c.analysis]
            overview = f"Se habló de lo siguiente: {'; '.join(titles)}."
        self._library.set_report(day, self.calendar, overview, conversations)

    def write_folders(self, days: set[date]) -> None:
        # The service does this too when the phone changes something. What is read must be what is written.
        with self._folders.locked():
            for day in sorted(days):
                bounds = self.calendar.bounds(day)
                self._folders.write(
                    day,
                    self.calendar,
                    self._library.report(day),
                    self._library.within(*bounds),
                    self._storage.audio_files(*bounds),
                )


def _is_about_the_text(error: Exception) -> bool:
    """Too long, or the model did not follow the format. Anything else would fail the same with every text."""
    if isinstance(error, httpx.HTTPStatusError):
        return error.response.status_code in (400, 413)
    return isinstance(error, UnreadableAnswer)
