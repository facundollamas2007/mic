"""HTTP API used by the phone. Every route except health and pairing requires a paired device."""

import base64
import binascii
import time
from collections import deque
from collections.abc import Callable
from datetime import UTC, date, datetime
from typing import Annotated, Literal
from uuid import UUID
from zoneinfo import available_timezones

from fastapi import Depends, FastAPI, Header, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import JSONResponse
from pydantic import AfterValidator, AwareDatetime, BaseModel, Field, StringConstraints, field_validator

from . import segments
from .config import Settings
from .contract import Conversation, DayReport, Summary
from .errors import InvalidSegment, SegmentTooLarge, ServiceError, TooManyAttempts, Unauthorized
from .library import Library
from .storage import Storage

PAIRING_ATTEMPTS_PER_MINUTE = 10
# Of requests without a valid token. A paired phone never makes one.
REFUSALS_PER_MINUTE = 30


class PairRequest(BaseModel):
    code: Annotated[str, StringConstraints(min_length=20, max_length=100)]
    device_name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=80)]


class PairResponse(BaseModel):
    device_id: UUID
    token: str


def _known_zone(value: str | None) -> str | None:
    return value if value in available_timezones() else None


# Where the phone is. An unknown one is ignored: it must not stop a delivery.
TimeZone = Annotated[Annotated[str, StringConstraints(max_length=60)] | None, AfterValidator(_known_zone)]


class MissingRequest(BaseModel):
    ids: Annotated[list[UUID], Field(max_length=500)]
    timezone: TimeZone = None


class MissingResponse(BaseModel):
    missing: list[UUID]


class EraseRequest(BaseModel):
    ids: Annotated[list[UUID], Field(max_length=500)]


class StoredResponse(BaseModel):
    status: Literal["stored", "already_stored"]


class SentUntilRequest(BaseModel):
    moment: AwareDatetime
    timezone: TimeZone = None

    @field_validator("moment")
    @classmethod
    def not_in_the_future(cls, value: datetime) -> datetime:
        # A phone with a wrong clock would close conversations that are still going on.
        return min(value, datetime.now(UTC))


class DaysResponse(BaseModel):
    days: list[DayReport]


class StatusResponse(BaseModel):
    """How the work is going, so the phone can say why something is not there yet."""

    waiting_recordings: int
    # The models could not process them after several attempts.
    failed_recordings: int
    # Since when it waits for its turn on the card, or None if it does not.
    waiting_since: datetime | None
    transcribed_at: datetime | None
    read_at: datetime | None


class ConversationsResponse(BaseModel):
    conversations: list[Summary]


class NameRequest(BaseModel):
    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=60)]
    is_owner: bool = False


class AttemptLimit:
    def __init__(self, per_minute: int) -> None:
        self._limit = per_minute
        self._recent: deque[float] = deque()

    def check(self) -> None:
        now = time.monotonic()
        while self._recent and now - self._recent[0] > 60:
            self._recent.popleft()
        if len(self._recent) >= self._limit:
            raise TooManyAttempts
        self._recent.append(now)


