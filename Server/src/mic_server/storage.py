"""Database and files. The only module that touches either."""

import hashlib
import hmac
import os
import secrets
import shutil
import sqlite3
from collections.abc import Iterable, Iterator
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import UUID, uuid4

from . import segments
from .errors import PairingRejected, SegmentConflict, StorageFull, Unauthorized
from .identity import Identity

SCHEMA = """
CREATE TABLE IF NOT EXISTS pairings (
  code_hash BLOB PRIMARY KEY, expires_at TEXT NOT NULL
) STRICT;
CREATE TABLE IF NOT EXISTS devices (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash BLOB NOT NULL UNIQUE,
  created_at TEXT NOT NULL, revoked_at TEXT
) STRICT;
CREATE TABLE IF NOT EXISTS segments (
  id TEXT PRIMARY KEY, device_id TEXT NOT NULL REFERENCES devices(id), started_at TEXT NOT NULL,
  seconds REAL NOT NULL, is_complete INTEGER NOT NULL, bytes INTEGER NOT NULL, sha256 BLOB NOT NULL,
  protected_key BLOB NOT NULL, path TEXT NOT NULL, received_at TEXT NOT NULL, processed_at TEXT
) STRICT;
CREATE INDEX IF NOT EXISTS segments_by_start ON segments(device_id, started_at);
"""


def _hash(secret: str) -> bytes:
    # Tokens and codes are 256 random bits, so a plain digest cannot be guessed back.
    return hashlib.sha256(secret.encode()).digest()


class Storage:
    def __init__(self, folder: Path, identity: Identity, min_free_bytes: int = 0) -> None:
        self._folder = folder
        self._identity = identity
        self._min_free_bytes = min_free_bytes
        self._database = folder / "mic.sqlite3"
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        with self._connect() as db:
            db.executescript(SCHEMA)
        self._database.chmod(0o600)

    @contextmanager
    def _connect(self) -> Iterator[sqlite3.Connection]:
        db = sqlite3.connect(self._database, timeout=10)
        try:
            db.execute("PRAGMA journal_mode = WAL")
            db.execute("PRAGMA foreign_keys = ON")
            # A confirmed recording may be deleted from the phone, so its row must survive a power cut.
            db.execute("PRAGMA synchronous = FULL")
            with db:
                yield db
        finally:
            db.close()

    # Pairing and devices

    def create_pairing(self, minutes: int) -> str:
        """Returns a single-use code. A new one cancels the previous."""
        code = secrets.token_urlsafe(32)
        expires_at = datetime.now(UTC) + timedelta(minutes=minutes)
        with self._connect() as db:
            db.execute("DELETE FROM pairings")
            db.execute("INSERT INTO pairings VALUES (?, ?)", (_hash(code), expires_at.isoformat()))
        return code

    def pair(self, code: str, name: str) -> tuple[UUID, str]:
        now = datetime.now(UTC)
        device_id, token = uuid4(), secrets.token_urlsafe(32)
        with self._connect() as db:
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
        with self._connect() as db:
            row = db.execute(
                "SELECT id FROM devices WHERE token_hash = ? AND revoked_at IS NULL", (_hash(token),)
            ).fetchone()
        if row is None:
            raise Unauthorized
        return UUID(row[0])

    def devices(self) -> list[tuple[str, str, str, str | None]]:
        with self._connect() as db:
            return db.execute(
                "SELECT id, name, created_at, revoked_at FROM devices ORDER BY created_at"
            ).fetchall()

    def revoke(self, device_id: UUID) -> bool:
        with self._connect() as db:
            changed = db.execute(
                "UPDATE devices SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL",
                (datetime.now(UTC).isoformat(), str(device_id)),
            )
            return changed.rowcount == 1

    # Segments

    def missing(self, wanted: Iterable[UUID]) -> list[UUID]:
        """The ones not stored whole. Not limited to one device: a phone paired again keeps its recordings."""
        ids = list(dict.fromkeys(wanted))
        with self._connect() as db:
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
        with self._connect() as db:
            row = db.execute(
                "SELECT sha256, seconds, protected_key FROM segments WHERE id = ?", (str(segment.id),)
            ).fetchone()
        if row is not None:
            stored_digest, stored_seconds, protected = row
            if stored_digest == digest:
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
        with self._connect() as db:
            db.execute(
                "INSERT INTO segments (id, device_id, started_at, seconds, is_complete, bytes, sha256,"
                " protected_key, path, received_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                " ON CONFLICT(id) DO UPDATE SET seconds = excluded.seconds,"
                " is_complete = excluded.is_complete, bytes = excluded.bytes, sha256 = excluded.sha256,"
                " received_at = excluded.received_at, processed_at = NULL",
                (
                    str(segment.id),
                    str(device_id),
                    segment.started_at.isoformat(),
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
        with self._connect() as db:
            path, protected = db.execute(
                "SELECT path, protected_key FROM segments WHERE id = ?", (str(segment_id),)
            ).fetchone()
        key = self._identity.reveal(protected, segment_id.bytes)
        return segments.parse((self._folder / path).read_bytes(), key)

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
