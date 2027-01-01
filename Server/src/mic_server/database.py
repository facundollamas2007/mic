"""The SQLite file: connection settings and schema. Other modules own the queries on their tables."""

import sqlite3
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS pairings (
  code_hash BLOB PRIMARY KEY, expires_at TEXT NOT NULL
) STRICT;
CREATE TABLE IF NOT EXISTS devices (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash BLOB NOT NULL UNIQUE,
  created_at TEXT NOT NULL, revoked_at TEXT, sent_until TEXT, timezone TEXT
) STRICT;
CREATE TABLE IF NOT EXISTS segments (
  id TEXT PRIMARY KEY, device_id TEXT NOT NULL REFERENCES devices(id), started_at TEXT NOT NULL,
  listening_since TEXT NOT NULL, seconds REAL NOT NULL, is_complete INTEGER NOT NULL,
  bytes INTEGER NOT NULL, sha256 BLOB NOT NULL,
  protected_key BLOB NOT NULL, path TEXT NOT NULL, received_at TEXT NOT NULL, processed_at TEXT,
  audio_deleted_at TEXT, attempts INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE INDEX IF NOT EXISTS segments_by_start ON segments(started_at);
CREATE TABLE IF NOT EXISTS conversations (
  id TEXT PRIMARY KEY, started_at TEXT NOT NULL, seconds REAL NOT NULL, content TEXT NOT NULL,
  updated_at TEXT NOT NULL, analysis TEXT, reading_attempts INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE INDEX IF NOT EXISTS conversations_by_start ON conversations(started_at);
CREATE TABLE IF NOT EXISTS days (
  day TEXT PRIMARY KEY, starts_at TEXT NOT NULL, ends_at TEXT NOT NULL, overview TEXT NOT NULL,
  updated_at TEXT NOT NULL, is_stale INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
CREATE TABLE IF NOT EXISTS conversation_segments (
  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  segment_id TEXT NOT NULL REFERENCES segments(id), PRIMARY KEY (conversation_id, segment_id)
) STRICT;
CREATE INDEX IF NOT EXISTS conversations_by_segment ON conversation_segments(segment_id);
CREATE TABLE IF NOT EXISTS persons (
  id TEXT PRIMARY KEY, name TEXT NOT NULL COLLATE NOCASE UNIQUE, is_owner INTEGER NOT NULL DEFAULT 0
) STRICT;
-- Voices someone named, kept when their conversation is transcribed again.
CREATE TABLE IF NOT EXISTS examples (
  person_id TEXT NOT NULL REFERENCES persons(id) ON DELETE CASCADE, protected_voiceprint BLOB NOT NULL
) STRICT;
CREATE UNIQUE INDEX IF NOT EXISTS one_owner ON persons(is_owner) WHERE is_owner = 1;
CREATE TABLE IF NOT EXISTS speakers (
  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, label TEXT NOT NULL,
  person_id TEXT REFERENCES persons(id) ON DELETE SET NULL, is_confirmed INTEGER NOT NULL DEFAULT 0,
  protected_voiceprint BLOB, PRIMARY KEY (conversation_id, label)
) STRICT;
"""


class Database:
    def __init__(self, path: Path) -> None:
        self._path = path
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with self.connect() as db:
            db.executescript(SCHEMA)
        path.chmod(0o600)

    @contextmanager
    def connect(self) -> Iterator[sqlite3.Connection]:
        """One transaction: commits at the end, rolls back on any error."""
        db = sqlite3.connect(self._path, timeout=10)
        try:
            db.execute("PRAGMA journal_mode = WAL")
            db.execute("PRAGMA foreign_keys = ON")
            # A confirmed recording may be deleted from the phone, so its row must survive a power cut.
            db.execute("PRAGMA synchronous = FULL")
            # Overwrites what is deleted. Without it, erased transcripts stay readable inside the file.
            db.execute("PRAGMA secure_delete = ON")
            with db:
                yield db
        finally:
            db.close()

    def forget(self) -> None:
        """Call after deleting: empties the write-ahead log, which still holds the old content."""
        db = sqlite3.connect(self._path, timeout=10)
        try:
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        finally:
            db.close()