def create_app(
    settings: Settings,
    storage: Storage,
    library: Library,
    rewrite_days: Callable[[list[datetime]], None] = lambda moments: None,
) -> FastAPI:
    """`rewrite_days` keeps the folders like the database when the phone changes something."""
    app = FastAPI(title="Mic", docs_url=None, redoc_url=None, openapi_url=None)
    pairing_limit = AttemptLimit(PAIRING_ATTEMPTS_PER_MINUTE)
    refusal_limit = AttemptLimit(REFUSALS_PER_MINUTE)

    @app.exception_handler(ServiceError)
    async def service_error(_: Request, error: ServiceError) -> JSONResponse:
        return JSONResponse({"message": error.message}, status_code=error.status)

    def device(authorization: Annotated[str, Header()] = "") -> UUID:
        scheme, _, token = authorization.partition(" ")
        try:
            if scheme.lower() != "bearer" or not token:
                raise Unauthorized
            return storage.authenticate(token)
        except Unauthorized:
            refusal_limit.check()
            raise

    Device = Annotated[UUID, Depends(device)]

    @app.get("/v1/health")
    def health() -> dict[str, str]:
        return {"status": "ok"}

    @app.post("/v1/pair")
    def pair(body: PairRequest) -> PairResponse:
        pairing_limit.check()
        device_id, token = storage.pair(body.code, body.device_name)
        return PairResponse(device_id=device_id, token=token)

    @app.post("/v1/segments/missing")
    def missing(body: MissingRequest, device_id: Device) -> MissingResponse:
        # Before anything arrives, because what arrives is filed by the hour of the person.
        storage.set_timezone(device_id, body.timezone)
        return MissingResponse(missing=storage.missing(body.ids))

    @app.post("/v1/segments/erase", dependencies=[Depends(device)], status_code=204)
    def erase(body: EraseRequest) -> None:
        rewrite_days(library.erase_recordings(body.ids))

    @app.put("/v1/segments/{segment_id}")
    async def upload(
        segment_id: UUID,
        request: Request,
        response: Response,
        device_id: Device,
        x_segment_key: Annotated[str, Header(max_length=64)],
    ) -> StoredResponse:
        try:
            key = base64.b64decode(x_segment_key, validate=True)
        except binascii.Error as error:
            raise InvalidSegment from error
        if len(key) != 32:
            raise InvalidSegment
        data = bytearray()
        async for chunk in request.stream():
            data += chunk
            if len(data) > settings.max_segment_bytes:
                raise SegmentTooLarge

        def store() -> bool:
            content = bytes(data)
            segment = segments.parse(content, key)
            if segment.id != segment_id:
                raise InvalidSegment
            return storage.add_segment(device_id, segment, content, key)

        created = await run_in_threadpool(store)
        response.status_code = 201 if created else 200
        return StoredResponse(status="stored" if created else "already_stored")

    @app.put("/v1/sent-until", status_code=204)
    def sent_until(body: SentUntilRequest, device_id: Device) -> None:
        storage.set_sent_until(device_id, body.moment.astimezone(UTC), body.timezone)

    paired = [Depends(device)]

    @app.get("/v1/conversations", dependencies=paired)
    def conversations(since: AwareDatetime, until: AwareDatetime) -> ConversationsResponse:
        found = library.summaries(since.astimezone(UTC), until.astimezone(UTC))
        return ConversationsResponse(conversations=found)

    @app.get("/v1/conversations/{conversation_id}", dependencies=paired)
    def conversation(conversation_id: UUID) -> Conversation:
        return library.conversation(conversation_id)

    @app.delete("/v1/conversations/{conversation_id}", dependencies=paired, status_code=204)
    def delete_conversation(conversation_id: UUID) -> None:
        rewrite_days([library.delete(conversation_id)])

    @app.put("/v1/conversations/{conversation_id}/speakers/{label}", dependencies=paired)
    def name_speaker(conversation_id: UUID, label: str, body: NameRequest) -> Conversation:
        rewrite_days(library.name_speaker(conversation_id, label, body.name, body.is_owner))
        return library.conversation(conversation_id)

    @app.get("/v1/days", dependencies=paired)
    def days(since: date, until: date) -> DaysResponse:
        return DaysResponse(days=library.reports(since, until))

    @app.get("/v1/status", dependencies=paired)
    def status() -> StatusResponse:
        def moment(key: str) -> datetime | None:
            value = storage.state(key)
            return datetime.fromisoformat(value) if value else None

        return StatusResponse(
            waiting_recordings=len(storage.unprocessed()),
            failed_recordings=storage.failed(),
            waiting_since=moment("waiting_since"),
            transcribed_at=moment("transcribed_at"),
            read_at=moment("read_at"),
        )

    return app
