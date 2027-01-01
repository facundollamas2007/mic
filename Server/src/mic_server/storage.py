"""Paired devices and received recordings, with their files."""

import hashlib
import hmac
import os
import secrets
import shutil
import sqlite3
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import UUID, uuid4

from . import segments
from .database import Database
from .errors import PairingRejected, SegmentConflict, StorageFull, Unauthorized
from .identity import Identity
from .timeline import Interval

# What makes the models fail every time must not hold back the rest, nor take the card every hour.
TRANSCRIPTION_ATTEMPTS = 3
# Recordings sent together can arrive in another order. This is far more than they span.
OUT_OF_ORDER_SECONDS = 1800.0


@dataclass(frozen=True, slots=True)
class StoredSegment:
    id: UUID
    # Unix time, in seconds.
    when: Interval
    listening_since: float


def _hash(secret: str) -> bytes:
    # Tokens and codes are 256 random bits, so a plain digest cannot be guessed back.
    return hashlib.sha256(secret.encode()).digest()


class Storage:
    def __init__(self, folder: Path, database: Database, identity: Identity, min_free_bytes: int = 0) -> None:
        self._folder = folder
        self._identity = identity
        self._min_free_bytes = min_free_bytes
        self.database = database

    # Pairing and devices

    def create_pairing(self, minutes: int) -> str:
        """Returns a single-use code. A new one cancels the previous."""
        code = secrets.token_urlsafe(32)
        expires_at = datetime.now(UTC) + timedelta(minutes=minutes)
        with self.database.connect() as db:
            db.execute("DELETE FROM pairings")
            db.execute("INSERT INTO pairings VALUES (?, ?)", (_hash(code), expires_at.isoformat()))
        return code

    def pair(self, code: str, name: str) -> tuple[UUID, str]:
        now = datetime.now(UTC)
        device_id, token = uuid4(), secrets.token_urlsafe(32)
        with self.database.connect() as db:
            # Deleting and checking in one statement keeps two phones from using the same code.
            row = db.execute(
                "DELETE FROM pairings WHERE code_hash = ? RETURNING expires_at", (_hash(code),)
            ).fetchone()
            if row is not None and datetime.fromisoformat(row[0]) > now:
                db.execute(
                    "INSERT INTO devices (id, name, token_hash, created_at) VALUES (?, ?, ?, ?)",
                    (str(device_id), name, _hash(token), now.isoformat()),
                )
                return device_id, token
        raise PairingRejected

    def authenticate(self, token: str) -> UUID:
        with self.database.connect() as db:
            row = db.execute(
                "SELECT id FROM devices WHERE token_hash = ? AND revoked_at IS NULL", (_hash(token),)
            ).fetchone()
        if row is None:
            raise Unauthorized
        return UUID(row[0])

    def devices(self) -> list[tuple[str, str, str, str | None]]:
        with self.database.connect() as db:
            return db.execute(
                "SELECT id, name, created_at, revoked_at FROM devices ORDER BY created_at"
            ).fetchall()

    def revoke(self, device_id: UUID) -> bool:
        with self.database.connect() as db:
            changed = db.execute(
                "UPDATE devices SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL",
                (datetime.now(UTC).isoformat(), str(device_id)),
            )
            return changed.rowcount == 1

    # Segments

    def missing(self, wanted: Iterable[UUID]) -> list[UUID]:
        """The ones not stored whole. Not limited to one device: a phone paired again keeps its recordings."""
        ids = list(dict.fromkeys(wanted))
        with self.database.connect() as db:
            known = {
                row[0]
                for segment_id in ids
                for row in db.execute(
                    "SELECT id FROM segments WHERE id = ? AND is_complete = 1", (str(segment_id),)
                )
            }
        return [segment_id for segment_id in ids if str(segment_id) not in known]

    def add_segment(self, device_id: UUID, segment: segments.Segment, data: bytes, key: bytes) -> bool:
        """Stores a verified segment. Returns False if there was nothing new in it."""
        digest = hashlib.sha256(data).digest()
        with self.database.connect() as db:
            row = db.execute(
                "SELECT sha256, seconds, protected_key, audio_deleted_at FROM segments WHERE id = ?",
                (str(segment.id),),
            ).fetchone()
        if row is not None:
            stored_digest, stored_seconds, protected, deleted_at = row
            # Audio that was erased on purpose must not come back.
            if stored_digest == digest or deleted_at is not None:
                return False
            # Only the phone that recorded it knows the key, so a longer version with the same key is the
            # rest of a recording that arrived cut.
            stored_key = self._identity.reveal(protected, segment.id.bytes)
            if not hmac.compare_digest(stored_key, key) or segment.seconds <= stored_seconds:
                raise SegmentConflict
        if shutil.disk_usage(self._folder).free < self._min_free_bytes + len(data):
            raise StorageFull

        relative = Path("segments") / f"{segment.started_at:%Y-%m-%d}" / f"{segment.id}.micseg"
        self._write(self._folder / relative, data)
        with self.database.connect() as db:
            db.execute(
                "INSERT INTO segments (id, device_id, started_at, listening_since, seconds, is_complete,"
                " bytes, sha256, protected_key, path, received_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                " ON CONFLICT(id) DO UPDATE SET seconds = excluded.seconds,"
                " is_complete = excluded.is_complete, bytes = excluded.bytes, sha256 = excluded.sha256,"
                " received_at = excluded.received_at",
                (
                    str(segment.id),
                    str(device_id),
                    segment.started_at.isoformat(),
                    segment.listening_since.isoformat(),
                    segment.seconds,
                    segment.is_complete,
                    len(data),
                    digest,
                    self._identity.protect(key, segment.id.bytes),
                    str(relative),
                    datetime.now(UTC).isoformat(),
                ),
            )
        return True

    def read_segment(self, segment_id: UUID) -> segments.Segment:
        with self.database.connect() as db:
            path, protected = db.execute(
                "SELECT path, protected_key FROM segments WHERE id = ?", (str(segment_id),)
            ).fetchone()
        key = self._identity.reveal(protected, segment_id.bytes)
        return segments.parse((self._folder / path).read_bytes(), key)

    def set_sent_until(self, device_id: UUID, moment: datetime, timezone: str | None = None) -> None:
        """The phone has nothing left to send from before this moment, and lives in this time zone."""
        with self.database.connect() as db:
            db.execute(
                "UPDATE devices SET sent_until = ?, timezone = COALESCE(?, timezone) WHERE id = ?",
                (moment.isoformat(), timezone, str(device_id)),
            )

    def set_timezone(self, device_id: UUID, timezone: str | None) -> None:
        if timezone is not None:
            with self.database.connect() as db:
                db.execute("UPDATE devices SET timezone = ? WHERE id = ?", (timezone, str(device_id)))

    def timezone(self) -> str | None:
        """Where the person is now, according to the phone that wrote last."""
        with self.database.connect() as db:
            row = db.execute(
                "SELECT timezone FROM devices WHERE timezone IS NOT NULL AND revoked_at IS NULL"
                " ORDER BY sent_until DESC LIMIT 1"
            ).fetchone()
        return str(row[0]) if row else None

    def last_delivery(self) -> str:
        """Changes whenever the phone sends something or says it has nothing else."""
        with self.database.connect() as db:
            [received] = db.execute("SELECT max(received_at) FROM segments").fetchone()
        return f"{received}|{self.sent_until()}"

    def audio_files(self, start: datetime, end: datetime) -> list[Path]:
        with self.database.connect() as db:
            rows = db.execute(
                "SELECT path FROM segments WHERE audio_deleted_at IS NULL"
                " AND started_at >= ? AND started_at < ? ORDER BY started_at",
                (start.isoformat(), end.isoformat()),
            ).fetchall()
        return [self._folder / row[0] for row in rows]

    # Notes the work leaves for the next run and for the phone

    def state(self, key: str) -> str | None:
        with self.database.connect() as db:
            row = db.execute("SELECT value FROM state WHERE key = ?", (key,)).fetchone()
        return str(row[0]) if row else None

    def set_state(self, key: str, value: str | None) -> None:
        with self.database.connect() as db:
            if value is None:
                db.execute("DELETE FROM state WHERE key = ?", (key,))
            else:
                db.execute("INSERT OR REPLACE INTO state VALUES (?, ?)", (key, value))

    def sent_until(self) -> float:
        """Unix time up to which the audio is known to be here. Zero if no phone has said so."""
        with self.database.connect() as db:
            [value] = db.execute("SELECT max(sent_until) FROM devices WHERE revoked_at IS NULL").fetchone()
        return datetime.fromisoformat(value).timestamp() if value else 0.0

    def delivered_until(self) -> float:
        """Unix time before which nothing is left to arrive.

        The phone sends the oldest first, a few at a time, so what came before the newest one is here
        even if the connection was lost before it could say so.
        """
        with self.database.connect() as db:
            [newest] = db.execute("SELECT max(started_at) FROM segments").fetchone()
        started = datetime.fromisoformat(newest).timestamp() - OUT_OF_ORDER_SECONDS if newest else 0.0
        return max(self.sent_until(), started)

    def heard_until(self) -> float:
        """Unix time at which the newest recording ends, processed or not."""
        with self.database.connect() as db:
            rows = db.execute("SELECT started_at, seconds FROM segments").fetchall()
        return max((datetime.fromisoformat(row[0]).timestamp() + row[1] for row in rows), default=0.0)

    def unprocessed(self) -> list[StoredSegment]:
        with self.database.connect() as db:
            rows = db.execute(
                "SELECT id, started_at, seconds, listening_since FROM segments WHERE processed_at IS NULL"
                " AND audio_deleted_at IS NULL AND attempts < ? ORDER BY started_at",
                (TRANSCRIPTION_ATTEMPTS,),
            ).fetchall()
        result: list[StoredSegment] = []
        for segment_id, started_at, seconds, since in rows:
            start = datetime.fromisoformat(started_at).timestamp()
            when = Interval(start, start + seconds)
            result.append(StoredSegment(UUID(segment_id), when, datetime.fromisoformat(since).timestamp()))
        return result

    @staticmethod
    def mark_processed(db: sqlite3.Connection, ids: Iterable[UUID]) -> None:
        now = datetime.now(UTC).isoformat()
        db.executemany(
            "UPDATE segments SET processed_at = ? WHERE id = ?", [(now, str(item)) for item in ids]
        )

    @staticmethod
    def known(db: sqlite3.Connection, ids: Iterable[UUID]) -> list[UUID]:
        return [
            item for item in ids if db.execute("SELECT 1 FROM segments WHERE id = ?", (str(item),)).fetchone()
        ]

    @staticmethod
    def process_again(db: sqlite3.Connection, conversation_id: str) -> None:
        db.execute(
            "UPDATE segments SET processed_at = NULL, attempts = 0 WHERE id IN"
            " (SELECT segment_id FROM conversation_segments WHERE conversation_id = ?)",
            (conversation_id,),
        )
        # There is work to do even if the phone sends nothing else.
        db.execute("DELETE FROM state WHERE key = 'transcribed_delivery'")

    def begin_attempt(self, ids: Iterable[UUID]) -> None:
        """Written before the models start, so it also counts if they take the whole program down."""
        with self.database.connect() as db:
            db.executemany(
                "UPDATE segments SET attempts = attempts + 1 WHERE id = ?", [(str(item),) for item in ids]
            )

    def cancel_attempt(self, ids: Iterable[UUID]) -> None:
        with self.database.connect() as db:
            db.executemany(
                "UPDATE segments SET attempts = max(0, attempts - 1) WHERE id = ?",
                [(str(item),) for item in ids],
            )

    def failed(self) -> int:
        """Recordings the models could not process after every attempt."""
        with self.database.connect() as db:
            [count] = db.execute(
                "SELECT count(*) FROM segments WHERE processed_at IS NULL AND audio_deleted_at IS NULL"
                " AND attempts >= ?",
                (TRANSCRIPTION_ATTEMPTS,),
            ).fetchone()
        return int(count)

    def retry_failed(self) -> None:
        with self.database.connect() as db:
            db.execute("UPDATE segments SET attempts = 0 WHERE processed_at IS NULL")
            db.execute("DELETE FROM state WHERE key = 'transcribed_delivery'")

    @staticmethod
    def is_any_erased(db: sqlite3.Connection, ids: Iterable[UUID]) -> bool:
        return any(
            db.execute(
                "SELECT 1 FROM segments WHERE id = ? AND audio_deleted_at IS NOT NULL", (str(item),)
            ).fetchone()
            for item in ids
        )

    def delete_audio(self, before: datetime) -> int:
        """Removes old audio that was already processed. The row stays, so the phone never sends it again."""
        with self.database.connect() as db:
            rows = db.execute(
                "SELECT id FROM segments WHERE processed_at IS NOT NULL AND audio_deleted_at IS NULL"
                " AND started_at < ?",
                (before.isoformat(),),
            ).fetchall()
            self.erase_audio(db, [UUID(row[0]) for row in rows])
        return len(rows)

    def erase_audio(self, db: sqlite3.Connection, ids: Iterable[UUID]) -> None:
        """Deletes the files and their keys. The rows stay, so the phone never sends them again."""
        now = datetime.now(UTC).isoformat()
        for segment_id in ids:
            row = db.execute("SELECT path FROM segments WHERE id = ?", (str(segment_id),)).fetchone()
            (self._folder / row[0]).unlink(missing_ok=True)
            db.execute(
                "UPDATE segments SET audio_deleted_at = COALESCE(audio_deleted_at, ?), protected_key = x''"
                " WHERE id = ?",
                (now, str(segment_id)),
            )

    @staticmethod
    def _write(path: Path, data: bytes) -> None:
        """The phone may delete its copy after the answer, so the file must survive a power cut."""
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        temporary = path.with_suffix(f".{secrets.token_hex(4)}.part")
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(descriptor, "wb") as file:
                file.write(data)
                file.flush()
                os.fsync(file.fileno())
            temporary.replace(path)
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise
        for folder in (path.parent, path.parent.parent):
            descriptor = os.open(folder, os.O_RDONLY)
            try:
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
