"""Reads the encrypted segment format written by CaptureCore/Segment.swift. Keep both in step."""

import hashlib
import json
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from uuid import UUID

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .errors import InvalidSegment

MAGIC = b"MICSEG"
VERSION = 1
MAX_HEADER = 4096
MAX_RECORD = 1 << 20
NONCE_BYTES = 12
# Swift encodes dates as seconds since this instant.
REFERENCE_DATE = datetime(2001, 1, 1, tzinfo=UTC)


@dataclass(frozen=True, slots=True)
class Segment:
    id: UUID
    started_at: datetime
    # Since when the phone was listening without a break. Time between segments after this was silence.
    listening_since: datetime
    sample_rate: int
    frames_per_packet: int
    packets: list[bytes]
    # False when the phone stopped in the middle of writing it: valid up to the cut.
    is_complete: bool

    @property
    def seconds(self) -> float:
        return len(self.packets) * self.frames_per_packet / self.sample_rate


class _Reader:
    def __init__(self, data: bytes) -> None:
        self._data = data
        self._offset = 0

    @property
    def at_end(self) -> bool:
        return self._offset == len(self._data)

    def read(self, count: int) -> bytes | None:
        end = self._offset + count
        if end > len(self._data):
            return None
        chunk = self._data[self._offset : end]
        self._offset = end
        return chunk

    def block(self, limit: int) -> bytes | None:
        size = self.read(4)
        if size is None or (length := int.from_bytes(size)) > limit:
            return None
        return self.read(length)


def parse(data: bytes, key: bytes) -> Segment:
    """Decrypts and authenticates a whole segment, or raises InvalidSegment."""
    reader = _Reader(data)
    if reader.read(len(MAGIC)) != MAGIC or (header := reader.block(MAX_HEADER)) is None:
        raise InvalidSegment
    try:
        fields = json.loads(header)
        if fields["version"] != VERSION:
            raise InvalidSegment
        segment_id = UUID(fields["id"])
        started_at = REFERENCE_DATE + timedelta(seconds=float(fields["startedAt"]))
        since = fields.get("listeningSince")
        listening_since = started_at if since is None else REFERENCE_DATE + timedelta(seconds=float(since))
        sample_rate, frames = int(fields["sampleRate"]), int(fields["framesPerPacket"])
        cipher = AESGCM(key)
    except (ValueError, KeyError, TypeError, OverflowError) as error:
        raise InvalidSegment from error
    if sample_rate <= 0 or frames <= 0:
        raise InvalidSegment

    digest = hashlib.sha256(header).digest()
    packets: list[bytes] = []
    index, is_complete = 0, False
    while not is_complete:
        flag, sealed = reader.read(1), reader.block(MAX_RECORD)
        if flag is None or sealed is None:
            break
        is_complete = flag == b"\x01"
        context = digest + index.to_bytes(4) + (b"\x01" if is_complete else b"\x00")
        try:
            plain = cipher.decrypt(sealed[:NONCE_BYTES], sealed[NONCE_BYTES:], context)
        except (InvalidTag, ValueError) as error:
            raise InvalidSegment from error
        packets += _unpack(plain)
        index += 1
    if is_complete and not reader.at_end:
        raise InvalidSegment
    return Segment(segment_id, started_at, listening_since, sample_rate, frames, packets, is_complete)


def _unpack(data: bytes) -> list[bytes]:
    reader = _Reader(data)
    packets: list[bytes] = []
    while not reader.at_end:
        if (packet := reader.block(MAX_RECORD)) is None:
            raise InvalidSegment
        packets.append(packet)
    return packets
