"""Stored conversations and the people in them."""

import struct
from collections.abc import Mapping, Sequence
from datetime import UTC, date, datetime
from sqlite3 import Connection
from uuid import UUID, uuid4

from pydantic import BaseModel

from . import people
from .contract import Analysis, Conversation, DayReport, Gap, Speaker, Summary, Turn, Word, with_names
from .days import Calendar
from .errors import NameTaken, NotFound
from .identity import Identity
from .storage import Storage

PREVIEW_CHARACTERS = 140
# A conversation the model cannot read must not turn it on every day.
READING_ATTEMPTS = 3


class _Content(BaseModel):
    turns: list[Turn]
    words: list[Word]
    gaps: list[Gap]


class Library:
    def __init__(self, storage: Storage, identity: Identity) -> None:
        self._storage = storage
        self._database = storage.database
        self._identity = identity

    def save(
        self,
        db: Connection,
        conversation_id: UUID,
        started_at: datetime,
        seconds: float,
        words: Sequence[Word],
        turns: Sequence[Turn],
        gaps: Sequence[Gap],
        voices: Mapping[str, people.Voiceprint],
        segments: Sequence[UUID],
    ) -> None:
        """Runs inside the caller's transaction, so a conversation and its processed audio change together."""
        content = _Content(turns=list(turns), words=list(words), gaps=list(gaps))
        db.execute("DELETE FROM conversations WHERE id = ?", (str(conversation_id),))
        db.execute(
            "INSERT INTO conversations (id, started_at, seconds, content, updated_at) VALUES (?, ?, ?, ?, ?)",
            (
                str(conversation_id),
                started_at.isoformat(),
                seconds,
                content.model_dump_json(),
                datetime.now(UTC).isoformat(),
            ),
        )
        db.executemany(
            "INSERT INTO conversation_segments VALUES (?, ?)",
            [(str(conversation_id), str(segment)) for segment in segments],
        )
        labels = list(dict.fromkeys(turn.speaker for turn in turns if turn.speaker is not None))
        for label in labels:
            voice = voices.get(label)
            db.execute(
                "INSERT INTO speakers (conversation_id, label, protected_voiceprint) VALUES (?, ?, ?)",
                (str(conversation_id), label, self._seal(voice, conversation_id) if voice else None),
            )
        self._match(db, conversation_id, self._known(db))
        self._forget_report(db, str(conversation_id))

    def summaries(self, since: datetime, until: datetime, limit: int = 500) -> list[Summary]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT id, started_at, seconds, content, updated_at, analysis FROM conversations"
                " WHERE started_at >= ? AND started_at < ? ORDER BY started_at DESC LIMIT ?",
                (since.isoformat(), until.isoformat(), limit),
            ).fetchall()
            result: list[Summary] = []
            for conversation_id, started_at, seconds, raw, updated_at, analysis in rows:
                speakers = self._speakers(db, UUID(conversation_id))
                title = Analysis.model_validate_json(analysis).title if analysis else None
                content = _Content.model_validate_json(raw)
                text = " ".join(turn.text for turn in content.turns[:20])
                result.append(
                    Summary(
                        id=UUID(conversation_id),
                        started_at=datetime.fromisoformat(started_at),
                        updated_at=datetime.fromisoformat(updated_at),
                        seconds=seconds,
                        speakers=speakers,
                        title=with_names(title, speakers) if title else None,
                        preview=text[:PREVIEW_CHARACTERS],
                        has_gaps=bool(content.gaps),
                    )
                )
            return result

    def conversation(self, conversation_id: UUID) -> Conversation:
        with self._database.connect() as db:
            row = db.execute(
                "SELECT started_at, seconds, content, updated_at, analysis FROM conversations WHERE id = ?",
                (str(conversation_id),),
            ).fetchone()
            if row is None:
                raise NotFound
            started_at, seconds, raw, updated_at, analysis = row
            content = _Content.model_validate_json(raw)
            return Conversation(
                id=conversation_id,
                started_at=datetime.fromisoformat(started_at),
                updated_at=datetime.fromisoformat(updated_at),
                seconds=seconds,
                speakers=self._speakers(db, conversation_id),
                turns=content.turns,
                gaps=content.gaps,
                analysis=Analysis.model_validate_json(analysis) if analysis else None,
            )

    def delete(self, conversation_id: UUID) -> datetime:
        """Erases the text, the voices and the audio, except minutes shared with another conversation.

        Returns when it took place.
        """
        target = str(conversation_id)
        with self._database.connect() as db:
            only_here = [
                UUID(row[0])
                for row in db.execute(
                    "SELECT segment_id FROM conversation_segments WHERE conversation_id = ?"
                    " AND segment_id NOT IN"
                    " (SELECT segment_id FROM conversation_segments WHERE conversation_id != ?)",
                    (target, target),
                ).fetchall()
            ]
            self._forget_report(db, target)
            row = db.execute(
                "DELETE FROM conversations WHERE id = ? RETURNING started_at", (target,)
            ).fetchone()
            if row is None:
                raise NotFound
            self._forget_unused_persons(db)
            self._storage.erase_audio(db, only_here)
        self._database.forget()
        return datetime.fromisoformat(row[0])

    def erase_recordings(self, ids: Sequence[UUID]) -> list[datetime]:
        """For a conversation the person deleted on the phone, which this computer may not have processed yet.

        A conversation made here with any of that audio holds the same words, so it goes too. The rest of
        its audio is processed again. Unknown recordings are ignored: the phone no longer has them to send.
        Returns when the conversations removed here took place.
        """
        moments: list[datetime] = []
        with self._database.connect() as db:
            known = self._storage.known(db, ids)
            for segment_id in known:
                for [target] in db.execute(
                    "SELECT conversation_id FROM conversation_segments WHERE segment_id = ?",
                    (str(segment_id),),
                ).fetchall():
                    self._storage.process_again(db, target)
                    self._forget_report(db, target)
                    [started_at] = db.execute(
                        "DELETE FROM conversations WHERE id = ? RETURNING started_at", (target,)
                    ).fetchone()
                    moments.append(datetime.fromisoformat(started_at))
            self._forget_unused_persons(db)
            self._storage.erase_audio(db, known)
        self._database.forget()
        return moments

    @staticmethod
    def _forget_report(db: Connection, conversation_id: str) -> None:
        """The text about that day may tell what is being deleted. It is written again without it."""
        db.execute(
            "DELETE FROM days WHERE EXISTS (SELECT 1 FROM conversations"
            " WHERE id = ? AND started_at >= days.starts_at AND started_at < days.ends_at)",
            (conversation_id,),
        )

    # Reading, once a day

    def within(self, start: datetime, end: datetime) -> list[Conversation]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT id FROM conversations WHERE started_at >= ? AND started_at < ? ORDER BY started_at",
                (start.isoformat(), end.isoformat()),
            ).fetchall()
        return [self.conversation(UUID(row[0])) for row in rows]

    def moments(self) -> list[datetime]:
        """When every conversation took place."""
        return self.changed_since(datetime.fromtimestamp(0, UTC))

    def changed_since(self, moment: datetime) -> list[datetime]:
        """When the conversations that changed since then took place."""
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT started_at FROM conversations WHERE updated_at >= ?", (moment.isoformat(),)
            ).fetchall()
        return [datetime.fromisoformat(row[0]) for row in rows]

    def unread(self, before: datetime) -> list[tuple[UUID, datetime]]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT id, started_at FROM conversations WHERE analysis IS NULL AND started_at < ?"
                " AND reading_attempts < ? ORDER BY started_at",
                (before.isoformat(), READING_ATTEMPTS),
            ).fetchall()
        return [(UUID(row[0]), datetime.fromisoformat(row[1])) for row in rows]

    def count_reading(self, conversation_id: UUID, change: int = 1) -> None:
        with self._database.connect() as db:
            db.execute(
                "UPDATE conversations SET reading_attempts = reading_attempts + ? WHERE id = ?",
                (change, str(conversation_id)),
            )

    def set_analysis(self, conversation_id: UUID, analysis: Analysis) -> None:
        with self._database.connect() as db:
            # The text about that day does not have this yet.
            self._forget_report(db, str(conversation_id))
            db.execute(
                "UPDATE conversations SET analysis = ?, updated_at = ? WHERE id = ?",
                (analysis.model_dump_json(), datetime.now(UTC).isoformat(), str(conversation_id)),
            )

    def days_without_report(self, before: datetime, calendar: Calendar) -> set[date]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT started_at FROM conversations WHERE analysis IS NOT NULL AND started_at < ?"
                " AND NOT EXISTS (SELECT 1 FROM days WHERE started_at >= starts_at AND started_at < ends_at)",
                (before.isoformat(),),
            ).fetchall()
        return {calendar.day_of(datetime.fromisoformat(row[0])) for row in rows}

    def stale_days(self) -> set[date]:
        """Days whose text has names that changed later."""
        with self._database.connect() as db:
            return {
                date.fromisoformat(row[0]) for row in db.execute("SELECT day FROM days WHERE is_stale = 1")
            }

    def set_report(
        self, day: date, calendar: Calendar, overview: str, sources: Sequence[Conversation]
    ) -> bool:
        """Writing it takes minutes. If something it tells was deleted meanwhile, it is not saved."""
        start, end = calendar.bounds(day)
        with self._database.connect() as db:
            for source in sources:
                found = db.execute("SELECT 1 FROM conversations WHERE id = ?", (str(source.id),)).fetchone()
                if found is None:
                    return False
            db.execute(
                "INSERT OR REPLACE INTO days (day, starts_at, ends_at, overview, updated_at)"
                " VALUES (?, ?, ?, ?, ?)",
                (
                    day.isoformat(),
                    start.isoformat(),
                    end.isoformat(),
                    overview,
                    datetime.now(UTC).isoformat(),
                ),
            )
        return True

    def report(self, day: date) -> DayReport | None:
        found = self.reports(day, day)
        return found[0] if found else None

    def reports(self, first: date, last: date) -> list[DayReport]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT day, overview, updated_at FROM days WHERE day BETWEEN ? AND ? ORDER BY day DESC",
                (first.isoformat(), last.isoformat()),
            ).fetchall()
        return [
            DayReport(
                date=date.fromisoformat(row[0]),
                overview=row[1],
                updated_at=datetime.fromisoformat(row[2]),
            )
            for row in rows
        ]

    @staticmethod
    def _forget_unused_persons(db: Connection) -> None:
        db.execute(
            "DELETE FROM persons WHERE is_owner = 0"
            " AND id NOT IN (SELECT person_id FROM speakers WHERE person_id IS NOT NULL)"
        )

    def redo(self) -> int:
        """After an improvement: forgets every conversation whose audio is still here, to transcribe it again.

        Voices that someone named are kept as examples, so nobody has to be named twice.
        """
        with self._database.connect() as db:
            targets = [
                row[0]
                for row in db.execute(
                    "SELECT id FROM conversations WHERE NOT EXISTS (SELECT 1 FROM conversation_segments"
                    " JOIN segments ON segments.id = segment_id"
                    " WHERE conversation_id = conversations.id AND audio_deleted_at IS NOT NULL)"
                )
            ]
            for target in targets:
                for person, sealed in db.execute(
                    "SELECT person_id, protected_voiceprint FROM speakers WHERE conversation_id = ?"
                    " AND is_confirmed = 1 AND person_id IS NOT NULL AND protected_voiceprint IS NOT NULL",
                    (target,),
                ).fetchall():
                    voice = self._seal(self._open(sealed, UUID(target)), UUID(person))
                    db.execute("INSERT INTO examples VALUES (?, ?)", (person, voice))
                self._storage.process_again(db, target)
                self._forget_report(db, target)
                db.execute("DELETE FROM conversations WHERE id = ?", (target,))
        self._database.forget()
        return len(targets)

    def name_speaker(self, conversation_id: UUID, label: str, name: str, is_owner: bool) -> list[datetime]:
        """Says who a voice is. Every other conversation is matched again with what was learned.

        Returns when the conversations that changed took place.
        """
        with self._database.connect() as db:
            before = self._who_is_where(db)
            if (
                db.execute(
                    "SELECT 1 FROM speakers WHERE conversation_id = ? AND label = ?",
                    (str(conversation_id), label),
                ).fetchone()
                is None
            ):
                raise NotFound
            person = self._person(db, name, is_owner)
            taken = db.execute(
                "SELECT 1 FROM speakers WHERE conversation_id = ? AND person_id = ?"
                " AND label != ? AND is_confirmed = 1",
                (str(conversation_id), person, label),
            ).fetchone()
            if taken is not None:
                raise NameTaken
            db.execute(
                "UPDATE speakers SET person_id = ?, is_confirmed = 1 WHERE conversation_id = ? AND label = ?",
                (person, str(conversation_id), label),
            )
            known = self._known(db)
            conversations = db.execute("SELECT id, started_at FROM conversations").fetchall()
            for other, _ in conversations:
                self._match(db, UUID(other), known)
            after = self._who_is_where(db)
            changed = [
                started_at for other, started_at in conversations if before.get(other) != after.get(other)
            ]
            # Written again with the next reading: one name is not worth turning on the model.
            db.executemany(
                "UPDATE days SET is_stale = 1 WHERE ? >= starts_at AND ? < ends_at",
                [(started_at, started_at) for started_at in changed],
            )
        return [datetime.fromisoformat(started_at) for started_at in changed]

    def rematch(self) -> int:
        """After a change in how voices are compared. Returns how many conversations changed."""
        with self._database.connect() as db:
            before, known = self._who_is_where(db), self._known(db)
            for (conversation_id,) in db.execute("SELECT id FROM conversations").fetchall():
                self._match(db, UUID(conversation_id), known)
            after = self._who_is_where(db)
            db.execute("UPDATE days SET is_stale = 1")
        return sum(before.get(key) != after.get(key) for key in before.keys() | after.keys())

    @staticmethod
    def _who_is_where(db: Connection) -> dict[str, list[tuple[str, str]]]:
        found: dict[str, list[tuple[str, str]]] = {}
        for conversation_id, label, name in db.execute(
            "SELECT conversation_id, label, name FROM speakers JOIN persons ON persons.id = person_id"
            " ORDER BY conversation_id, label"
        ):
            found.setdefault(conversation_id, []).append((label, name))
        return found

    def _person(self, db: Connection, name: str, is_owner: bool) -> str:
        if is_owner:
            row = db.execute("SELECT id FROM persons WHERE is_owner = 1").fetchone()
        else:
            row = db.execute("SELECT id FROM persons WHERE name = ? AND is_owner = 0", (name,)).fetchone()
        if row is not None:
            return str(row[0])
        person = str(uuid4())
        if db.execute("SELECT 1 FROM persons WHERE name = ?", (name,)).fetchone() is not None:
            raise NameTaken
        db.execute("INSERT INTO persons (id, name, is_owner) VALUES (?, ?, ?)", (person, name, is_owner))
        return person

    def _known(self, db: Connection) -> dict[str, list[people.Voiceprint]]:
        """Only voices confirmed by a person are examples, so a wrong guess never teaches another."""
        known: dict[str, list[people.Voiceprint]] = {}
        for source, person, sealed in db.execute(
            "SELECT conversation_id, person_id, protected_voiceprint FROM speakers"
            " WHERE is_confirmed = 1 AND person_id IS NOT NULL AND protected_voiceprint IS NOT NULL"
        ).fetchall():
            known.setdefault(person, []).append(self._open(sealed, UUID(source)))
        for person, sealed in db.execute("SELECT person_id, protected_voiceprint FROM examples").fetchall():
            known.setdefault(person, []).append(self._open(sealed, UUID(person)))
        return known

    def _match(
        self, db: Connection, conversation_id: UUID, everyone: Mapping[str, Sequence[people.Voiceprint]]
    ) -> None:
        rows = db.execute(
            "SELECT label, person_id, is_confirmed, protected_voiceprint FROM speakers"
            " WHERE conversation_id = ?",
            (str(conversation_id),),
        ).fetchall()
        present = {person for _, person, is_confirmed, _ in rows if is_confirmed}
        voices = {
            label: self._open(sealed, conversation_id)
            for label, _, is_confirmed, sealed in rows
            if not is_confirmed and sealed is not None
        }
        found = people.match(voices, everyone, present)
        for label, _, is_confirmed, _ in rows:
            if not is_confirmed:
                db.execute(
                    "UPDATE speakers SET person_id = ? WHERE conversation_id = ? AND label = ?",
                    (found.get(label), str(conversation_id), label),
                )

    @staticmethod
    def _speakers(db: Connection, conversation_id: UUID) -> list[Speaker]:
        rows = db.execute(
            "SELECT s.label, p.name, COALESCE(p.is_owner, 0), s.is_confirmed FROM speakers s"
            " LEFT JOIN persons p ON p.id = s.person_id WHERE s.conversation_id = ? ORDER BY s.rowid",
            (str(conversation_id),),
        ).fetchall()
        return [Speaker(label=a, name=b, is_owner=bool(c), is_confirmed=bool(d)) for a, b, c, d in rows]

    def _seal(self, voice: people.Voiceprint, conversation_id: UUID) -> bytes:
        return self._identity.protect(struct.pack(f"<{len(voice)}f", *voice), conversation_id.bytes)

    def _open(self, sealed: bytes, conversation_id: UUID) -> tuple[float, ...]:
        raw = self._identity.reveal(sealed, conversation_id.bytes)
        return struct.unpack(f"<{len(raw) // 4}f", raw)
