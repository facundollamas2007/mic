"""Stored conversations and the people in them."""

import struct
from collections.abc import Mapping, Sequence
from datetime import UTC, datetime
from sqlite3 import Connection
from uuid import UUID, uuid4

from pydantic import BaseModel

from . import people
from .contract import Analysis, Conversation, Gap, Speaker, Summary, Turn, Word
from .errors import NameTaken, NotFound
from .identity import Identity
from .storage import Storage

PREVIEW_CHARACTERS = 140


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

    def summaries(self, since: datetime, until: datetime, limit: int = 500) -> list[Summary]:
        with self._database.connect() as db:
            rows = db.execute(
                "SELECT id, started_at, seconds, content, updated_at FROM conversations"
                " WHERE started_at >= ? AND started_at < ? ORDER BY started_at DESC LIMIT ?",
                (since.isoformat(), until.isoformat(), limit),
            ).fetchall()
            result: list[Summary] = []
            for conversation_id, started_at, seconds, raw, updated_at in rows:
                content = _Content.model_validate_json(raw)
                text = " ".join(turn.text for turn in content.turns[:20])
                result.append(
                    Summary(
                        id=UUID(conversation_id),
                        started_at=datetime.fromisoformat(started_at),
                        updated_at=datetime.fromisoformat(updated_at),
                        seconds=seconds,
                        speakers=self._speakers(db, UUID(conversation_id)),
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

    def delete(self, conversation_id: UUID) -> None:
        """Erases the text, the voices and the audio, except minutes shared with another conversation."""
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
            if db.execute("DELETE FROM conversations WHERE id = ?", (target,)).rowcount == 0:
                raise NotFound
            self._forget_unused_persons(db)
            self._storage.erase_audio(db, only_here)
        self._database.forget()

    def erase_recordings(self, ids: Sequence[UUID]) -> None:
        """For a conversation the person deleted on the phone, which this computer may not have processed yet.

        A conversation made here with any of that audio holds the same words, so it goes too. The rest of
        its audio is processed again. Unknown recordings are ignored: the phone no longer has them to send.
        """
        with self._database.connect() as db:
            known = self._storage.known(db, ids)
            for segment_id in known:
                for [target] in db.execute(
                    "SELECT conversation_id FROM conversation_segments WHERE segment_id = ?",
                    (str(segment_id),),
                ).fetchall():
                    self._storage.process_again(db, target)
                    db.execute("DELETE FROM conversations WHERE id = ?", (target,))
            self._forget_unused_persons(db)
            self._storage.erase_audio(db, known)
        self._database.forget()

    @staticmethod
    def _forget_unused_persons(db: Connection) -> None:
        db.execute(
            "DELETE FROM persons WHERE id NOT IN (SELECT person_id FROM speakers WHERE person_id IS NOT NULL)"
        )

    def name_speaker(self, conversation_id: UUID, label: str, name: str, is_owner: bool) -> None:
        """Says who a voice is. Every other conversation is matched again with what was learned."""
        with self._database.connect() as db:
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
            for (other,) in db.execute("SELECT id FROM conversations").fetchall():
                self._match(db, UUID(other), known)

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
